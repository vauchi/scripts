#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Tests for scripts/ci/check-secret-leak-canary.sh (CC-27, vauchi/private#807 S3).

set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/ci/check-secret-leak-canary.sh"

PASS=0
FAIL=0

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: $label (expected='$expected', actual='$actual')" >&2
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local label="$1" needle="$2" haystack="$3"
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: $label (expected output to contain '$needle', got: $haystack)" >&2
        FAIL=$((FAIL + 1))
    fi
}

assert_not_contains() {
    local label="$1" needle="$2" haystack="$3"
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        echo "FAIL: $label (output must NOT contain '$needle', got: $haystack)" >&2
        FAIL=$((FAIL + 1))
    else
        PASS=$((PASS + 1))
    fi
}

# Helper: run the canary in a clean environment with only PATH + caller vars.
run_canary() {
    env -i PATH="$PATH" "$@" sh "$SCRIPT" 2>&1
}

# 1. Clean environment passes for every family and for 'all'
for fam in github-mirror bot-push release-signing ios-release android-release content-signing all; do
    out=$(run_canary CANARY_SECRET_FAMILIES="$fam")
    rc=$?
    assert_eq "clean env passes for $fam" "0" "$rc"
done

# 2. Clean environment passes for comma-separated list
out=$(run_canary CANARY_SECRET_FAMILIES="github-mirror,bot-push")
rc=$?
assert_eq "clean env passes for comma-separated list" "0" "$rc"

# 3. Seeded violation in each family fails (exit 1), names var, NEVER prints value
check_seeded() {
    local fam="$1" var="$2" secret="SUPER_SECRET_CANARY_VALUE_98765"
    local out rc
    out=$(run_canary CANARY_SECRET_FAMILIES="$fam" "$var=$secret")
    rc=$?
    assert_eq "seeded $var in $fam exits 1" "1" "$rc"
    assert_contains "seeded $var in $fam reports var name" "$var" "$out"
    assert_not_contains "seeded $var in $fam never prints value" "$secret" "$out"
}

check_seeded "github-mirror" "GITHUB_APP_PRIVATE_KEY"
check_seeded "bot-push" "PROJECT_ACCESS_TOKEN"
check_seeded "bot-push" "CI_PUSH_TOKEN_SWIFT"
check_seeded "release-signing" "COSIGN_KEY"
check_seeded "ios-release" "ASC_KEY_CONTENT"
check_seeded "android-release" "ANDROID_KEYSTORE"
check_seeded "android-release" "GOOGLE_PLAY_SA_JSON"
check_seeded "content-signing" "CONTENT_SIGNING_KEY"
check_seeded "all" "GITHUB_APP_ID"

# 4. Unrelated family secret does not trigger a scoped family check
out=$(run_canary CANARY_SECRET_FAMILIES="github-mirror" COSIGN_KEY="not-in-github-mirror")
rc=$?
assert_eq "unrelated family var ignored when checking github-mirror only" "0" "$rc"

# 5. Extra explicit CANARY_SECRET_VARS catches custom variable name
out=$(run_canary CANARY_SECRET_VARS="CUSTOM_SECRET_X" CUSTOM_SECRET_X="leak-val-xyz")
rc=$?
assert_eq "CANARY_SECRET_VARS catches leak" "1" "$rc"
assert_contains "CANARY_SECRET_VARS names var" "CUSTOM_SECRET_X" "$out"
assert_not_contains "CANARY_SECRET_VARS never prints value" "leak-val-xyz" "$out"

# 6. Empty config fails (exit 2) — never silently passes
out=$(run_canary)
rc=$?
assert_eq "empty config exits 2" "2" "$rc"

# 7. Unknown family fails (exit 2) — typo never silently passes
out=$(run_canary CANARY_SECRET_FAMILIES="nonexistent-family")
rc=$?
assert_eq "unknown family exits 2" "2" "$rc"

echo "check-secret-leak-canary.test.sh: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
