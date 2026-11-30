#!/bin/bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail

# Git for Windows copies on `ln -s` unless told to make a real symlink;
# a copy is not what this suite asserts on (vauchi/private#1337).
export MSYS="${MSYS:-winsymlinks:nativestrict}"

test_root="$(mktemp -d)"
test_root="$(cd "$test_root" && pwd -P)"
trap 'rm -rf "$test_root"' EXIT

workspace="$test_root/workspace"
target="$test_root/target"
mkdir -p "$workspace" "$target/scripts"
touch "$workspace/CLAUDE.md"
cp scripts/resolve-repo.sh "$target/scripts/resolve-repo.sh"
ln -s "$target" "$workspace/scripts"

for shell in bash zsh; do
    if ! command -v "$shell" >/dev/null 2>&1; then
        echo "SKIP ($shell): not installed"
        continue
    fi

    resolved="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            gitlab_repo_dir scripts
        ' _ "$workspace"
    )"

    if [[ "$resolved" != "$target" ]]; then
        echo "FAIL ($shell): expected canonical repo path '$target', got '$resolved'"
        exit 1
    fi

    echo "PASS ($shell): gitlab_repo_dir canonicalizes symlinked worktree paths"
done

# Repos under utils/ (vauchi/utils, private#1034) resolve through the
# registry's directory column: the GitLab project is vauchi/utils/<name>
# and the working directory is utils/<name>, for every registered fork,
# not only the names a case statement once listed.
mkdir -p "$workspace/utils/somefork/.git" "$workspace/core/.git"
for shell in bash zsh; do
    command -v "$shell" >/dev/null 2>&1 || continue
    out="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            REPO_REGISTRY=("somefork:utils/somefork:none" "core:core:rust")
            resolve_gitlab_project somefork
            resolve_gitlab_project core
            gitlab_repo_dir somefork
        ' _ "$workspace"
    )"
    expected="vauchi/utils/somefork
vauchi/core
$workspace/utils/somefork"
    if [[ "$out" != "$expected" ]]; then
        echo "FAIL ($shell): utils/ repos resolve through the registry; got:"
        printf '%s\n' "$out"
        exit 1
    fi
    echo "PASS ($shell): utils/ repos resolve to vauchi/utils/<name> and utils/<name>"
done

# At the workspace root with no repo argument, the GitLab directory is the
# root checkout itself. Detection names it "root", which the registry does
# not list, so `just gitlab mr-create` failed with "cd: null directory".
mkdir -p "$workspace/.git"
for shell in bash zsh; do
    command -v "$shell" >/dev/null 2>&1 || continue
    out="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            REPO_REGISTRY=("core:core:rust")
            gitlab_repo_dir
        ' _ "$workspace" 2>&1
    )" || true
    if [[ "$out" != "$workspace" ]]; then
        echo "FAIL ($shell): gitlab_repo_dir at the root must name the root; got: $out"
        exit 1
    fi
    echo "PASS ($shell): gitlab_repo_dir with no argument at the root names the root checkout"
done

# The ADR-078 rename (private#1029): the checkouts keep the directories
# linux-gtk and linux-qt until the registry moves, while the projects are
# vauchi/gtk-display and vauchi/qt-display. GitLab follows the old path
# for reads only ("Non GET methods are not allowed for moved projects").
for shell in bash zsh; do
    command -v "$shell" >/dev/null 2>&1 || continue
    out="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            REPO_REGISTRY=("linux-gtk:linux-gtk:rust" "linux-qt:linux-qt:cmake")
            resolve_gitlab_project linux-gtk
            resolve_gitlab_project linux-qt
            resolve_gitlab_project gtk-display
            gitlab_repo_dir linux-qt
        ' _ "$workspace"
    )"
    expected="vauchi/gtk-display
vauchi/qt-display
vauchi/gtk-display
$workspace/linux-qt"
    if [[ "$out" != "$expected" ]]; then
        echo "FAIL ($shell): the display shells resolve to their renamed projects; got:"
        printf '%s\n' "$out"
        exit 1
    fi
    echo "PASS ($shell): linux-gtk and linux-qt resolve to vauchi/gtk-display and vauchi/qt-display"
done

# windows was renamed to windows-app on 2026-11-22 (private#1234): a slot
# whose checkout is still windows must reach the new project, or a write
# such as marking an MR ready is refused with 405.
for shell in bash zsh; do
    command -v "$shell" >/dev/null 2>&1 || continue
    out="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            REPO_REGISTRY=("windows:windows:dotnet")
            resolve_gitlab_project windows
            resolve_gitlab_project windows-app
        ' _ "$workspace"
    )"
    expected="vauchi/windows-app
vauchi/windows-app"
    if [[ "$out" != "$expected" ]]; then
        echo "FAIL ($shell): windows resolves to its renamed project; got:"
        printf '%s\n' "$out"
        exit 1
    fi
    echo "PASS ($shell): windows resolves to vauchi/windows-app"
done
# cli and tui become cli-display and tui-display (private#1233); a slot
# whose checkout keeps the old directory must reach the renamed project,
# since GitLab answers the old path for GET only.
for shell in bash zsh; do
    command -v "$shell" >/dev/null 2>&1 || continue
    out="$(
        "$shell" -c '
            cd "$1"
            source "$1/scripts/scripts/resolve-repo.sh"
            REPO_REGISTRY=("cli:cli:rust" "tui:tui:rust")
            resolve_gitlab_project cli
            resolve_gitlab_project cli-display
            resolve_gitlab_project tui
            resolve_gitlab_project tui-display
        ' _ "$workspace"
    )"
    expected="vauchi/cli-display
vauchi/cli-display
vauchi/tui-display
vauchi/tui-display"
    if [[ "$out" != "$expected" ]]; then
        echo "FAIL ($shell): cli and tui resolve to their renamed projects; got:"
        printf '%s\n' "$out"
        exit 1
    fi
    echo "PASS ($shell): cli and tui resolve to vauchi/cli-display and vauchi/tui-display"
done


# Android renamed project compatibility (private#1234).
for registry_name in android android-app; do
    for checkout_name in android android-app; do
        rm -rf "$workspace/android" "$workspace/android-app"
        mkdir -p "$workspace/$checkout_name/.git" "$workspace/$checkout_name/app"
        for shell in bash zsh; do
            command -v "$shell" >/dev/null 2>&1 || continue
            out="$("$shell" -c '
                cd "$1"
                source "$1/scripts/scripts/resolve-repo.sh"
                REPO_REGISTRY=("${2}:${2}:gradle")
                REPOS_BUILD="$2"
                REPOS_TEST="$2"
                resolve_gitlab_project android
                resolve_gitlab_project android-app
                gitlab_repo_dir android
                gitlab_repo_dir android-app
                repo_dir android
                repo_dir android-app
                repo_toolchain android
                resolve_repo android build
                resolve_repo android-app test
                cd "$1/$3/app"
                resolve_repo "" build
            ' _ "$workspace" "$registry_name" "$checkout_name")"
            expected="vauchi/android-app
vauchi/android-app
$workspace/$checkout_name
$workspace/$checkout_name
$workspace/$checkout_name
$workspace/$checkout_name
gradle
$registry_name
$registry_name
$registry_name"
            if [[ "$out" != "$expected" ]]; then
                printf 'FAIL (%s): Android registry=%s checkout=%s\n%s\n' \
                    "$shell" "$registry_name" "$checkout_name" "$out"
                exit 1
            fi
            printf 'PASS (%s): Android registry=%s checkout=%s\n' \
                "$shell" "$registry_name" "$checkout_name"
        done
    done
done
