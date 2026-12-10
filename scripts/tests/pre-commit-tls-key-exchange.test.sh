#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# The pre-commit hook runs VRS07 (check-tls-key-exchange.py) on the
# repository being committed and blocks on a finding
# (vauchi/private#1564). Runs the real hook in a throwaway workspace, in
# both directions (CC-27).

set -uo pipefail

DIR="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$DIR/hooks/pre-commit"
CHECK="$DIR/scripts/check-tls-key-exchange.py"

[ -f "$HOOK" ] || { echo "FAIL: hook not found at $HOOK" >&2; exit 1; }
[ -f "$CHECK" ] || { echo "FAIL: check not found at $CHECK" >&2; exit 1; }

pass=0
fail=0

# run_case <label> <path> <content> <want: block|allow> [after staging] [hook]
#   after staging: a second content written to the working tree only
#   hook: the hook to run, the real one by default
run_case() {
    label=$1; path=$2; content=$3; want=$4; unstaged=${5:-}; hook=${6:-$HOOK}

    ws=$(mktemp -d)
    mkdir -p "$ws/repo/$(dirname "$path")"
    git -C "$ws/repo" init --quiet
    git -C "$ws/repo" config user.email t@example.com
    git -C "$ws/repo" config user.name Test
    printf '%s\n' "$content" > "$ws/repo/$path"
    git -C "$ws/repo" add "$path"
    [ -n "$unstaged" ] && printf '%s\n' "$unstaged" > "$ws/repo/$path"

    out=$( (cd "$ws/repo" && bash "$hook") 2>&1 )
    code=$?
    blocked=no
    [ "$code" -ne 0 ] && printf '%s' "$out" | grep -q 'VRS07' && blocked=yes

    if { [ "$want" = block ] && [ "$blocked" = yes ]; } || { [ "$want" = allow ] && [ "$code" -eq 0 ]; }; then
        pass=$((pass + 1)); echo "  PASS  $label"
    else
        fail=$((fail + 1)); echo "  FAIL  $label (exit $code)"; printf '%s\n' "$out" | tail -5
    fi
    rm -rf "$ws"
}

run_case "a classical-only list in a server is blocked" "server.js" \
    'tls.createServer({ ecdhCurve: "X25519:prime256v1:secp384r1" })' block
run_case "the same list with the hybrid group first is allowed" "server.js" \
    'tls.createServer({ ecdhCurve: "X25519MLKEM768:X25519" })' allow
run_case "rustls without prefer-post-quantum is blocked" "Cargo.toml" \
    "$(printf '[dependencies]\nrustls = { version = "0.23", default-features = false, features = ["aws_lc_rs"] }')" block
run_case "a repository of prose alone is allowed" "notes.md" \
    'ecdhCurve: "X25519:prime256v1"' allow

CLASSICAL='tls.createServer({ ecdhCurve: "X25519" })'
HYBRID='tls.createServer({ ecdhCurve: "X25519MLKEM768:X25519" })'
run_case "a bad staged file fixed in the working tree only is blocked" "server.js" "$CLASSICAL" block "$HYBRID"
run_case "a good staged file broken in the working tree only is allowed" "server.js" "$HYBRID" allow "$CLASSICAL"

# The hook finds the check beside itself. A copy of the hook with no
# check beside it must block, not skip.
lonely=$(mktemp -d)
mkdir -p "$lonely/hooks"
cp "$HOOK" "$lonely/hooks/pre-commit"
run_case "a hook with no check beside it blocks" "server.js" "$HYBRID" block "" "$lonely/hooks/pre-commit"
rm -rf "$lonely"

echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
