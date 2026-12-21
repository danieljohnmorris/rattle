#!/usr/bin/env bash
# Copyright 2026 Anthropic PBC
# SPDX-License-Identifier: Apache-2.0
#
# End-to-end verification of repeatable `--image <lib>` on both:
#   1. Native Apple Silicon `arm64-macos` (baseline + `-O3`, `codesign -v -v`, `otool -L`)
#   2. `aarch64-linux` Docker (baseline + `-O3 --whole-program --no-fallback`, `readelf -d`,
#      relative-path & colon-path DT_RUNPATH hardening, `LSE=0 LLSC>0`, and optional
#      `qemu-aarch64 -cpu cortex-a53` 0-SIGILL check)
#   3. CLI negative checks (empty `--image ""`, multiple `--image` on `--target x86_64-linux`)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
RATTLE="${RATTLE:-$REPO_DIR/build/rattle}"
LIB="$REPO_DIR/rattle/library"
IMAGE="${DOCKER_IMAGE:-rust:1-slim}"

if [ ! -x "$RATTLE" ]; then
  echo "error: compiler not found at $RATTLE (set RATTLE=/path/to/rattle)" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rattle-arm64-multi-image-XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

STD_ARGS=(
  --library-crates core,os,access,heap,global,alloc,std
  "core=$LIB/core/src/lib.rt"
  "os=$LIB/os/src/lib.rt,core"
  "global=$LIB/global/src/lib.rt,core"
  "access=$LIB/access/src/lib.rt,core,os"
  "alloc=$LIB/alloc/src/lib.rt,core,global"
  "heap=$LIB/heap/src/lib.rt,core,os,access,alloc"
  "std=$LIB/std/src/lib.rt,core,os,access,heap,global,alloc"
)

EXPECTED="multi_image ok: mix=25 fold=19 scale=6 tag=142"

echo "=== 1. CLI negative checks ==="
if "$RATTLE" build --unproved --target aarch64-linux --crate-name multi \
    --image "" --output "$TMP_DIR/bad_empty" "${STD_ARGS[@]}" \
    "multi=$SCRIPT_DIR/src/main.rt,core,os,std" >/dev/null 2>&1; then
  echo "FAIL: empty --image should have been rejected" >&2
  exit 1
fi

if "$RATTLE" build --unproved --target x86_64-linux --crate-name multi \
    --image libalpha.so --image libbeta.so --output "$TMP_DIR/bad_x64" "${STD_ARGS[@]}" \
    "multi=$SCRIPT_DIR/src/main.rt,core,os,std" >/dev/null 2>&1; then
  echo "FAIL: multiple --image on x86_64-linux should have been rejected" >&2
  exit 1
fi
echo "  [PASS] CLI negative checks rejected empty --image and x86_64 multi-image"

echo "=== 2. Native arm64-macos 2-dylib FFI test (baseline + -O3) ==="
mkdir -p "$TMP_DIR/macos"
cc -shared -fPIC -O2 -Wall -Wextra \
  -install_name "@executable_path/libalpha.dylib" \
  -o "$TMP_DIR/macos/libalpha.dylib" "$SCRIPT_DIR/libalpha.c"
cc -shared -fPIC -O2 -Wall -Wextra \
  -install_name "@executable_path/libbeta.dylib" \
  -o "$TMP_DIR/macos/libbeta.dylib" "$SCRIPT_DIR/libbeta.c"

"$RATTLE" build --unproved --target arm64-macos --crate-name multi_image \
  --image "@executable_path/libalpha.dylib" \
  --image "@executable_path/libbeta.dylib" \
  --output "$TMP_DIR/macos/multi_macos" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target arm64-macos -O3 --whole-program --no-fallback \
  --crate-name multi_image \
  --image "@executable_path/libalpha.dylib" \
  --image "@executable_path/libbeta.dylib" \
  --output "$TMP_DIR/macos/multi_macos_o3" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target arm64-macos --crate-name multi_image \
  --image "/usr/lib/libSystem.B.dylib" \
  --image "@executable_path/libalpha.dylib" \
  --image "@executable_path/libbeta.dylib" \
  --output "$TMP_DIR/macos/multi_macos_with_libsystem" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

for bin in "$TMP_DIR/macos/multi_macos" "$TMP_DIR/macos/multi_macos_o3" "$TMP_DIR/macos/multi_macos_with_libsystem"; do
  codesign -v -v "$bin" >/dev/null 2>&1
  otool -L "$bin" | grep -q "@executable_path/libalpha.dylib"
  otool -L "$bin" | grep -q "@executable_path/libbeta.dylib"
  LIBSYS_COUNT="$(otool -L "$bin" | grep -c "/usr/lib/libSystem.B.dylib")"
  test "$LIBSYS_COUNT" -eq 1
  OUT="$("$bin")"
  test "$OUT" = "$EXPECTED"
  echo "  [PASS] $(basename "$bin"): $OUT (libSystem entries=$LIBSYS_COUNT)"
done

