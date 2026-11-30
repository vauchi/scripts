#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# run-workspace-ratchets.sh — run every cross-repository ratchet and say
# which ones failed.
#
# Usage: run-workspace-ratchets.sh [<list file>]
#   Run from the workspace root. The list (default: workspace-ratchets.txt
#   beside this script) has one check per line:
#
#     blocking|<name>|<command>
#     known-red|<name>|<issue>|<command>
#
# Why: the CI job ran the checks as separate script lines, so the first
# red one ended it and the checks after it never ran. Advisory and red
# every night, it hid three regressions behind one (vauchi/private#203).
# Every check now runs. A failing `blocking` check fails the run. A
# `known-red` check is over its baseline on main today and is tracked by
# its issue: failing, it is reported and does not fail the run; passing,
# it is reported as ready to become blocking.
#
# Exit 0: every blocking check passed.
# Exit 1: at least one blocking check failed.
# Exit 2: the list could not be read or holds a line this script cannot run.

set -uo pipefail

LIST="${1:-$(cd "$(dirname "$0")" && pwd)/workspace-ratchets.txt}"

if [ ! -r "$LIST" ]; then
    echo "run-workspace-ratchets: cannot read $LIST" >&2
    exit 2
fi

failed=""
still_red=""
recovered=""
ran=0

while IFS= read -r line; do
    case "$line" in
    '' | '#'*) continue ;;
    esac
    kind=${line%%|*}
    rest=${line#*|}
    name=${rest%%|*}
    rest=${rest#*|}
    case "$kind" in
    blocking)
        issue=""
        command=$rest
        ;;
    known-red)
        issue=${rest%%|*}
        command=${rest#*|}
        ;;
    *)
        echo "run-workspace-ratchets: unknown kind '$kind' in $LIST" >&2
        exit 2
        ;;
    esac
    malformed=0
    if [ -z "$name" ] || [ -z "$command" ]; then
        malformed=1
    fi
    # A known-red line without its issue field leaves the command equal to
    # what followed the name.
    if [ "$kind" = "known-red" ] && [ "$command" = "$rest" ]; then
        malformed=1
    fi
    if [ "$malformed" -eq 1 ]; then
        echo "run-workspace-ratchets: malformed line in $LIST: $line" >&2
        exit 2
    fi
    ran=$((ran + 1))
    echo "=== $name ($kind) ==="
    if bash -c "$command"; then
        if [ "$kind" = "known-red" ]; then
            recovered="$recovered $name($issue)"
        fi
    elif [ "$kind" = "known-red" ]; then
        still_red="$still_red $name($issue)"
    else
        failed="$failed $name"
    fi
done <"$LIST"

if [ "$ran" -eq 0 ]; then
    echo "run-workspace-ratchets: $LIST names no check; nothing ran" >&2
    exit 2
fi

echo ""
echo "=== Workspace ratchets: $ran run ==="
[ -n "$still_red" ] && echo "known red, tracked, not failing this run:$still_red"
[ -n "$recovered" ] && echo "known red but passing now, make them blocking:$recovered"
if [ -n "$failed" ]; then
    echo "FAILED:$failed"
    exit 1
fi
echo "every blocking ratchet passed"
