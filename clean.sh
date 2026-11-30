#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${ANDROID_DIR+x}" == x ]]; then
    : "${ANDROID_DIR:?ANDROID_DIR must not be empty}"
    case "$ANDROID_DIR" in
        /*|[A-Za-z]:/*) ANDROID_CHECKOUT="$ANDROID_DIR" ;;
        *) ANDROID_CHECKOUT="$WORKSPACE_ROOT/$ANDROID_DIR" ;;
    esac
    if [[ ! -e "$ANDROID_CHECKOUT/.git" || ! -f "$ANDROID_CHECKOUT/app/build.gradle.kts" ]]; then
        printf '%s\n' 'ANDROID_DIR must name an Android checkout with .git and app/build.gradle.kts' >&2
        exit 1
    fi
else
    ANDROID_CHECKOUT=$(cd "$WORKSPACE_ROOT" && source scripts/scripts/resolve-repo.sh && repo_dir android-app)
fi


# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() { printf '%b\n' "${GREEN}[clean]${NC} $1"; }
log_warn() { printf '%b\n' "${YELLOW}[clean]${NC} $1"; }

remove_if_exists() {
    local path="$1"
    if [[ -e "$path" ]]; then
        log_info "Removing $path"
        rm -rf "$path"
    fi
}

# Rust artifacts (code/)
log_info "Cleaning Rust artifacts..."
remove_if_exists "$WORKSPACE_ROOT/code/target"

# Android artifacts
log_info "Cleaning Android artifacts..."
remove_if_exists "$ANDROID_CHECKOUT/.gradle"
remove_if_exists "$ANDROID_CHECKOUT/build"
remove_if_exists "$ANDROID_CHECKOUT/app/build"
remove_if_exists "$ANDROID_CHECKOUT/.idea"
remove_if_exists "$ANDROID_CHECKOUT/local.properties"

# iOS artifacts
log_info "Cleaning iOS artifacts..."
remove_if_exists "$WORKSPACE_ROOT/ios/.build"
remove_if_exists "$WORKSPACE_ROOT/ios/DerivedData"
remove_if_exists "$WORKSPACE_ROOT/ios/Frameworks"
remove_if_exists "$WORKSPACE_ROOT/ios/Vauchi.xcodeproj/xcuserdata"
remove_if_exists "$WORKSPACE_ROOT/ios/Vauchi.xcodeproj/project.xcworkspace/xcuserdata"
find "$WORKSPACE_ROOT/ios" -name "*.xcuserstate" -delete 2>/dev/null || true
find "$WORKSPACE_ROOT/ios" -name ".DS_Store" -delete 2>/dev/null || true

# Website artifacts
log_info "Cleaning website artifacts..."
remove_if_exists "$WORKSPACE_ROOT/website/node_modules"
remove_if_exists "$WORKSPACE_ROOT/website/dist"
remove_if_exists "$WORKSPACE_ROOT/website/.cache"

# General cleanup
log_info "Cleaning general artifacts..."
find "$WORKSPACE_ROOT" -name ".DS_Store" -delete 2>/dev/null || true
find "$WORKSPACE_ROOT" -name "*.pyc" -delete 2>/dev/null || true
find "$WORKSPACE_ROOT" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true

log_info "Done!"
