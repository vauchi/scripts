#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# A rebase on 2026-09-30 committed _private/docs/problems/.wip-baseline with
# both conflict sides and the markers in it; every pre-commit stage passed,
# because none looked for them and markdownlint only reads .md files
# (vauchi/private#449). The hook must block staged conflict markers in any
# file, read from the STAGED blob, and must not block a lone `=======`
# line, which is a Markdown setext heading underline.
#
# Runs the real hook against a throwaway repo, per CC-27 in both directions.

set -uo pipefail

DIR="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$DIR/hooks/pre-commit"

[ -f "$HOOK" ] || { echo "FAIL: hook not found at $HOOK" >&2; exit 1; }

pass=0
fail=0
# Assembled at runtime so this file does not carry the markers it tests.
OURS="<<<<<<""< HEAD"
MID="======""="
THEIRS=">>>>>>""> ae428c1f (a commit)"

# run_case <label> <path> <content> <want: block|allow> [scrub]
run_case() {
    label=$1; path=$2; content=$3; want=$4; mutation=${5:-keep}

    repo=$(mktemp -d)
    git -C "$repo" init --quiet
    git -C "$repo" config user.email t@example.com
    git -C "$repo" config user.name Test
    mkdir -p "$repo/$(dirname "$path")"
    printf '%s\n' "$content" > "$repo/$path"
    git -C "$repo" add "$path"
    [ "$mutation" = scrub ] && printf 'resolved\n' > "$repo/$path"

    out=$( (cd "$repo" && bash "$HOOK") 2>&1 )
    code=$?
    blocked=no
    [ "$code" -ne 0 ] && printf '%s' "$out" | grep -q 'conflict marker' && blocked=yes

    if { [ "$want" = block ] && [ "$blocked" = yes ]; } || { [ "$want" = allow ] && [ "$code" -eq 0 ]; }; then
        pass=$((pass + 1)); echo "  PASS  $label"
    else
        fail=$((fail + 1)); echo "  FAIL  $label (exit $code)"; printf '%s\n' "$out" | tail -5
    fi
    rm -rf "$repo"
}

conflict=$(printf '%s\n%s\n%s\n%s\n%s\n' "$OURS" "15" "$MID" "12" "$THEIRS")
run_case "markers in a plain file are blocked" "docs/problems/.wip-baseline" "$conflict" block
run_case "markers in a python file are blocked" "scripts/x.py" "$conflict" block
run_case "the staged blob is read, not the resolved working copy" "notes.txt" "$conflict" block scrub
run_case "a setext heading underline alone is allowed" "doc.md" "$(printf 'Title\n%s\n\nBody.\n' "$MID")" allow
run_case "a file without markers is allowed" "plain.txt" "nothing here" allow

# commit-msg also enforces the staged conflict-marker check, including on
# Merge / fixup! commits and during `git rebase --continue` (which skips
# pre-commit; 2026-12-03-rebase-loop-committed-conflict-markers).
COMMIT_MSG_HOOK="$DIR/hooks/commit-msg"

run_commit_msg_case() {
    label=$1; path=$2; content=$3; msg=$4; want=$5

    repo=$(mktemp -d)
    git -C "$repo" init --quiet
    git -C "$repo" config user.email t@example.com
    git -C "$repo" config user.name Test
    mkdir -p "$repo/$(dirname "$path")"
    printf '%s\n' "$content" > "$repo/$path"
    git -C "$repo" add "$path"
    msg_file="$repo/.git/COMMIT_EDITMSG"
    printf '%s\n' "$msg" > "$msg_file"

    out=$( (cd "$repo" && bash "$COMMIT_MSG_HOOK" "$msg_file") 2>&1 )
    code=$?
    blocked=no
    [ "$code" -ne 0 ] && printf '%s' "$out" | grep -q 'conflict marker' && blocked=yes

    if { [ "$want" = block ] && [ "$blocked" = yes ]; } || { [ "$want" = allow ] && [ "$code" -eq 0 ]; }; then
        pass=$((pass + 1)); echo "  PASS  $label"
    else
        fail=$((fail + 1)); echo "  FAIL  $label (exit $code)"; printf '%s\n' "$out" | tail -5
    fi
    rm -rf "$repo"
}

