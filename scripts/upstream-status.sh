#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# Where a branch stands against its upstream, in one line.
#
#   upstream-status.sh REPO [--replay]
#
# GitLab rebases MR branches on the server (merge trains, mr-rebase), which
# leaves the local branch both ahead and behind like a real divergence.
# `git cherry` tells them apart: when every upstream commit is already here
# by patch, the upstream was rewritten and nothing of it is lost locally
# (private#1454). With --replay, such a branch, or one only behind, is
# rebased onto its upstream; git skips the commits already applied, so only
# the local-only ones move. A dirty tree, a git operation in progress or a
# real divergence is never touched.
set -euo pipefail
repo=${1:?usage: upstream-status.sh REPO [--replay]}
replay=0
[[ "${2:-}" == --replay ]] && replay=1

git_dir=$(git -C "$repo" rev-parse --absolute-git-dir)
if ! upstream=$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
    echo 'no upstream'
    exit 0
fi
ahead=$(git -C "$repo" rev-list --count '@{u}..HEAD')
behind=$(git -C "$repo" rev-list --count 'HEAD..@{u}')
local_only=$(git -C "$repo" cherry '@{u}' HEAD | grep -c '^+' || true)
# A rebase onto a newer main brings main's own commits into the upstream;
# those are not divergence, so only commits beyond origin/main count.
main_limit=()
if git -C "$repo" rev-parse --verify --quiet origin/main >/dev/null; then
    main_limit=(origin/main)
fi
upstream_only=$(git -C "$repo" cherry HEAD '@{u}' ${main_limit[@]+"${main_limit[@]}"} | grep -c '^+' || true)

replay_blocker() {
    local operation
    for operation in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        if [[ -e "$git_dir/$operation" ]]; then
            echo "a git operation is in progress ($operation)"
            return
        fi
    done
    if [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no)" ]]; then
        echo 'the working tree has changes'
    fi
}

try_replay() { # what the branch is, for the report
    local blocker
    blocker=$(replay_blocker)
    if [[ -n "$blocker" ]]; then
        echo "$1; not replayed: $blocker"
        return
    fi
    if git -C "$repo" rebase --quiet '@{u}' >/dev/null 2>&1; then
        echo "$1; replayed onto $upstream, $(git -C "$repo" rev-list --count '@{u}..HEAD') local commit(s) ahead"
    else
        git -C "$repo" rebase --abort >/dev/null 2>&1 || true
        echo "$1; replay onto $upstream conflicted and was aborted"
    fi
}

if [[ "$ahead" == 0 && "$behind" == 0 ]]; then
    echo "up to date with $upstream"
elif [[ "$behind" == 0 ]]; then
    echo "$ahead unpushed commit(s) on $upstream"
elif [[ "$upstream_only" != 0 ]]; then
    echo "diverged from $upstream: $upstream_only upstream commit(s) not here, $local_only local-only"
elif [[ "$ahead" == 0 ]]; then
    state="behind $upstream by $behind"
    if [[ "$replay" == 1 ]]; then try_replay "$state"; else echo "$state"; fi
else
    state="$upstream rewritten on the server, nothing lost; $local_only local-only commit(s)"
    if [[ "$replay" == 1 ]]; then try_replay "$state"; else echo "$state"; fi
fi
