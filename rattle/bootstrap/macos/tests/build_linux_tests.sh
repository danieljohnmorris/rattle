#!/usr/bin/env bash
# Builds the ARM64 Linux test programs on this Mac, for run_linux_tests.sh to run on ARM64 Linux.
# Usage: build_linux_tests.sh [OUT]   (OUT defaults to build/linux; RATTLE and THREADS can be set)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
RATTLE_DIR="$(cd "$HERE/../../.." && pwd)"
REPO_DIR="$(dirname "$RATTLE_DIR")"
RATTLE="${RATTLE:-$REPO_DIR/build/rattle}"
OUT="${1:-$REPO_DIR/build/linux}"
THREADS="${THREADS:-$(sysctl -n hw.ncpu)}"
TESTS=bootstrap/macos/tests

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
cd "$RATTLE_DIR"

# build NAME SOURCE OUTPUT [FLAGS...]
build() {
  local name=$1 source=$2 output=$3
  shift 3
  echo "== $output"
  "$RATTLE" build --unproved --target aarch64-linux "$@" \
    --crate-name "$name" --output "$OUT/$output" --threads "$THREADS" \
    --library-crates core,os,access,heap,global,alloc,std \
    core=library/core/src/lib.rt \
    os=library/os/src/lib.rt,core \
    global=library/global/src/lib.rt,core \
    access=library/access/src/lib.rt,core,os \
    alloc=library/alloc/src/lib.rt,core,global \
    heap=library/heap/src/lib.rt,core,os,access,alloc \
    std=library/std/src/lib.rt,core,os,access,heap,global,alloc \
    "$name=$source,core,os,std"
}

# Static programs, at both levels.
for program in suite:linux_arm64_suite fs_test:fs_test casts:casts remainder:remainder \
  sockets:sockets thread_stack:thread_stack epoll:epoll exec_flock:linux_exec_flock cpu_lse:arm64_cpu_lse; do
  name=${program%%:*}
  source=$TESTS/${program#*:}/src/main.rt
  build "$name" "$source" "$name-baseline" --baseline
  build "$name" "$source" "$name-o3" -O3 --whole-program --no-fallback
done
build cpu_lse "$TESTS/arm64_cpu_lse/src/main.rt" cpu_lse-lse --cpu armv8.1-lse

# Dynamic programs: glibc's loader by default, and musl's.
dynamic=$TESTS/linux_arm64_dynamic
build dyn_suite "$dynamic/src/main.rt" dyn_glibc-baseline --baseline --image '$ORIGIN/libdyn_test.so'
build dyn_suite "$dynamic/src/main.rt" dyn_glibc-o3 -O3 --whole-program --no-fallback \
  --image '$ORIGIN/libdyn_test.so'
build dyn_suite "$dynamic/src/main.rt" dyn_musl-baseline --baseline --image '$ORIGIN/libdyn_test.so' \
  --dynamic-linker /lib/ld-musl-aarch64.so.1
build dyn_suite "$dynamic/src/main.rt" dyn_musl-o3 -O3 --whole-program --no-fallback \
  --image '$ORIGIN/libdyn_test.so' --dynamic-linker /lib/ld-musl-aarch64.so.1
cp "$dynamic/libdyn_test.c" "$OUT/"

echo "== proved_demo"
./bootstrap/macos/rattle-macos prove "$TESTS/proved_demo/proved_demo.rt" -o "$OUT/proved_demo" \
  --proof "Lib.antt=$TESTS/proved_demo/proofs.antt" --target aarch64-linux

cp "$HERE/run_linux_tests.sh" "$OUT/"
echo "Built the ARM64 Linux programs in $OUT"
