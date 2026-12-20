#!/usr/bin/env bash
# Copyright 2026 Anthropic PBC
# SPDX-License-Identifier: Apache-2.0
#
# Gate 2: AnTT-proved `auth_policy_proved.rt` (0 axioms, 0 holes, NO `main` required!)
# emitted via `rattle verdict` into:
#   - `libauth_policy_proved.a`  (aarch64-linux staticlib)
#   - `libauth_policy_proved.so` (aarch64-linux cdylib)
#   - `libauth_policy_proved.dylib` (arm64-macos cdylib)
# Linked directly into `omarchy_auth_policy_harness.c` inside `omarchy-mobile-build:latest`
# running all upstream `auth-policy-test.sh` scenarios, PLUS negative-mutation proof check!

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../../../../../.." && pwd)"
RATTLE="${RATTLE:-$REPO_DIR/build/rattle}"
PROVE_PY="$REPO_DIR/rattle/bootstrap/macos/prove_macos.py"
LOGIC_CACHE="${LOGIC_CACHE:-$REPO_DIR/build/logic-cache}"
IMAGE="${DOCKER_IMAGE:-omarchy-mobile-build:latest}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rattle-auth-policy-gate2-XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== 1. Formally prove auth_policy_proved.rt (0 axioms, 0 holes) and emit .a, .so, .dylib ==="
python3 "$PROVE_PY" \
  --rattle "$RATTLE" --logic-cache "$LOGIC_CACHE" --work "$TMP_DIR/work_a" \
  --target aarch64-linux --crate-type staticlib --crate-name auth_policy_proved \
  --proof "Lib.antt=$SCRIPT_DIR/proofs.antt" \
  "$SCRIPT_DIR/auth_policy_proved.rt" "$TMP_DIR/libauth_policy_proved.a"

python3 "$PROVE_PY" \
  --rattle "$RATTLE" --logic-cache "$LOGIC_CACHE" --work "$TMP_DIR/work_so" \
  --target aarch64-linux --crate-type cdylib --crate-name auth_policy_proved \
  --proof "Lib.antt=$SCRIPT_DIR/proofs.antt" \
  "$SCRIPT_DIR/auth_policy_proved.rt" "$TMP_DIR/libauth_policy_proved.so"

python3 "$PROVE_PY" \
  --rattle "$RATTLE" --logic-cache "$LOGIC_CACHE" --work "$TMP_DIR/work_dylib" \
  --target arm64-macos --crate-type cdylib --crate-name auth_policy_proved \
  --proof "Lib.antt=$SCRIPT_DIR/proofs.antt" \
  "$SCRIPT_DIR/auth_policy_proved.rt" "$TMP_DIR/libauth_policy_proved.dylib"

# Confirm 0 axioms (no `.axioms` sidecar written!)
test ! -e "$TMP_DIR/libauth_policy_proved.a.axioms"
test ! -e "$TMP_DIR/libauth_policy_proved.so.axioms"
test ! -e "$TMP_DIR/libauth_policy_proved.dylib.axioms"
codesign -v -v "$TMP_DIR/libauth_policy_proved.dylib"
ls -lh "$TMP_DIR"/libauth_policy_proved.{a,so,dylib}

