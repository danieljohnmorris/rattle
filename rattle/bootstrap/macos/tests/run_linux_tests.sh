#!/usr/bin/env bash
# Runs the programs that build_linux_tests.sh built, on ARM64 Linux, and checks their exit codes.
# Run it from the folder of the programs. It needs gcc, and docker for the musl programs.
set -uo pipefail

if [ "$(uname -s)-$(uname -m)" != "Linux-aarch64" ]; then
  echo "Run this on ARM64 Linux." >&2
  exit 2
fi

failed=0

# expect CODE PROGRAM [ARGS...]
expect() {
  local want=$1
  shift
  local got=0
  timeout 120 "$@" || got=$?
  if [ "$got" = "$want" ]; then
    echo "[PASS] $1: exit $got"
  else
    echo "[FAIL] $1: exit $got, expected $want"
    failed=1
  fi
}

for level in baseline o3; do
  echo "== $level"
  RATTLE_ARM64_TEST=verified_ok expect 0 "./suite-$level" alpha beta42
  expect 0 "./fs_test-$level"
  expect 55 "./casts-$level"
  expect 55 "./remainder-$level"
  expect 42 "./sockets-$level"
  expect 42 "./thread_stack-$level"
  expect 42 "./epoll-$level"
  expect 0 "./exec_flock-$level"
  expect 0 "./cpu_lse-$level"
done
expect 0 ./cpu_lse-lse
expect 42 ./proved_demo

echo "== glibc"
gcc -shared -fPIC -O2 -Wall -Wextra -o libdyn_test.so libdyn_test.c
for level in baseline o3; do
  RATTLE_DYN_ENV=dynamic_ok expect 0 "./dyn_glibc-$level" dynarg
done

echo "== musl"
if command -v docker >/dev/null; then
  docker run --rm -v "$PWD:/t" -w /t alpine:3.21 sh -c '
    apk add --no-cache gcc musl-dev >/dev/null
    mkdir -p musl
    gcc -shared -fPIC -O2 -Wall -Wextra -o musl/libdyn_test.so libdyn_test.c
    cp dyn_musl-baseline dyn_musl-o3 musl/
    failed=0
    for level in baseline o3; do
      got=0
      RATTLE_DYN_ENV=dynamic_ok timeout 120 ./musl/dyn_musl-$level dynarg || got=$?
      if [ "$got" = 0 ]; then echo "[PASS] dyn_musl-$level: exit 0"
      else echo "[FAIL] dyn_musl-$level: exit $got, expected 0"; failed=1; fi
    done
    exit $failed
  ' || failed=1
else
  echo "[FAIL] docker is needed for the musl programs"
  failed=1
fi

if [ "$failed" = 0 ]; then
  echo "All ARM64 Linux programs passed."
else
  echo "Some ARM64 Linux programs failed." >&2
fi
exit $failed
