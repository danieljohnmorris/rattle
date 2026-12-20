# PR B: C-ABI Shared & Static Library Emission (`.so`, `.a`, `.dylib`) for `aarch64-linux` and `arm64-macos`

Branch: `feat/aarch64-linux-shared-lib` (stacked on `feat/aarch64-linux-dynamic` `a02c0a62b`)

---

## 1. Summary

Extended the native ARM64 backend, AnTT prover, and CLI (`build`, `arm64-link`, `verdict`, `rattle-macos`, `prove_macos.py`) to emit C-ABI shared libraries (`.so` / `.dylib`) and static archives (`.a`) exporting `#[unsafe(no_mangle)] pub extern "C" fn` and `#[unsafe(export_name = "...")]` (`Role::Entry`) functions from both unproved (`--unproved`) and formally AnTT-verified (`rattle verdict`, `0 axioms`, `0 holes`) Rattle crates.

Default executable output (`--crate-type bin` or omitted) is **100% unchanged and byte-for-byte identical** to `feat/aarch64-linux-dynamic` (`a02c0a62b`) on both `aarch64-linux` and `arm64-macos`.

---

## 2. CLI Surface

Added two flags across `rattle` (`build`, `arm64-link`, `verdict`), `rattle-macos` (`build`, `prove`), and `prove_macos.py`:

| Flag | Values | Meaning |
|---|---|---|
| `--crate-type` | `bin` (default), `cdylib`, `staticlib` | Selects executable (`bin`), C-ABI shared library (`cdylib` → `.so` on `aarch64-linux`, `.dylib` on `arm64-macos`), or static archive (`staticlib` → `.a` wrapping `ET_REL` `.o` on `aarch64-linux`). |
| `--soname` | `<name>` (optional, requires `--crate-type cdylib`) | Sets Linux `DT_SONAME` (defaults to output basename) or macOS `LC_ID_DYLIB` install name (defaults to output path, matching `clang -shared`). |

Example invocations:

```sh
# Unproved Linux aarch64 static archive (.a) and shared library (.so)
rattle build --unproved --target aarch64-linux --crate-type staticlib --crate-name mylib --output libmylib.a ...
rattle build --unproved --target aarch64-linux --crate-type cdylib    --crate-name mylib --output libmylib.so ...

# Formally AnTT-proved (#![total], 0 axioms, 0 holes) library via rattle verdict
rattle-macos prove --target aarch64-linux --crate-type staticlib --proof Lib.antt=proofs.antt auth_policy_proved.rt -o libauth_policy_proved.a
rattle-macos prove --target aarch64-linux --crate-type cdylib    --proof Lib.antt=proofs.antt auth_policy_proved.rt -o libauth_policy_proved.so
rattle-macos prove --target arm64-macos   --crate-type cdylib    --proof Lib.antt=proofs.antt auth_policy_proved.rt -o libauth_policy_proved.dylib
```

---

## 3. Architecture

Maintains `#![never_panics]` and `#![total(derives)]` across `rattle/compiler/backend/arm64/` and keeps `armv80_atomics = true` (`LSE=0`, LL/SC `ldaxr`/`stlxr`) on `aarch64-linux`.

### 3.1 C-to-Rattle AAPCS64 Entry Trampoline (`runtime.rt`, `buf.rt`, `lib.rt`)
- For each exported `Role::Entry` crossing, `runtime::emit_export_trampoline` emits an AAPCS64-compliant entry stub (`KIND_EXPORT_TRAMPOLINE`) while leaving the underlying Rattle function (`KIND_FUNCTION`) on Rattle's internal calling convention (so internal Rattle callers and external C callers coexist cleanly).
- Preserves all AAPCS64 callee-saved registers (`FP`, `LR`, `X19..X28` including `TLS_REG=X26`, `BASE_REG=X27`, `LIMIT_REG=X28`).
- Initializes `BASE_REG` via `RT_LIB_INIT` (`adr BASE_REG, #0; sub BASE_REG, BASE_REG, MARKER_LIB_INIT_OFF`) for `.so`/`.dylib` (plus a thread-safe ARMv8.0-A LL/SC once-only static pointer relocation latch on `.dylib` when static pointers exist), zeroes `TLS_REG`, and places `LIMIT_REG` safely `384 KiB` below `SP` (fitting comfortably inside both main-thread and `512 KiB` pthread stacks).
- Marshals incoming AAPCS64 parameters (`X0..X7`, `V0..V7`, Linux 8-byte / Darwin packed stack args, Linux Rule C.8 even-GPR `u128` alignment, `bool` high-bit masking, slices `(ptr, len)` with `NULL → 4096` empty-slice normalization, HFAs `1..=4` floats, `#[repr(C)]` composites `<=8 B`, `9..=16 B`, and `>16 B` Rule B.4 pointer / `X8` indirect return) into Rattle's calling convention, invokes the compiled function, extends narrow scalar returns cleanly, and restores callee-saved registers.
- In library mode, runtime routines (`RT_MAP_PAGES`, `RT_SPAWN`, etc.) are enqueued lazily from fixups/relocations so pure-Rattle libraries emit minimal code with zero unused syscall stubs.

