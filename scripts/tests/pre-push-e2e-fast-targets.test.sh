#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# Local e2e pre-push runs fast unit/config/contract targets rather than the
# 25-30 minute 6-device `--test it` matrix (which runs across isolated split
# lanes in CI). Setting VAUCHI_E2E_PREPUSH_FULL=1 opts back into --all-targets.

set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
hook=${HOOK:-$root/hooks/pre-push}
branch=$(awk '
    /^        e2e\)$/ { found = 1 }
    found { print }
    found && /^            ;;$/ { exit }
' "$hook")
[ -n "$branch" ] || { echo 'FAIL: e2e branch missing from pre-push hook' >&2; exit 1; }

eval_cmd() {
    # shellcheck disable=SC2016
    "$@" bash -eu -c '
        REPO_ROOT="/fixture/e2e"
        TEST_CMD=(cargo nextest run)
        eval "case e2e in $1 esac"
        printf "%s\n" "${TEST_CMD[*]}"
    ' _ "$branch"
}

default_cmd=$(eval_cmd env -u VAUCHI_E2E_PREPUSH_FULL)
case "$default_cmd" in
    *"--all-targets"*)
        printf 'FAIL: default e2e pre-push must not run --all-targets, got: %s\n' "$default_cmd" >&2
        exit 1
        ;;
    *"--lib --test nextest_config --test relay_clock --test release_lanes --test yaml_loader"*)
        ;;
    *)
        printf 'FAIL: default e2e pre-push missing fast targets, got: %s\n' "$default_cmd" >&2
        exit 1
        ;;
esac

full_cmd=$(eval_cmd env VAUCHI_E2E_PREPUSH_FULL=1)
case "$full_cmd" in
    *"--all-targets"*)
        ;;
    *)
        printf 'FAIL: VAUCHI_E2E_PREPUSH_FULL=1 must run --all-targets, got: %s\n' "$full_cmd" >&2
        exit 1
        ;;
esac

echo 'pre-push-e2e-fast-targets: 2 passed'
