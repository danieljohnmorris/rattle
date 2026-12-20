#!/usr/bin/env bash
# Copyright 2026 Anthropic PBC
# SPDX-License-Identifier: Apache-2.0
#
# Gate 1: Full AAPCS64 C-ABI library verification:
#   - aarch64-linux `.so` (`--crate-type cdylib`): `gcc` direct link AND `dlopen`/`dlsym`
#   - aarch64-linux `.a`  (`--crate-type staticlib`): `gcc` static link (zero dynamic deps)
#   - arm64-macos `.dylib` (`--crate-type cdylib`): `codesign`, `clang` direct link, AND `dlopen`/`dlsym`
#   - ISA hygiene: LSE=0 and dotprod/i8mm=0 across emitted aarch64-linux `.so` and `.a` `.text`

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
RATTLE="${RATTLE:-$REPO_DIR/build/rattle}"
LIB="$REPO_DIR/rattle/library"
IMAGE="${DOCKER_IMAGE:-omarchy-mobile-build:latest}"

if [ ! -x "$RATTLE" ]; then
  echo "error: compiler not found at $RATTLE" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rattle-shared-lib-XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

CORE_ARGS=(
  --library-crates core
  "core=$LIB/core/src/lib.rt"
  "rattle_abi=$SCRIPT_DIR/src/lib.rt,core"
)

echo "=== 1. Emit aarch64-linux librattle_abi.so, librattle_abi.a, and arm64-macos librattle_abi.dylib ==="
"$RATTLE" build --unproved --target aarch64-linux --crate-type cdylib \
  --crate-name rattle_abi --output "$TMP_DIR/librattle_abi.so" --threads 8 "${CORE_ARGS[@]}"

"$RATTLE" build --unproved --target aarch64-linux --crate-type staticlib \
  --crate-name rattle_abi --output "$TMP_DIR/librattle_abi.a" --threads 8 "${CORE_ARGS[@]}"

"$RATTLE" build --unproved --target arm64-macos --crate-type cdylib \
  --crate-name rattle_abi --output "$TMP_DIR/librattle_abi.dylib" --threads 8 "${CORE_ARGS[@]}"

ls -lh "$TMP_DIR"/librattle_abi.{so,a,dylib}

echo "=== 2. Verify aarch64-linux .so (gcc link + dlopen) & .a (gcc static link) + ISA inside $IMAGE ==="
docker run --rm --platform linux/arm64 \
  -v "$SCRIPT_DIR:/src:ro" -v "$TMP_DIR:/t" "$IMAGE" sh -eu -c '
  echo "--- ELF64 .so header / phdr / shdr / dynamic / dynsym checks ---"
  readelf -h /t/librattle_abi.so | grep -q "DYN (Shared object file)"
  readelf -h /t/librattle_abi.so | grep -q "Entry point address:.*0x0$"
  ! readelf -lW /t/librattle_abi.so | grep -q "INTERP"
  readelf -d /t/librattle_abi.so | grep -q "SONAME.*librattle_abi.so"
  ! readelf -d /t/librattle_abi.so | grep -q "PIE"
  readelf -S /t/librattle_abi.so | grep -q "\.dynsym"
  readelf --dyn-syms /t/librattle_abi.so | grep -q "rattle_custom_alias"

  echo "--- .so ISA check (LSE=0, dotprod/i8mm=0, LLSC>0) ---"
  SO_DIS=$(objdump -d -j .text /t/librattle_abi.so)
  SO_LSE=$(printf "%s\n" "$SO_DIS" | grep -Eic "[[:space:]](cas|ldadd|swp|ldset|ldclr|ldeor|stadd|stset|stclr|steor)[abhl]*[[:space:]]" || true)
  SO_DOT=$(printf "%s\n" "$SO_DIS" | grep -Eic "[[:space:]]([su]dot|smmla|ummla|usmmla|bfdot|bfmmla)[[:space:]]" || true)
  SO_LLSC=$(printf "%s\n" "$SO_DIS" | grep -Eic "[[:space:]](ldaxr|stlxr)[bh]?[[:space:]]" || true)
  echo "librattle_abi.so .text: LSE=$SO_LSE DOTPROD_I8MM=$SO_DOT LLSC=$SO_LLSC"
  test "$SO_LSE" -eq 0 && test "$SO_DOT" -eq 0 && test "$SO_LLSC" -gt 0

  echo "--- .a archive + ET_REL .o + ISA check ---"
  ar -t /t/librattle_abi.a | grep -q "rattle_abi\.o"
  nm -s /t/librattle_abi.a | grep -q "rattle_custom_alias"
  AR_DIS=$(objdump -d /t/librattle_abi.a)
  AR_LSE=$(printf "%s\n" "$AR_DIS" | grep -Eic "[[:space:]](cas|ldadd|swp|ldset|ldclr|ldeor|stadd|stset|stclr|steor)[abhl]*[[:space:]]" || true)
  AR_DOT=$(printf "%s\n" "$AR_DIS" | grep -Eic "[[:space:]]([su]dot|smmla|ummla|usmmla|bfdot|bfmmla)[[:space:]]" || true)
  AR_LLSC=$(printf "%s\n" "$AR_DIS" | grep -Eic "[[:space:]](ldaxr|stlxr)[bh]?[[:space:]]" || true)
  echo "librattle_abi.a  .text: LSE=$AR_LSE DOTPROD_I8MM=$AR_DOT LLSC=$AR_LLSC"
  test "$AR_LSE" -eq 0 && test "$AR_DOT" -eq 0 && test "$AR_LLSC" -gt 0

  echo "--- Compile & run C host linked directly against librattle_abi.so ---"
  gcc -std=c17 -O2 -Wall -Wextra -Werror /src/host_c_test.c /t/librattle_abi.so -Wl,-rpath,/t -lm -o /t/test_so_link
  /t/test_so_link

  echo "--- Compile & run C host loading librattle_abi.so via dlopen/dlsym ---"
  gcc -std=c17 -O2 -Wall -Wextra -Werror -DUSE_DLOPEN /src/host_c_test.c -ldl -lm -o /t/test_so_dlopen
  /t/test_so_dlopen /t/librattle_abi.so

  echo "--- Compile & run C host statically linked against librattle_abi.a ---"
  gcc -std=c17 -O2 -Wall -Wextra -Werror /src/host_c_test.c /t/librattle_abi.a -lm -o /t/test_static_a
  ! ldd /t/test_static_a | grep -q "rattle_abi"
  /t/test_static_a
'

echo "=== 3. Verify native arm64-macos librattle_abi.dylib (codesign + clang link + dlopen) ==="
codesign -v -v "$TMP_DIR/librattle_abi.dylib"
nm -gU "$TMP_DIR/librattle_abi.dylib" | grep -q "_rattle_custom_alias"
clang -std=c17 -O2 -Wall -Wextra -Werror "$SCRIPT_DIR/host_c_test.c" "$TMP_DIR/librattle_abi.dylib" -lm -o "$TMP_DIR/test_dylib_link"
"$TMP_DIR/test_dylib_link"

clang -std=c17 -O2 -Wall -Wextra -Werror -DUSE_DLOPEN "$SCRIPT_DIR/host_c_test.c" -lm -o "$TMP_DIR/test_dylib_dlopen"
"$TMP_DIR/test_dylib_dlopen" "$TMP_DIR/librattle_abi.dylib"

echo "ALL GATE 1 AAPCS64 SHARED/STATIC/DYLIB TESTS PASSED!"