### 3.2 Linux `aarch64-linux` Shared Library (`.so`, `linux_elf.rt`)
- Emits 64 KiB-aligned W^X `ET_DYN` ELF64 (`e_entry = 0`, **no `PT_INTERP`**, **no `DF_1_PIE`**) with `DT_SONAME`, `NT_GNU_BUILD_ID`, non-executable `PT_GNU_STACK`, `DF_BIND_NOW`/`DF_1_NOW`, zero `DT_NEEDED` for pure-Rattle libraries (only adding `libc.so.6`/`libm.so.6`/`libpthread.so.0`/`--image` when foreign imports exist), exported `STB_GLOBAL | STT_FUNC` symbols in `.dynsym` (`st_shndx = .text`), populated SysV `.hash` (`elf_hash`), and a complete **13-section ELF64 Section Header Table** (`e_shoff`, `.note.gnu.build-id`, `.dynsym`, `.hash`, `.dynstr`, `.rela.dyn`, `.rodata`, `.text`, `.dynamic`, `.got`, `.data`, `.bss`, `.shstrtab`) so both GNU `ld` (`gcc main.c libfoo.so`) and `dlopen()`/`dlsym()` work natively.

### 3.3 Linux `aarch64-linux` Static Archive (`.a`, `linux_ar.rt`, `arm64.rt`, `buf.rt`, `emit.rt`)
- Adds `ADRP` encoding (`arm64::adrp`) and `CodeBuf::relocatable` mode (`FixupKind::AdrpAdd` + `FixupKind::CallExt`), emitting standard PIE/PIC-compatible AArch64 relocations (`R_AARCH64_ADR_PREL_PG_HI21`, `R_AARCH64_ADD_ABS_LO12_NC`, `R_AARCH64_CALL26`, and `.rela.data` `R_AARCH64_ABS64`) so `.text`, `.rodata`, `.data`, and `.bss` can be placed independently anywhere by GNU `ld`.
- Includes an empty non-executable `.note.GNU-stack` section so modern GCC/binutils link cleanly with zero executable-stack warnings.
- Wraps the `EM_AARCH64` `ET_REL` object in a deterministic GNU `!<arch>\n` static archive with a big-endian `/` symbol index (`timestamp=0`, `uid=0`, `gid=0`).

### 3.4 macOS `arm64-macos` Shared Library (`.dylib`, `macho.rt`, `sha256.rt`)
- Emits 16 KiB Apple Silicon `MH_DYLIB` (`filetype = 6`, no `__PAGEZERO`, `vmaddr = 0`, `LC_ID_DYLIB`, `seg_count = 3` in `LC_DYLD_CHAINED_FIXUPS`, radix prefix trie in `LC_DYLD_EXPORTS_TRIE`, `nlist_64` exports in `LC_SYMTAB`/`LC_DYSYMTAB`, and embedded ad-hoc `LC_CODE_SIGNATURE` with `execSegFlags = 0` for `MH_DYLIB`), verified via `codesign -v -v`, `clang` direct linking, and `dlopen()`/`dlsym()`.

### 3.5 AnTT-Proved (`verdict`) Library Emission (`prover/src/{theorem/foreign,verdict,verdict/staged,verdict/assuming}.rt`, `cli/rattle/src/{proofs,proved}.rt`)
- Preserves `Role::Entry` crossing metadata inside `Theorem.foreign` without altering `Theorem`'s binary serialization format (`Theorem.antt`) or conditional-verdict axiom rules.
- Exposes `Verdict::exports(&self) -> &[Crossing]` and wires it into `proved::arm64_image_with_crossings`.
- Adds `Prover::check_library` for proved libraries without `fn main()`, verifying MIR typing, header compatibility, cross-crate export satisfaction, distinct IDs, and `0 axioms`/`0 holes` in AnTT, while crates that also include a proved `fn main()` continue through full `IsVerified` (`Prover::check_program`) and still export all `Role::Entry` symbols.

---

## 4. Verification Results (All 3 Gates Passed)

### Gate 1 — Full AAPCS64 C-ABI Suite (`rattle/bootstrap/macos/tests/linux_arm64_shared_lib/run_docker_test.sh`)
Verified inside `omarchy-mobile-build:latest` (`GCC 16.1.1`) and natively on Apple Silicon macOS across 20 exported functions (`i8`, `i32`, `u64`, `bool` high-bit masking, `f32`, `f64`, `u128` Rule C.8 vs Darwin pair, 10 GPR args, 10 FP args, raw pointers, `&[u32]`/`&mut [u32]` including `(NULL, 0)`, `Small3`, `Small8`, `Pair16`, `Wide32 >16 B` + `X8` indirect return, HFAs `PairF32`/`Vec2`/`Vec4F32`, `#[unsafe(export_name = "rattle_custom_alias")]`, `.data` pointer relocation, and ARMv8.0-A LL/SC `AtomicU64`):

