#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# Verifies that hooks/pre-push runs check-implemented-scenarios.py locally
# before pushing when features/ is available in the workspace, so unknown
# @scenario: annotations fail in <1s locally instead of after a CI run
# (2026-12-05-approval-asked-for-a-merge-request-not-read, core!2525, core!2547).

set -euo pipefail

DIR="$(cd "$(dirname "$0")/../.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

passed=0
failed=0

# Extract run_scenario_names_check from hooks/pre-push (same pattern as
# pre-push-doc-naming.test.sh) so we test the real hook logic without running
# cargo/nextest.
{
    printf 'set -eu\n'
    awk '/^run_scenario_names_check\(\)/{copy=1} copy{print} copy && /^\}$/{exit}' "$DIR/hooks/pre-push"
    printf 'run_scenario_names_check "$1" "$2" "$3" "$4"\n'
} > "$work/runner.sh"

# Build a minimal workspace with scripts/, features/, and a test repo.
mkdir -p "$work/ws/features" "$work/ws/scripts/scripts"
ln -s "$DIR/scripts/check-implemented-scenarios.py" "$work/ws/scripts/scripts/check-implemented-scenarios.py"
cat > "$work/ws/features/contact_exchange.feature" <<'FEAT'
Feature: Contact exchange

  Scenario: Exchange cards in person
    Given Alice and Bob meet
FEAT

make_repo() {
    local name="$1" annotation="$2"
    local repo="$work/ws/$name"
    mkdir -p "$repo/tests"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email t@example.com
    git -C "$repo" config user.name Test
    git -C "$repo" config commit.gpgsign false
    printf 'fn base() {}\n' > "$repo/tests/base.rs"
    git -C "$repo" add tests/base.rs
    git -C "$repo" commit -q -m "chore: base"
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" checkout -q -b feature/test
    printf '%s\n#[test]\nfn sample() {}\n' "$annotation" > "$repo/tests/new_test.rs"
    git -C "$repo" add tests/new_test.rs
    git -C "$repo" commit -q -m "test: add sample"
    printf '%s' "$repo"
}

check() {
    local label="$1" want="$2" repo="$3" ws="$4" base status
    base=$(git -C "$repo" merge-base HEAD origin/main)
    if bash "$work/runner.sh" "$repo" "$ws" "$base" "feature/test" > "$work/out" 2>&1; then
        status=0
    else
        status=$?
    fi
    if [[ "$status" == "$want" ]]; then
        passed=$((passed + 1))
        printf '  PASS  %s\n' "$label"
    else
        failed=$((failed + 1))
        printf '  FAIL  %s (want exit %s, got %s)\n' "$label" "$want" "$status" >&2
        cat "$work/out" >&2
    fi
}

bad_repo=$(make_repo repo_bad "// @scenario: contact_exchange :: Nonexistent scenario name")
good_repo=$(make_repo repo_good "// @scenario: contact_exchange :: Exchange cards in person")
internal_repo=$(make_repo repo_internal "// @internal")

check "unknown @scenario annotation is blocked" 1 "$bad_repo" "$work/ws"
check "existing @scenario annotation passes" 0 "$good_repo" "$work/ws"
check "@internal annotation passes" 0 "$internal_repo" "$work/ws"

# When features/ is absent (standalone repo clone), the check skips cleanly.
mkdir -p "$work/ws_nofeat/scripts/scripts"
ln -s "$DIR/scripts/check-implemented-scenarios.py" "$work/ws_nofeat/scripts/scripts/check-implemented-scenarios.py"
check "missing features/ skips without failing" 0 "$bad_repo" "$work/ws_nofeat"

printf 'pre-push-scenario-names.test: %s passed, %s failed\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]
