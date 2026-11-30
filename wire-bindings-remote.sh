#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Revert local UniFFI bindings wiring — restore remote/published dependencies.
#
# Undoes changes made by wire-bindings-local.sh:
#   iOS:     removes workspace, restores Swift bindings from git
#            (Package.swift no longer mutated since 2026-04-26 — env-var
#            VAUCHI_PLATFORM_USE_LOCAL_XCFRAMEWORK alone toggles modes)
#   Android: reverts build.gradle.kts to Maven dependency
#
# Usage: ./scripts/wire-bindings-remote.sh [--ios] [--android]
#        (no args = both platforms)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_ROOT="$(dirname "$SCRIPT_DIR")"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

WIRE_IOS=false
WIRE_ANDROID=false
WIRE_ALL=true

while [[ $# -gt 0 ]]; do
    case $1 in
        --ios) WIRE_IOS=true; WIRE_ALL=false; shift ;;
        --android) WIRE_ANDROID=true; WIRE_ALL=false; shift ;;
        --help|-h)
            echo "Usage: $0 [--ios] [--android]"
            echo ""
            echo "Revert to published (remote) UniFFI bindings."
            exit 0
            ;;
        *) printf '%b\n' "${RED}Unknown option: $1${NC}"; exit 1 ;;
    esac
done

if $WIRE_ALL; then
    WIRE_IOS=true
    WIRE_ANDROID=true
fi

if $WIRE_ANDROID && [[ "${ANDROID_DIR+x}" == x ]]; then
    : "${ANDROID_DIR:?ANDROID_DIR must not be empty}"
    case "$ANDROID_DIR" in
        /*|[A-Za-z]:/*) ;;
        *) ANDROID_DIR="$WORKSPACE_ROOT/$ANDROID_DIR" ;;
    esac
    if [[ ! -e "$ANDROID_DIR/.git" || ! -f "$ANDROID_DIR/app/build.gradle.kts" ]]; then
        printf '%s\n' 'ANDROID_DIR must name an Android checkout with .git and app/build.gradle.kts' >&2
        exit 1
    fi
fi

# ── iOS ──────────────────────────────────────────────────────────────

unwire_ios() {
    local ios_dir="$WORKSPACE_ROOT/ios"
    local spm_dir="$WORKSPACE_ROOT/vauchi-platform-swift"

    printf '%b\n' "${BLUE}=== Restoring iOS remote bindings ===${NC}"

    # 1. Remove the workspace (project builds use .xcodeproj directly)
    if [[ -d "$ios_dir/Vauchi.xcworkspace" ]]; then
        rm -rf "$ios_dir/Vauchi.xcworkspace"
        printf '%b\n' "  ${GREEN}Removed Vauchi.xcworkspace${NC}"
    fi

    # 2. Restore Swift bindings from git (Package.swift is no longer mutated
    #    by wire-bindings-local.sh — env var alone toggles binaryTarget mode).
    if [[ -d "$spm_dir" ]]; then
        cd "$spm_dir" && git checkout -- Sources/VauchiPlatform/vauchi_platform.swift 2>/dev/null || true
        printf '%b\n' "  ${GREEN}Swift bindings restored from git${NC}"
    fi

    printf '%b\n' "${GREEN}iOS restored to remote bindings.${NC}"
    echo ""
    echo "Build with:"
    printf '%b\n' "  ${YELLOW}unset VAUCHI_PLATFORM_USE_LOCAL_XCFRAMEWORK${NC}  # if previously set"
    echo "  xcodebuild -project Vauchi.xcodeproj -scheme Vauchi ..."
}

# ── Android ──────────────────────────────────────────────────────────

unwire_android() {
    local android_dir
    if [[ "${ANDROID_DIR+x}" == x ]]; then
        : "${ANDROID_DIR:?ANDROID_DIR must not be empty}"
        android_dir="$ANDROID_DIR"
    else
        android_dir=$(cd "$WORKSPACE_ROOT" && source "$SCRIPT_DIR/scripts/resolve-repo.sh" && repo_dir android-app)
    fi

    printf '%b\n' "${BLUE}=== Restoring Android remote bindings ===${NC}"

    # Just build normally without -PlocalBindings flag.
    # The conditional in build.gradle.kts handles both modes — no revert needed.
    printf '%b\n' "  ${GREEN}No changes needed — build without -PlocalBindings flag${NC}"
    echo ""
    echo "Build with:"
    echo "  cd \"$android_dir\" && ./gradlew assembleDebug"

    # Optionally clean local jniLibs and kotlin (they're gitignored)
    echo ""
    printf '%b\n' "${YELLOW}Optional: remove local binding artifacts:${NC}"
    echo "  rm -rf \"$android_dir/app/src/main/jniLibs/\""
    echo "  rm -rf \"$android_dir/app/src/main/kotlin/uniffi/\""
}

# ── Main ─────────────────────────────────────────────────────────────

printf '%b\n' "${YELLOW}╔════════════════════════════════════════╗${NC}"
printf '%b\n' "${YELLOW}║   Restore Remote UniFFI Bindings       ║${NC}"
printf '%b\n' "${YELLOW}╚════════════════════════════════════════╝${NC}"
echo ""

if $WIRE_IOS; then unwire_ios; fi
if $WIRE_ANDROID; then unwire_android; fi

echo ""
printf '%b\n' "${GREEN}Done. Projects now use published bindings.${NC}"
