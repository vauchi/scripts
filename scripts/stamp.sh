#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Shared TDD stamp management for pre-push hooks.
# After `just check` passes, a stamp file is written with the HEAD commit hash.
# Pre-push hooks skip checks when the stamp matches HEAD (checks already ran).
#
# Usage:
#   source scripts/scripts/stamp.sh
#   stamp_file "core"       # → core/target/.checks-passed
#   stamp_write "core"      # writes HEAD hash to stamp file
#   stamp_valid "core"      # returns 0 if stamp matches HEAD

# Workspace root (parent of scripts/)
set -euo pipefail

_STAMP_WS_ROOT="${_STAMP_WS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

# Resolve Android stamps against the same checkout that the checks use.
_stamp_repo_dir() {
    local repo="$1" alternate
    case "$repo" in
        android|android-app)
            if [[ -f "$_STAMP_WS_ROOT/scripts/scripts/resolve-repo.sh" ]]; then
                (cd "$_STAMP_WS_ROOT" && source scripts/scripts/resolve-repo.sh && repo_dir "$repo")
                return $?
            fi
            alternate=android
            [[ "$repo" != android ]] || alternate=android-app
            if [[ ! -e "$_STAMP_WS_ROOT/$repo/.git" && -e "$_STAMP_WS_ROOT/$alternate/.git" ]]; then
                printf '%s\n' "$_STAMP_WS_ROOT/$alternate"
                return 0
            fi
            ;;
    esac
    printf '%s\n' "$_STAMP_WS_ROOT/$repo"
}

# Returns the stamp file path for a repo name.
stamp_file() {
    local repo="${1:?stamp_file requires a repo name}"
    case "$repo" in
        core|cli|tui|cli-display|tui-display|relay|e2e)
            echo "$_STAMP_WS_ROOT/$repo/target/.checks-passed" ;;
        android|android-app)
            local directory
            directory=$(_stamp_repo_dir "$repo") || return 1
            echo "$directory/.gradle/.checks-passed" ;;
        ios)
            echo "$_STAMP_WS_ROOT/ios/.build/.checks-passed" ;;
        linux-gtk|linux-qt|gtk-display|qt-display|macos|windows|windows-app)
            echo "$_STAMP_WS_ROOT/$repo/target/.checks-passed" ;;
        *)
            # Non-checkable repos (docs, locales, etc.) — no stamp
            echo ""
            return 1 ;;
    esac
}

# Writes the current HEAD hash to the stamp file for a repo.
stamp_write() {
    local repo="${1:?stamp_write requires a repo name}"
    local dir
    dir=$(_stamp_repo_dir "$repo") || return 1

    local sf
    sf=$(stamp_file "$repo") || return 0
    [[ -z "$sf" ]] && return 0

    local head
    head=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || return 1

    mkdir -p "$(dirname "$sf")"
    echo "$head" > "$sf"
}

# Returns 0 if the stamp matches the current HEAD (checks already passed).
stamp_valid() {
    local repo="${1:?stamp_valid requires a repo name}"
    local dir
    dir=$(_stamp_repo_dir "$repo") || return 1

    local sf
    sf=$(stamp_file "$repo") || return 1
    [[ -z "$sf" ]] && return 1
    [[ -f "$sf" ]] || return 1

    local stamped head
    stamped=$(<"$sf")
    head=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || return 1

    [[ "$stamped" == "$head" ]]
}

# Maps a directory basename (from git hooks) to a stamp repo name.
stamp_repo_from_dir() {
    local dir_name="${1:?stamp_repo_from_dir requires a directory name}"
    case "$dir_name" in
        core|cli|tui|cli-display|tui-display|relay|e2e|android|android-app|ios|linux-gtk|linux-qt|gtk-display|qt-display|macos|windows|windows-app)
            echo "$dir_name" ;;
        *)
            echo ""
            return 1 ;;
    esac
}
