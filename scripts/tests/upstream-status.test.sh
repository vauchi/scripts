#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# upstream-status.sh tells a branch GitLab rebased on the server (every
# upstream commit already here) from a real divergence, and --replay
# moves only the local-only commits onto the rewritten upstream
# (private#1454).
set -euo pipefail
script_dir=$(cd "$(dirname "$0")" && pwd)
status_script=${1:-$script_dir/../upstream-status.sh}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_NOSYSTEM=1 HOME="$work/home"
mkdir -p "$HOME"
git config --global init.defaultBranch main
git config --global advice.skippedCherryPicks false

commit() { # repo file text
    printf '%s\n' "$3" >> "$1/$2"
    git -C "$1" add "$2"
    git -C "$1" commit -q -m "$3"
}

# A remote with main and a feature branch, cloned as `local`; `server`
# plays GitLab, rebasing the branch onto a newer main.
setup() {
    rm -rf "$work/remote.git" "$work/local" "$work/server"
    git init -q --bare "$work/remote.git"
    git clone -q "$work/remote.git" "$work/local" 2>/dev/null
    commit "$work/local" base.txt base
    git -C "$work/local" push -q origin main
    git -C "$work/local" switch -q -c feature
    commit "$work/local" feature.txt one
    commit "$work/local" feature.txt two
    git -C "$work/local" push -q -u origin feature
    git clone -q "$work/remote.git" "$work/server" 2>/dev/null
}

server_rebases_onto_new_main() {
    commit "$work/server" main.txt newer-main
    git -C "$work/server" push -q origin main
    git -C "$work/server" switch -q feature
    git -C "$work/server" rebase -q main
    git -C "$work/server" push -q --force origin feature
}

run() { bash "$status_script" "$@"; }

# 1. Server-side rebase plus a local-only commit: reported as rewritten.
setup
server_rebases_onto_new_main
commit "$work/local" feature.txt three-local
git -C "$work/local" fetch -q
out=$(run "$work/local")
case "$out" in
    *"rewritten on the server"*"1 local-only"*) ;;
    *) fail "a server-side rebase must read as rewritten with 1 local-only commit, got: $out" ;;
esac

# 2. --replay leaves upstream's commits and the one local commit, nothing lost.
out=$(run "$work/local" --replay)
case "$out" in *"replayed"*) ;; *) fail "--replay must report the replay, got: $out" ;; esac
[[ "$(git -C "$work/local" rev-list --count origin/feature..feature)" == 1 ]] \
    || fail 'after --replay exactly the local-only commit is ahead of upstream'
[[ "$(git -C "$work/local" rev-list --count feature..origin/feature)" == 0 ]] \
    || fail 'after --replay nothing of upstream is missing'
grep -q three-local "$work/local/feature.txt" || fail 'the local-only commit survived the replay'

# 3. A real divergence is reported and never replayed.
setup
commit "$work/server" other.txt someone-else
git -C "$work/server" switch -q feature 2>/dev/null || true
commit "$work/server" feature.txt server-only
git -C "$work/server" push -q origin feature
commit "$work/local" feature.txt local-only
git -C "$work/local" fetch -q
before=$(git -C "$work/local" rev-parse HEAD)
out=$(run "$work/local" --replay)
case "$out" in
    *"diverged"*) ;;
    *) fail "a real divergence must read as diverged, got: $out" ;;
esac
[[ "$(git -C "$work/local" rev-parse HEAD)" == "$before" ]] || fail '--replay must not touch a real divergence'

# 4. A dirty tree is never replayed, even when the replay would be safe.
setup
server_rebases_onto_new_main
git -C "$work/local" fetch -q
printf 'dirty\n' >> "$work/local/feature.txt"
before=$(git -C "$work/local" rev-parse HEAD)
out=$(run "$work/local" --replay)
case "$out" in *"not replayed"*) ;; *) fail "a dirty tree must not be replayed, got: $out" ;; esac
[[ "$(git -C "$work/local" rev-parse HEAD)" == "$before" ]] || fail 'a dirty tree must keep its HEAD'

# 5. Plain states.
setup
out=$(run "$work/local")
case "$out" in *"up to date"*) ;; *) fail "an unchanged branch must read as up to date, got: $out" ;; esac
commit "$work/local" feature.txt unpushed
out=$(run "$work/local")
case "$out" in *"1 unpushed"*) ;; *) fail "one new commit must read as 1 unpushed, got: $out" ;; esac

echo 'PASS: upstream-status tells a server-side rebase from a divergence and replays safely'
