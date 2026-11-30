#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
DIR="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$DIR/hooks/pre-push"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0
check() {
    if [[ "$2" == "$3" ]]; then passed=$((passed + 1)); else
        printf 'FAIL %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
        failed=$((failed + 1))
    fi
}
mkdir -p "$work/bin"
printf '#!/bin/sh\necho '\''openjdk version "17"'\''\n' > "$work/bin/java"
chmod +x "$work/bin/java"
export PATH="$work/bin:$PATH" VAUCHI_ANDROID_JAVA_HOME=''
export APP_GRADLE_LOG="$work/gradle-calls" GUARD_LOG="$work/guard"
{
    printf 'set -euo pipefail\nREPO_ROOT=$1\nREPO_DIR=$(basename "$1")\n'
    printf 'time_step() { shift; "$@"; }\nif false; then :\n'
    awk '/# ─── Android\/Kotlin repo/{copy=1;next} /# ─── Docs\/markdown repos/{exit} copy{print}' "$HOOK"
    printf 'else exit 9\nfi\n'
} > "$work/dispatch"
{
    printf 'REPO_ROOT=$1\nREPO_DIR=$(basename "$1")\n'
    printf 'git() { printf "%%s\\n" "+// FLAG_SECURE"; }\n'
    sed -n '/^_security_scan() {/,/^}/p' "$HOOK"
    printf '_security_scan\n'
} > "$work/security"
{
    printf 'REPO_ROOT=$1\nREPO_DIR=$(basename "$1")\nHOOK_DIR=/fixture\n'
    printf 'time_step() { printf "%%s\\n" "$*" > "$GUARD_LOG"; }\n'
    sed -n '/^    case "$REPO_DIR" in$/,/^    esac$/p' "$HOOK"
} > "$work/guard-dispatch"
for name in android android-app; do
    repo="$work/$name"
    mkdir -p "$repo"
    cat > "$repo/gradlew" <<'GRADLE'
#!/bin/sh
printf '%s\n' "$*" >> "$APP_GRADLE_LOG"
exit "${APP_GRADLE_EXIT:-0}"
GRADLE
    chmod +x "$repo/gradlew"
    : > "$APP_GRADLE_LOG"
    result=0
    bash "$work/dispatch" "$repo" > "$work/out" 2>&1 || result=$?
    check "$name dispatch" 0 "$result"
    expected=$(printf '%s\n' 'compileDebugKotlin --quiet' 'lint --quiet')
    check "$name executes both actual check commands" "$expected" "$(cat "$APP_GRADLE_LOG")"
    : > "$APP_GRADLE_LOG"
    result=0
    APP_GRADLE_EXIT=23 bash "$work/dispatch" "$repo" > "$work/out" 2>&1 || result=$?
    check "$name compile failure blocks push" 1 "$result"
    check "$name stops before lint after failure" 'compileDebugKotlin --quiet' "$(cat "$APP_GRADLE_LOG")"
    result=0
    bash "$work/security" "$repo" > "$work/out" 2>&1 || result=$?
    check "$name rejects commented security protection" 1 "$result"
    : > "$GUARD_LOG"
    bash "$work/guard-dispatch" "$repo"
    if grep -q 'Guard selftests' "$GUARD_LOG"; then selected=yes; else selected=no; fi
    check "$name selects guard selftests" yes "$selected"
done
printf '%s passed, %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
