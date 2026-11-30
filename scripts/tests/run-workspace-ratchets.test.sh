#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# gates:workspace-ratchets ran its checks as separate CI script lines: the
# first red one ended the job and the checks after it never ran, so three
# regressions hid behind one (vauchi/private#203). Pin that every check
# runs, which failures fail the run, and that the list in use is the one
# the job reads.

set -uo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
RUNNER="$DIR/run-workspace-ratchets.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
pass=0
fail=0

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        echo "FAIL: $1" >&2
        echo "  expected: $3" >&2
        echo "  got:      $2" >&2
    fi
}

# run <list contents>: exit code in $rc, output in $scratch/out.log
run() {
    printf '%s\n' "$1" >"$scratch/list.txt"
    bash "$RUNNER" "$scratch/list.txt" >"$scratch/out.log" 2>&1
    rc=$?
}

marker="$scratch/ran"

run "blocking|first|false
blocking|second|touch $marker.second
known-red|third|vauchi/private#1|touch $marker.third"
check "a failing blocking check fails the run" "$rc" "1"
check "the check after a failing one still runs" "$([ -f "$marker.second" ] && echo ran)" "ran"
check "the known-red check after it still runs" "$([ -f "$marker.third" ] && echo ran)" "ran"
check "the failed check is named" "$(grep -c '^FAILED: first$' "$scratch/out.log")" "1"

run "blocking|first|true
known-red|second|vauchi/private#7|false"
check "a failing known-red check does not fail the run" "$rc" "0"
check "the known-red check is reported with its issue" \
    "$(grep -c 'known red, tracked, not failing this run: second(vauchi/private#7)' "$scratch/out.log")" "1"

run "blocking|first|true
known-red|second|vauchi/private#7|true"
check "a known-red check that passes is reported as ready" \
    "$(grep -c 'make them blocking: second(vauchi/private#7)' "$scratch/out.log")" "1"
check "and the run passes" "$rc" "0"

run "blocking|first|true"
check "every blocking check passing passes the run" "$rc" "0"

run "# only a comment"
check "a list that names no check is an error, not a pass" "$rc" "2"

run "advisory|first|true"
check "an unknown kind is an error" "$rc" "2"

run "blocking||true"
check "a check without a name is an error" "$rc" "2"

run "known-red|second|false"
check "a known-red check without its issue is an error" "$rc" "2"

bash "$RUNNER" "$scratch/absent.txt" >/dev/null 2>&1
check "a list that cannot be read is an error" "$?" "2"

LIST="$DIR/workspace-ratchets.txt"
composition="python3 scripts/scripts/check-composition-architecture.py --root . --baseline scripts/composition-architecture-baseline.json"
check "the blocking composition check runs through Python" \
    "$(grep -Fxc "blocking|composition-architecture|$composition" "$LIST")" "1"
check "the list in use names nine checks" \
    "$(grep -cE '^(blocking|known-red)\|' "$LIST")" "9"
check "every check in it has a name and a command" \
    "$(grep -E '^(blocking|known-red)\|' "$LIST" | awk -F'|' '($1=="blocking" && NF!=3) || ($1=="known-red" && NF!=4)' | wc -l | tr -d ' ')" "0"
check "every known-red check names its issue" \
    "$(grep -E '^known-red\|' "$LIST" | grep -vcE '^known-red\|[^|]+\|vauchi/private#[0-9]+\|')" "0"

echo "run-workspace-ratchets: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