| Artifact | Target / Mode | Exact Size | `.text` ISA Check | Link & Runtime Verification |
|---|---|---:|---|---|
| `librattle_abi.a` | `aarch64-linux` `staticlib` | `10,684 B` | `LSE=0`, `DOTPROD/I8MM=0`, `LLSC=4` | `gcc -std=c17 -O2 -Wall -Wextra -Werror` static link (zero extra `ldd` deps) → **PASS** |
| `librattle_abi.so` | `aarch64-linux` `cdylib` | `136,120 B` | `LSE=0`, `DOTPROD/I8MM=0`, `LLSC=4` | `readelf` (`ET_DYN`, `e_entry=0`, no `PT_INTERP`, no `DF_1_PIE`, `DT_SONAME`, Shdr), `gcc` direct link AND `dlopen`/`dlsym` → **PASS** |
| `librattle_abi.dylib` | `arm64-macos` `cdylib` | `100,896 B` | native Apple Silicon | `codesign -v -v` valid, `clang` direct link AND `dlopen`/`dlsym` → **PASS** |

### Gate 2 — AnTT-Proved `auth_policy` Linked Into C17 `omarchy-mobile-auth-policy` Harness (`rattle/bootstrap/macos/tests/linux_arm64_shared_lib/auth_policy/run_auth_policy_gate.sh`)
Formally proved `#![total]` library `auth_policy_proved.rt` (`0 axioms`, `0 holes`, no `main`) exporting `rattle_auth_policy_eval`, `rattle_auth_policy_on_failure`, `rattle_auth_policy_on_enroll_change`, and `rattle_auth_policy_on_security_change` (passing/returning 24-byte `#[repr(C)] PolicyState` via Rule B.4 / `X8`):

| Artifact (from `rattle verdict`) | Exact Size | Axioms / Holes | `.text` ISA Check | C17 Auth-Policy Scenarios |
|---|---:|:---:|---|---|
| `libauth_policy_proved.a` | `3,292 B` | `0 / 0` | `LSE=0`, `DOTPROD/I8MM=0` | 12/12 upstream scenarios PASS (static link, zero extra `ldd` deps) |
| `libauth_policy_proved.so` | `136,120 B` | `0 / 0` | `LSE=0`, `DOTPROD/I8MM=0` | 12/12 upstream scenarios PASS (dynamic link via `DT_NEEDED`) |
| `libauth_policy_proved.dylib` | `100,176 B` | `0 / 0` | native Apple Silicon | `codesign -v -v` valid, `clang` link & execution PASS |

Also verified a proved library **with** `fn main() -> u8` (`IsVerified` + `verdict.exports()`) emits an identical `3,292 B` `libwith_main.a`, and verified `rattle arm64-link --crate-type cdylib|staticlib` directly.

**Negative Mutation Proof Test:** Mutating `MAX_BIOMETRIC_FAILURES: 5 → 6` in `auth_policy_proved.rt` was **rejected at compile time by AnTT (`exit=1`)** for both `staticlib` and `cdylib` with explicit counterexample (`known.args.biometric_failures = 5`, `known.if-boot_matches-eq0.value = 0`), emitting **zero `.a` or `.so` artifacts**.

### Gate 3 — ISA Hygiene, Byte-for-Byte Default Parity & Non-Regression
- **Default executable parity:** `build/rattle` (`56,186,608 B`, SHA-256 `6597a6828dc5b5d74a721ee47f9a6a76d44d8b649709c584d3af65e60dead682`) produces **100% byte-for-byte identical** executables (`cmp` exit 0) vs the PR #6 seed compiler on both `aarch64-linux` and `arm64-macos`.
- **ISA hygiene:** `objdump -d` confirms **`LSE=0`** and **`DOTPROD/I8MM=0`** across every emitted `aarch64-linux` `.so` and `.a` artifact (`LLSC=4` on `librattle_abi.{so,a}`).
- **`qemu-aarch64` status:** Checked host and local Docker images (`omarchy-mobile-build:latest`, `rust:1-slim`, `menci/archlinuxarm:base-devel`, `debian:bookworm-slim`); `qemu-aarch64` is not installed in the host or local images. All Linux ARM64 execution tests ran natively inside `linux/arm64` Docker (`omarchy-mobile-build:latest`) and ISA compliance was verified directly by `objdump -d` (`LSE=0`, `DOTPROD/I8MM=0`, ARMv8.0-A LL/SC).
- **PR #6 regression suite (`linux_arm64_dynamic/run_docker_test.sh`):** **100% PASS** inside `omarchy-mobile-build:latest` (`hello_static` zero `PT_INTERP`, `dyn_suite_arm64` `LSE=0 LLSC=100`, `dyn_suite_arm64_o3` `LSE=0 LLSC=392`).
- **`./rattle/bootstrap/macos/rattle-macos self-test`:** **PASS** (1/4 signed `build/rattle`, 2/4 native `hello`/`operations`/`x86_64-linux` ELF `63,344 B`, 3/4 AnTT-proved `proved_demo` `99,888 B` `exit=42`; 4/4 standalone Cargo `antt` not built in this worktree).
