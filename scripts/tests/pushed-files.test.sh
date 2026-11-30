#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# The pre-push hook skips fmt, clippy and tests when a push carries no
# Rust change. It decided that from upstream..HEAD, not from what is
# pushed: a Rust commit already on the upstream, pushed to a new branch
# name, skipped all three (vauchi/private#871, #203). Pin what counts as
# pushed, and the pattern that makes a file a Rust change.

set -uo pipefail

DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PUSHED="$DIR/scripts/pushed-files.sh"
HOOK="$DIR/hooks/pre-push"
ZERO=0000000000000000000000000000000000000000
PASS=0
FAIL=0

check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $1" >&2
        echo "  expected: $3" >&2
        echo "  got:      $2" >&2
    fi
}

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
fixture="$scratch/repo"
git init -q --bare "$scratch/origin.git"
git init -q "$fixture"
git -C "$fixture" config user.name Fixture
git -C "$fixture" config user.email fixture@example.invalid
git -C "$fixture" remote add origin "$scratch/origin.git"
echo base > "$fixture/README.md"
git -C "$fixture" add README.md
git -C "$fixture" commit -qm 'fixture: base'
git -C "$fixture" branch -M main
git -C "$fixture" push -q origin main
git -C "$fixture" switch -qc topic
echo 'fn changed() {}' > "$fixture/lib.rs"
git -C "$fixture" add lib.rs
git -C "$fixture" commit -qm 'fixture: a Rust change'
rust_commit=$(git -C "$fixture" rev-parse HEAD)
git -C "$fixture" push -q -u origin topic
echo notes > "$fixture/NOTES.md"
git -C "$fixture" add NOTES.md
git -C "$fixture" commit -qm 'fixture: docs after the Rust change'
head=$(git -C "$fixture" rev-parse HEAD)

pushed() {
    printf '%s\n' "$1" | (cd "$fixture" && bash "$PUSHED") | LC_ALL=C sort | tr '\n' ' '
}

check "a push to a new branch name carries every commit not on main" \
    "$(pushed "refs/heads/topic $head refs/heads/new-topic $ZERO")" \
    "NOTES.md lib.rs "

check "a push to the branch that has the Rust commit carries only what is new" \
    "$(pushed "refs/heads/topic $head refs/heads/topic $rust_commit")" \
    "NOTES.md "

check "a remote commit this clone does not have falls back to everything not on main" \
    "$(pushed "refs/heads/topic $head refs/heads/topic 1111111111111111111111111111111111111111")" \
    "NOTES.md lib.rs "

check "a deleted ref carries nothing" \
    "$(pushed "(delete) $ZERO refs/heads/topic $rust_commit")" \
    ""

printf '%s\n' "refs/heads/topic 2222222222222222222222222222222222222222 refs/heads/x $ZERO" |
    (cd "$fixture" && bash "$PUSHED") > /dev/null 2>&1
check "a local commit git cannot read is an error, not an empty list" "$?" "2"

RUST_PATTERN=$(sed -n "s/^[[:space:]]*RUST_PATTERN='\(.*\)'$/\1/p" "$HOOK")
is_rust() {
    if [ -n "$RUST_PATTERN" ] && printf '%s\n' "$1" | grep -qE "$RUST_PATTERN"; then
        echo yes
    else
        echo no
    fi
}
check "the hook names its Rust pattern" "$([ -n "$RUST_PATTERN" ] && echo set)" "set"
for path in src/lib.rs Cargo.toml Cargo.lock vauchi-core/Cargo.lock rust-toolchain.toml .cargo/config.toml; do
    check "$path is a Rust change" "$(is_rust "$path")" "yes"
done
for path in README.md docs/Cargo.lock.md ci/build.yml; do
    check "$path is not a Rust change" "$(is_rust "$path")" "no"
done

echo "pushed-files: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