echo "=== 2. Link C17 omarchy-mobile-auth-policy harness against .a and .so & run all scenarios ==="
docker run --rm --platform linux/arm64 \
  -v "$SCRIPT_DIR:/src:ro" -v "$TMP_DIR:/t" "$IMAGE" bash -euo pipefail -c '
  # ISA check on proved .a and .so (LSE=0, dotprod/i8mm=0)
  for f in /t/libauth_policy_proved.a /t/libauth_policy_proved.so; do
    DIS=$(objdump -d "$f")
    LSE=$(printf "%s\n" "$DIS" | grep -Eic "[[:space:]](cas|ldadd|swp|ldset|ldclr|ldeor|stadd|stset|stclr|steor)[abhl]*[[:space:]]" || true)
    DOT=$(printf "%s\n" "$DIS" | grep -Eic "[[:space:]]([su]dot|smmla|ummla|usmmla|bfdot|bfmmla)[[:space:]]" || true)
    echo "$f .text: LSE=$LSE DOTPROD_I8MM=$DOT"
    test "$LSE" -eq 0 && test "$DOT" -eq 0
  done

  gcc -std=c17 -O2 -Wall -Wextra -Werror \
    /src/omarchy_auth_policy_harness.c /t/libauth_policy_proved.a -o /t/auth-policy-static
  gcc -std=c17 -O2 -Wall -Wextra -Werror \
    /src/omarchy_auth_policy_harness.c /t/libauth_policy_proved.so -Wl,-rpath,/t -o /t/auth-policy-shared

  # Verify zero extra dynamic deps on static build, clean DT_NEEDED on shared build
  ! ldd /t/auth-policy-static | grep -q "auth_policy"
  ldd /t/auth-policy-shared | grep -q "libauth_policy_proved.so => /t/libauth_policy_proved.so"

  run_suite() {
    local BIN="$1"
    local STATE_DIR="$2"
    rm -rf "$STATE_DIR"
    export OMARCHY_AUTH_POLICY_TEST_ROOT="$STATE_DIR"
    export OMARCHY_AUTH_POLICY_TEST_USER
    OMARCHY_AUTH_POLICY_TEST_USER=$(id -un)
    export OMARCHY_AUTH_POLICY_TEST_BOOT_ID="boot-a"
    export OMARCHY_AUTH_POLICY_TEST_NOW=1000000

    # 1. Default state -> reboot denied
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"reboot\"" <<<"$status"

    # 2. Primary success -> allowed with 259200s remaining, mode 644
    "$BIN" primary-success >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":true" <<<"$status"
    grep -q "\"remainingSeconds\":259200" <<<"$status"
    state_file="$STATE_DIR/$(id -u).state"
    [[ $(stat -c "%a" "$state_file") = 644 ]]

    # 3. 4 biometric failures still allowed, 5th locks out
    for _ in 1 2 3 4; do "$BIN" biometric-failure >/dev/null; done
    status=$("$BIN" status)
    grep -q "\"allowed\":true" <<<"$status"
    grep -q "\"failures\":4" <<<"$status"

    "$BIN" biometric-failure >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"failures\"" <<<"$status"

    # 4. 72h timeout boundary (72h - 1s allowed, 72h denied)
    "$BIN" primary-success >/dev/null
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 72 * 60 * 60 - 1)) status=$("$BIN" status)
    grep -q "\"allowed\":true" <<<"$status"
    grep -q "\"remainingSeconds\":1" <<<"$status"
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 72 * 60 * 60)) status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"timeout\"" <<<"$status"

    # 5. Clock rollback fail-closed on status
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 - 1)) status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"timeout\"" <<<"$status"

    # 6. Reboot invalidation (boot_id mismatch)
    "$BIN" primary-success >/dev/null
    OMARCHY_AUTH_POLICY_TEST_BOOT_ID="boot-b" status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"reboot\"" <<<"$status"

    # 7. Security change lockout
    "$BIN" primary-success >/dev/null
    "$BIN" security-change >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"security-change\"" <<<"$status"

    # 8. Enroll-change inside 180s grace window preserves state AND inode
    OMARCHY_AUTH_POLICY_TEST_NOW=1000000
    OMARCHY_AUTH_POLICY_TEST_BOOT_ID="boot-a"
    "$BIN" primary-success >/dev/null
    inode_before=$(stat -c "%i" "$state_file")
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 180)) "$BIN" enroll-change >/dev/null
    inode_after=$(stat -c "%i" "$state_file")
    [[ $inode_before = "$inode_after" ]]
    status=$(OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 180)) "$BIN" status)
    grep -q "\"allowed\":true" <<<"$status"

    # 9. Enroll-change outside grace window (181s) locks out
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 181)) "$BIN" enroll-change >/dev/null
    status=$(OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 + 181)) "$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"security-change\"" <<<"$status"

    # 10. Backward clock step on enroll-change fails closed
    "$BIN" primary-success >/dev/null
    OMARCHY_AUTH_POLICY_TEST_NOW=$((1000000 - 1)) "$BIN" enroll-change >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"security-change\"" <<<"$status"

    # 11. Cannot clear restricted state, biometric failure, or reboot
    "$BIN" enroll-change >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"security-change\"" <<<"$status"

    "$BIN" primary-success >/dev/null
    "$BIN" biometric-failure >/dev/null
    "$BIN" enroll-change >/dev/null
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"security-change\"" <<<"$status"

    "$BIN" primary-success >/dev/null
    OMARCHY_AUTH_POLICY_TEST_BOOT_ID="boot-c" "$BIN" enroll-change >/dev/null
    status=$(OMARCHY_AUTH_POLICY_TEST_BOOT_ID="boot-c" "$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"reboot\"" <<<"$status"

    # 12. Corrupted overlong boot_id fails closed
    long_field=$(printf "%090d" 0 | tr 0 a)
    cat > "$state_file" <<EOF
boot_id=$long_field
last_primary=1000000
biometric_failures=0
primary_required=0
required_reason=none
EOF
    status=$("$BIN" status)
    grep -q "\"allowed\":false" <<<"$status"
    grep -q "\"reason\":\"reboot\"" <<<"$status"

    echo "  [PASS] All 12 auth-policy scenarios passed on $BIN"
  }

  run_suite /t/auth-policy-static /t/state-static
  run_suite /t/auth-policy-shared /t/state-shared
