#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Check staged blobs (Added/Copied/Modified) for unresolved merge conflict
# markers. Reads staged blobs rather than working-tree files. A lone
# `=======` is a Markdown setext heading underline, so only `<<<<<<<` and
# `>>>>>>>` lines count (vauchi/private#449).
#
# Shared between pre-commit, prepare-commit-msg, and commit-msg so normal
# commits, Merge/fixup commits, and `git rebase --continue` (which skips
# pre-commit and commit-msg, firing prepare-commit-msg) cannot commit conflict
# markers (2026-12-03-rebase-loop-committed-conflict-markers).
check_staged_conflict_markers() {
    local marker_hits="" staged_path hits
    while IFS= read -r -d '' staged_path; do
        hits=$(git show ":$staged_path" 2>/dev/null | grep -I -n -E '^(<{7,}|>{7,})( |$)' || true)
        if [[ -n "$hits" ]]; then
            marker_hits+="$(printf '%s\n' "$hits" | sed "s|^|  $staged_path:|")"$'\n'
        fi
    done < <(git diff --cached --name-only --diff-filter=ACMR -z)
    if [[ -n "$marker_hits" ]]; then
        echo "ERROR: conflict markers in staged files — resolve the merge before committing:" >&2
        printf '%s' "$marker_hits" >&2
        return 1
    fi
    return 0
}
