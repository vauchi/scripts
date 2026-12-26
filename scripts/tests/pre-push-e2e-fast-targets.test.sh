#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Local e2e pre-push excludes only the 25-30 min `it` integration binary while
# still running all unit tests and every top-level `tests/*.rs` target
# (including newly added ones). VAUCHI_E2E_PREPUSH_FULL=1 runs --all-targets.

set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
hook=${HOOK:-$root/hooks/pre-push}
branch=$(awk '
    /^        e2e\)$/ { found = 1 }
    found { print }
    found && /^            ;;$/ { exit }
' "$hook")
[ -n "$branch" ] || { echo 'FAIL: e2e branch missing from pre-push hook' >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tests/it"
touch "$work/tests/nextest_config.rs" "$work/tests/regression.rs" "$work/tests/it/main.rs"

eval_cmd() {
    local runner=$1
    shift
    # shellcheck disable=SC2016
    "$@" bash -eu -c '
        REPO_ROOT="$1"
        if [ "$2" = "nextest" ]; then
            TEST_CMD=(cargo nextest run)
        else
            TEST_CMD=(cargo test)
        fi
        eval "case e2e in $3 esac"
        printf "%s\n" "${TEST_CMD[*]}"
    ' _ "$work" "$runner" "$branch"
}

default_nextest=$(eval_cmd nextest env -u VAUCHI_E2E_PREPUSH_FULL)
expected_nextest='cargo nextest run --all-targets -E not binary(=it)'
[ "$default_nextest" = "$expected_nextest" ] || {
    printf 'FAIL: expected exact nextest cmd:\n  %s\ngot:\n  %s\n' "$expected_nextest" "$default_nextest" >&2
    exit 1
}

default_cargo=$(eval_cmd cargo env -u VAUCHI_E2E_PREPUSH_FULL)
expected_cargo='cargo test --lib --test nextest_config --test regression'
[ "$default_cargo" = "$expected_cargo" ] || {
    printf 'FAIL: expected exact cargo fallback cmd:\n  %s\ngot:\n  %s\n' "$expected_cargo" "$default_cargo" >&2
    exit 1
}

full_nextest=$(eval_cmd nextest env VAUCHI_E2E_PREPUSH_FULL=1)
expected_full='cargo nextest run --all-targets'
[ "$full_nextest" = "$expected_full" ] || {
    printf 'FAIL: expected exact full cmd:\n  %s\ngot:\n  %s\n' "$expected_full" "$full_nextest" >&2
    exit 1
}

echo 'pre-push-e2e-fast-targets: 3 passed'
