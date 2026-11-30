#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# pushed-files.sh — the files a push carries, one per line.
#
# Reads git's pre-push lines on stdin:
#   <local ref> <local sha> <remote ref> <remote sha>
# For each ref being pushed it lists what differs between the commit the
# remote ref holds and the commit being pushed. A ref the remote does not
# have yet, or holds at a commit this clone cannot read, carries every
# commit not on origin/main. Deleted refs carry nothing. With no input (the
# hook run by hand) it lists everything on HEAD that is not on origin/main.
#
# Why: the hook used upstream..HEAD, which says nothing about the push. A
# Rust commit already on the upstream, pushed to a new branch name, took
# the "no Rust changes" path and skipped fmt, clippy and tests
# (vauchi/private#871, #203).
#
# Exit 2 when a diff cannot be made: the caller must run its checks, not
# read an empty list as "nothing changed".

set -uo pipefail

ZERO='^0+$'

readable() {
    git rev-parse --verify --quiet "${1}^{commit}" >/dev/null
}

not_on_main() {
    git diff --name-only "origin/main...$1"
}

specs=$(cat)
if [ -z "$specs" ]; then
    not_on_main HEAD || exit 2
    exit 0
fi

listed=""
while read -r _local_ref local_sha _remote_ref remote_sha; do
    [ -z "${local_sha:-}" ] && continue
    if [[ "$local_sha" =~ $ZERO ]]; then
        continue
    fi
    if ! readable "$local_sha"; then
        echo "pushed-files: cannot read $local_sha" >&2
        exit 2
    fi
    if [[ "${remote_sha:-0}" =~ $ZERO ]] || ! readable "$remote_sha"; then
        files=$(not_on_main "$local_sha") || exit 2
    else
        files=$(git diff --name-only "$remote_sha" "$local_sha") || exit 2
    fi
    listed="${listed}${files}"$'\n'
done <<<"$specs"

printf '%s' "$listed" | sed '/^$/d' | LC_ALL=C sort -u