'

echo "=== 3. Negative Mutation Proof Test (MAX_BIOMETRIC_FAILURES 5 -> 6 MUST be rejected by AnTT) ==="
sed 's/const MAX_BIOMETRIC_FAILURES: u32 = 5;/const MAX_BIOMETRIC_FAILURES: u32 = 6;/' \
  "$SCRIPT_DIR/auth_policy_proved.rt" > "$TMP_DIR/auth_policy_mutated.rt"

MUT_A="$TMP_DIR/libauth_policy_mutated.a"
MUT_SO="$TMP_DIR/libauth_policy_mutated.so"
set +e
python3 "$PROVE_PY" \
  --rattle "$RATTLE" --logic-cache "$LOGIC_CACHE" --work "$TMP_DIR/work_mut_a" \
  --target aarch64-linux --crate-type staticlib --crate-name auth_policy_mutated \
  --proof "Lib.antt=$SCRIPT_DIR/proofs.antt" \
  "$TMP_DIR/auth_policy_mutated.rt" "$MUT_A" > "$TMP_DIR/mut_a.log" 2>&1
RC_MUT_A=$?

python3 "$PROVE_PY" \
  --rattle "$RATTLE" --logic-cache "$LOGIC_CACHE" --work "$TMP_DIR/work_mut_so" \
  --target aarch64-linux --crate-type cdylib --crate-name auth_policy_mutated \
  --proof "Lib.antt=$SCRIPT_DIR/proofs.antt" \
  "$TMP_DIR/auth_policy_mutated.rt" "$MUT_SO" > "$TMP_DIR/mut_so.log" 2>&1
RC_MUT_SO=$?
set -e

echo "Mutation staticlib exit=$RC_MUT_A (artifact exists? $(test -e "$MUT_A" && echo YES || echo NO))"
echo "Mutation cdylib    exit=$RC_MUT_SO (artifact exists? $(test -e "$MUT_SO" && echo YES || echo NO))"
grep -E 'error:|goal|counterexample|refused' "$TMP_DIR/mut_a.log" | head -n 10 || true

test "$RC_MUT_A" -ne 0 && test ! -e "$MUT_A"
test "$RC_MUT_SO" -ne 0 && test ! -e "$MUT_SO"

echo "ALL GATE 2 AnTT-PROVED AUTH-POLICY + NEGATIVE MUTATION CHECKS PASSED!"