echo "=== 3. aarch64-linux 2-.so FFI test (baseline, -O3, DT_RUNPATH hardening, LSE=0) ==="
mkdir -p "$TMP_DIR/linux/dir_a" "$TMP_DIR/linux/dir_b"
docker run --rm --platform linux/arm64 \
  -v "$SCRIPT_DIR:/src:ro" -v "$TMP_DIR/linux:/out" "$IMAGE" \
  sh -eu -c '
    gcc -shared -fPIC -O2 -Wall -Wextra -o /out/libalpha.so /src/libalpha.c
    gcc -shared -fPIC -O2 -Wall -Wextra -o /out/libbeta.so /src/libbeta.c
    cp /out/libalpha.so /out/dir_a/libalpha.so
    cp /out/libbeta.so /out/dir_b/libbeta.so
  '

"$RATTLE" build --unproved --target aarch64-linux --crate-name multi_image \
  --image '$ORIGIN/libalpha.so' \
  --image '$ORIGIN/libbeta.so' \
  --output "$TMP_DIR/linux/multi_linux" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target aarch64-linux -O3 --whole-program --no-fallback \
  --crate-name multi_image \
  --image '$ORIGIN/libalpha.so' \
  --image '$ORIGIN/libbeta.so' \
  --output "$TMP_DIR/linux/multi_linux_o3" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target aarch64-linux --crate-name multi_image \
  --image './libalpha.so' \
  --image './libbeta.so' \
  --output "$TMP_DIR/linux/multi_linux_rel" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target aarch64-linux --crate-name multi_image \
  --image '/t/dir_a/libalpha.so' \
  --image '/t/dir_b/libbeta.so' \
  --output "$TMP_DIR/linux/multi_linux_abs" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

"$RATTLE" build --unproved --target aarch64-linux --crate-name multi_image \
  --image '/tmp/bad:dir/libalpha.so' \
  --image './libbeta.so' \
  --output "$TMP_DIR/linux/multi_linux_colon" --threads 8 \
  "${STD_ARGS[@]}" \
  "multi_image=$SCRIPT_DIR/src/main.rt,core,os,std"

docker run --rm --platform linux/arm64 -v "$TMP_DIR/linux:/t:ro" "$IMAGE" sh -eu -c '
  EXPECTED="multi_image ok: mix=25 fold=19 scale=6 tag=142"

  for bin in /t/multi_linux /t/multi_linux_o3 /t/multi_linux_rel /t/multi_linux_abs; do
    readelf -d "$bin" | grep -F "Shared library: [libalpha.so]" >/dev/null
    readelf -d "$bin" | grep -F "Shared library: [libbeta.so]" >/dev/null
    OUT="$("$bin")"
    test "$OUT" = "$EXPECTED"
    echo "  [PASS] $(basename "$bin"): $OUT"
  done

  # Relative --image must emit $ORIGIN only (zero `.` or CWD)
  readelf -d /t/multi_linux_rel | grep -F "Library runpath: [\$ORIGIN]" >/dev/null
  ! readelf -d /t/multi_linux_rel | grep -E "Library runpath: .*(\.:|:\.|^\.)" >/dev/null

  # Absolute distinct dirs deduplicate and order explicit dirs before $ORIGIN
  readelf -d /t/multi_linux_abs | grep -F "Library runpath: [/t/dir_a:/t/dir_b:\$ORIGIN]" >/dev/null

  # Colon-bearing dir must never leak into DT_RUNPATH
  readelf -d /t/multi_linux_colon | grep -F "Library runpath: [\$ORIGIN]" >/dev/null

  # Verify ARMv8.0-A zero-LSE .text
  for bin in /t/multi_linux /t/multi_linux_o3; do
    TEXT_RANGE=$(readelf -lW "$bin" | awk "/LOAD.*R E/ {print \$2, \$5}")
    set -- $TEXT_RANGE
    OFF=$1; LEN=$2
    STOP=$(printf 0x%x $((OFF + LEN)))
    LSE=$(objdump -D -b binary -m aarch64 --start-address="$OFF" --stop-address="$STOP" "$bin" | grep -Eic "[[:space:]](cas|ldadd|swp|ldset|ldclr|ldeor|ldsmax|ldsmin|ldumax|ldumin|stadd|stset|stclr|steor)[abhl]*[[:space:]]" || true)
    LLSC=$(objdump -D -b binary -m aarch64 --start-address="$OFF" --stop-address="$STOP" "$bin" | grep -Eic "[[:space:]](ldaxr|stlxr)[bh]?[[:space:]]" || true)
    echo "  $(basename "$bin") .text: LSE=$LSE LLSC=$LLSC"
    test "$LSE" -eq 0 && test "$LLSC" -gt 0
  done
'

if docker image inspect omarchy-cortex-a53-verify:latest >/dev/null 2>&1; then
  echo "=== 4. Cortex-A53 QEMU (ARMv8.0-A) 0-SIGILL check ==="
  docker run --rm --platform linux/arm64 -v "$TMP_DIR/linux:/t:ro" omarchy-cortex-a53-verify:latest \
    sh -eu -c '
      OUT="$(qemu-aarch64 -cpu cortex-a53 /t/multi_linux)"
      test "$OUT" = "multi_image ok: mix=25 fold=19 scale=6 tag=142"
      OUT_O3="$(qemu-aarch64 -cpu cortex-a53 /t/multi_linux_o3)"
      test "$OUT_O3" = "multi_image ok: mix=25 fold=19 scale=6 tag=142"
      echo "  [PASS] qemu-aarch64 -cpu cortex-a53 (baseline & -O3): 0 SIGILL"
    '
fi

echo "ALL ARM64 MULTI-IMAGE CHECKS PASSED!"