run_commit_msg_case "commit-msg blocks conflict markers on normal commit" "notes.txt" "$conflict" "chore: resolve" block
run_commit_msg_case "commit-msg blocks conflict markers on merge commit" "notes.txt" "$conflict" "Merge branch 'x'" block
run_commit_msg_case "commit-msg blocks conflict markers on fixup commit" "notes.txt" "$conflict" "fixup! chore: prev" block
run_commit_msg_case "commit-msg allows clean staged file" "notes.txt" "resolved" "chore: resolve" allow

# Non-default conflict-marker-size (e.g. 12 characters; review F8).
OURS12="<<<<<<""<<<<<< HEAD"
THEIRS12=">>>>>>"">>>>>> ae428c1f"
conflict12=$(printf '%s\n%s\n%s\n%s\n%s\n' "$OURS12" "15" "$MID" "12" "$THEIRS12")
run_commit_msg_case "commit-msg blocks 12-char conflict markers" "notes.txt" "$conflict12" "chore: resolve" block

# Renamed file containing conflict markers (status R; review F6).
rename_repo=$(mktemp -d)
git -C "$rename_repo" init --quiet -b main
git -C "$rename_repo" config user.email t@example.com
git -C "$rename_repo" config user.name Test
git -C "$rename_repo" config commit.gpgsign false
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'stable line %s\n' "$i"; done > "$rename_repo/old.txt"
git -C "$rename_repo" add old.txt
git -C "$rename_repo" commit --quiet --no-verify -m "chore: base"
git -C "$rename_repo" mv old.txt new.txt
printf '%s\n' "$conflict" >> "$rename_repo/new.txt"
git -C "$rename_repo" add new.txt
printf 'chore: rename\n' > "$rename_repo/.git/COMMIT_EDITMSG"
rename_out=$( (cd "$rename_repo" && bash "$DIR/hooks/prepare-commit-msg" "$rename_repo/.git/COMMIT_EDITMSG") 2>&1 )
rename_rc=$?
if [ "$rename_rc" -ne 0 ] && printf '%s' "$rename_out" | grep -q 'conflict marker'; then
    pass=$((pass + 1)); echo "  PASS  prepare-commit-msg blocks conflict markers in renamed file"
else
    fail=$((fail + 1)); echo "  FAIL  prepare-commit-msg blocks conflict markers in renamed file (exit $rename_rc)"
    printf '%s\n' "$rename_out" | tail -5
fi
rm -rf "$rename_repo"

# End-to-end: `git rebase --continue` skips pre-commit, so commit-msg must
# reject a staged file that still contains conflict markers.
rebase_repo=$(mktemp -d)
git -C "$rebase_repo" init --quiet -b main
git -C "$rebase_repo" config user.email t@example.com
git -C "$rebase_repo" config user.name Test
git -C "$rebase_repo" config commit.gpgsign false
git -C "$rebase_repo" config core.hooksPath "$DIR/hooks"
printf 'base\n' > "$rebase_repo/file.txt"
git -C "$rebase_repo" add file.txt
git -C "$rebase_repo" commit --quiet --no-verify -m "chore: base"
git -C "$rebase_repo" checkout --quiet -b feat
printf 'feat-side\n' > "$rebase_repo/file.txt"
git -C "$rebase_repo" add file.txt
git -C "$rebase_repo" commit --quiet --no-verify -m "chore: feat change"
git -C "$rebase_repo" checkout --quiet main
printf 'main-side\n' > "$rebase_repo/file.txt"
git -C "$rebase_repo" add file.txt
git -C "$rebase_repo" commit --quiet --no-verify -m "chore: main change"
git -C "$rebase_repo" checkout --quiet feat
git -C "$rebase_repo" rebase main >/dev/null 2>&1 || true
git -C "$rebase_repo" add file.txt
rebase_out=$(GIT_EDITOR=true git -C "$rebase_repo" rebase --continue 2>&1)
rebase_rc=$?
if [ "$rebase_rc" -ne 0 ] && printf '%s' "$rebase_out" | grep -q 'conflict marker'; then
    pass=$((pass + 1)); echo "  PASS  git rebase --continue blocks staged conflict markers"
else
    fail=$((fail + 1)); echo "  FAIL  git rebase --continue blocks staged conflict markers (exit $rebase_rc)"
    printf '%s\n' "$rebase_out" | tail -5
fi
rm -rf "$rebase_repo"

echo "pre-commit-conflict-markers.test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
