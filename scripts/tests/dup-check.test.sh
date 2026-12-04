#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Sentinel suite for dup-check.sh, the local run of CI's quality:jscpd
# ratchet (vauchi/private#1506). Throwaway repositories show it FAIL on a
# duplicate a commit adds, PASS on one the base already had, judge a branch
# behind its base by its merge with the base's tip, and refuse to run
# without node, without its settings from the CI template, or without a
# merge it can compute, so a check that could not run never reads as a
# pass.
#
# The two jscpd cases need node and install the pinned jscpd into the
# per-user cache on first use (network once); without node they are
# skipped with exit 77 and say so.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$SCRIPT_DIR/../dup-check.sh"
TEMPLATE="$SCRIPT_DIR/../../ci-templates/duplication.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

pass=0
fail=0

assert_eq() {
    name="$1"; want="$2"; got="$3"
    if [ "$want" = "$got" ]; then
        printf '  PASS %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL %s\n    want: %s\n    got:  %s\n' "$name" "$want" "$got" >&2
        fail=$((fail + 1))
    fi
}

assert_contains() {
    name="$1"; needle="$2"; haystack="$3"
    case "$haystack" in
        *"$needle"*)
            printf '  PASS %s\n' "$name"
            pass=$((pass + 1))
            ;;
        *)
            printf '  FAIL %s\n    missing: %s\n    in: %s\n' "$name" "$needle" "$haystack" >&2
            fail=$((fail + 1))
            ;;
    esac
}

finish() {
    printf '\ndup-check.test: %d passed, %d failed\n' "$pass" "$fail"
    [ "$fail" -eq 0 ] || exit 1
}

assert_lacks() {
    name="$1"; needle="$2"; haystack="$3"
    case "$haystack" in
        *"$needle"*)
            printf '  FAIL %s\n    unexpected: %s\n    in: %s\n' "$name" "$needle" "$haystack" >&2
            fail=$((fail + 1))
            ;;
        *)
            printf '  PASS %s\n' "$name"
            pass=$((pass + 1))
            ;;
    esac
}

git_as() {
    dir="$1"; shift
    git -C "$dir" -c user.name=dup-check -c user.email=dup-check@example.invalid \
        -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

commit() {
    git_as "$1" commit -q -m "$2"
}

short() {
    git -C "$1" rev-parse --short "$2"
}

# The base branch is `main` whatever init.defaultBranch says, so the
# fixtures' `work` branch never collides with it.
new_repo() {
    git init -q "$1"
    git -C "$1" symbolic-ref HEAD refs/heads/main
    printf 'def base():\n    return 1\n' > "$1/base.py"
    git -C "$1" add base.py
}

# Twelve lines, well over the job's 10 lines and 100 tokens.
dup_block() {
    cat <<'PY'
def blend(alpha, beta, gamma, delta):
    first = alpha * 3 + beta * 5 - gamma * 7 + delta
    second = (first - alpha) * (beta + gamma) // (delta + 1)
    third = [value * first for value in range(alpha, beta, 2)]
    fourth = {key: second + key for key in third if key % 3}
    fifth = sum(third) - len(fourth) * gamma + max(third or [0])
    sixth = min(fifth, second, first) if fifth > 0 else -fifth
    seventh = "-".join(str(item) for item in sorted(fourth))
    eighth = (sixth, seventh, fifth, fourth, third, second)
    ninth = tuple(reversed(eighth)) + (alpha, beta, gamma, delta)
    tenth = {"ninth": ninth, "eighth": eighth, "first": first}
    return tenth, ninth, eighth, seventh, sixth, fifth
PY
}

run_check() {
    rc=0
    out=$("$@" 2>&1) || rc=$?
}

# Writes the duplicate block into each named file and commits them.
commit_dup() {
    dir="$1"; message="$2"; shift 2
    for file in "$@"; do
        dup_block > "$dir/$file"
        git -C "$dir" add "$file"
    done
    commit "$dir" "$message"
}

# main's duplicate one.py ~ two.py is removed on main after the branch
# point; `work` starts at that point. Sets fork and tip.
behind_fixture() {
    new_repo "$1"
    commit_dup "$1" "base with a duplicate" one.py two.py
    fork=$(git -C "$1" rev-parse HEAD)
    git -C "$1" rm -q two.py
    commit "$1" "the base branch removes the duplicate"
    tip=$(git -C "$1" rev-parse HEAD)
    git -C "$1" checkout -q -b work "$fork"
}

last_line() {
    printf '%s\n' "$out" | tail -n 1
}

echo "── a template without a setting: refuses to run ──"
new_repo "$WORK/drift"
commit "$WORK/drift" base
grep -v 'JSCPD_VERSION:' "$TEMPLATE" > "$WORK/drift.yml"
run_check env DUP_CHECK_TEMPLATE="$WORK/drift.yml" bash "$SCRIPT" "$WORK/drift" HEAD
assert_eq "missing setting exits 2" 2 "$rc"
assert_contains "names the missing setting" "JSCPD_VERSION" "$out"

echo "── a setting named only in a comment: refuses to run ──"
sed -e 's/--min-lines 10/--min-lines=10/g' "$TEMPLATE" > "$WORK/comment.yml"
printf '    # was --min-lines 10\n' >> "$WORK/comment.yml"
run_check env DUP_CHECK_TEMPLATE="$WORK/comment.yml" bash "$SCRIPT" "$WORK/drift" HEAD
assert_eq "a commented value is not a setting" 2 "$rc"
assert_contains "names the flag it could not read" "one value of --min-lines" "$out"

echo "── no node on PATH: refuses to run and says what to install ──"
shim="$WORK/no-node-bin"
mkdir "$shim"
no_node_path="$shim"
old_ifs=$IFS
IFS=:
for dir in $PATH; do
    if [ -e "$dir/node" ]; then
        # Keep every other tool of this directory, git and python3 among them.
        for tool in "$dir"/*; do
            name=${tool##*/}
            case "$name" in node | nodejs | npm | npx) continue ;; esac
            [ -e "$shim/$name" ] || ln -s "$tool" "$shim/$name"
        done
    else
        no_node_path="$no_node_path:$dir"
    fi
done
IFS=$old_ifs
run_check env PATH="$no_node_path" bash "$SCRIPT" "$WORK/drift" HEAD
assert_eq "missing node exits 2" 2 "$rc"
assert_contains "says to install Node.js" "install Node.js" "$out"

if ! command -v node >/dev/null 2>&1; then
    finish
    echo "SKIP: no node on this host; the jscpd FAIL and PASS cases need it"
    exit 77
fi

echo "── a commit adds a 12-line block twice: FAIL naming both places ──"
repo="$WORK/adds"
new_repo "$repo"
commit "$repo" base
base=$(git -C "$repo" rev-parse HEAD)
dup_block > "$repo/one.py"
dup_block > "$repo/two.py"
git -C "$repo" add one.py two.py
commit "$repo" "adds a duplicate"
run_check bash "$SCRIPT" "$repo" "$base"
assert_eq "new duplicate exits 1" 1 "$rc"
assert_contains "names the clone in both files" "new clone: one.py:1-12 ~ two.py:1-12" "$out"
assert_contains "prints the totals line" "jscpd-new-clones: totals" "$out"
assert_eq "last line is the verdict" "dup-check: FAIL (1 new)" "$(printf '%s\n' "$out" | tail -n 1)"

echo "── the duplicate already exists on the base: PASS ──"
repo="$WORK/had"
new_repo "$repo"
dup_block > "$repo/one.py"
dup_block > "$repo/two.py"
git -C "$repo" add one.py two.py
commit "$repo" "base with a duplicate"
base=$(git -C "$repo" rev-parse HEAD)
printf 'def other():\n    return 2\n' > "$repo/three.py"
git -C "$repo" add three.py
commit "$repo" "adds an unrelated file"
printf 'not committed\n' > "$repo/scratch.txt"
run_check bash "$SCRIPT" "$repo" "$base"
assert_eq "old duplicate exits 0" 0 "$rc"
assert_contains "reports none new" "jscpd-new-clones: 0 new" "$out"
assert_contains "warns the dirty tree is not judged" "uncommitted" "$out"
assert_eq "last line is the verdict" "dup-check: PASS" "$(printf '%s\n' "$out" | tail -n 1)"

echo "── a branch behind a base that removed a duplicate: not blamed ──"
repo="$WORK/behind"
behind_fixture "$repo"
printf 'def other():\n    return 2\n' > "$repo/three.py"
git -C "$repo" add three.py
commit "$repo" "adds an unrelated file"
judged="merge of HEAD $(short "$repo" HEAD) and $tip $(short "$repo" "$tip")"
run_check bash "$SCRIPT" "$repo" "$tip"
assert_eq "a duplicate the base removed is not the branch's" 0 "$rc"
assert_contains "reports none new" "jscpd-new-clones: 0 new" "$out"
assert_contains "names the merge and the tip it judged" "$judged against $tip $(short "$repo" "$tip")" "$out"

echo "── a behind branch that adds its own copy: FAIL ──"
cp "$repo/one.py" "$repo/four.py"
git -C "$repo" add four.py
commit "$repo" "a third copy"
run_check bash "$SCRIPT" "$repo" "$tip"
assert_eq "the branch's own duplicate exits 1" 1 "$rc"
assert_contains "names the new clone" "four.py:1-12" "$out"

echo "── a git without merge-tree --write-tree: refuses to judge ──"
old_git="$WORK/old-git-bin"
mkdir "$old_git"
cat > "$old_git/git" <<EOF
#!/bin/sh
[ "\$1" = --version ] && { echo "git version 2.37.1"; exit 0; }
exec "$(command -v git)" "\$@"
EOF
chmod +x "$old_git/git"
run_check env PATH="$old_git:$PATH" bash "$SCRIPT" "$repo" "$tip"
assert_eq "git 2.37 exits 2" 2 "$rc"
assert_contains "names the version it needs" "2.38" "$(last_line)"

echo "── a shallow clone without the branch point: refuses to judge ──"
git clone -q --depth=1 --no-single-branch "file://$repo" "$WORK/shallow"
run_check bash "$SCRIPT" "$WORK/shallow" origin/main
assert_eq "missing ancestry exits 2" 2 "$rc"
assert_contains "says the history is shallow" "shallow" "$(last_line)"
assert_lacks "prints no verdict" "jscpd-new-clones:" "$out"

echo "── the base gained the code the branch adds elsewhere: FAIL ──"
repo="$WORK/both"
new_repo "$repo"
commit "$repo" base
git -C "$repo" checkout -q -b work
commit_dup "$repo" "the branch adds the block" b.py
git -C "$repo" checkout -q main
commit_dup "$repo" "the base adds the same block" a.py
tip=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" checkout -q work
run_check bash "$SCRIPT" "$repo" "$tip"
assert_eq "a clone only the merge has exits 1" 1 "$rc"
assert_eq "last line is the verdict" "dup-check: FAIL (1 new)" "$(last_line)"

echo "── the same duplicate added on both sides: PASS ──"
repo="$WORK/same"
new_repo "$repo"
commit "$repo" base
git -C "$repo" checkout -q -b work
commit_dup "$repo" "the branch adds a duplicate" one.py two.py
git -C "$repo" checkout -q main
commit_dup "$repo" "the base adds it too" one.py two.py
tip=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" checkout -q work
assert_eq "the two tips differ only in history" 0 "$(git -C "$repo" diff --quiet "$tip" HEAD; echo $?)"
run_check bash "$SCRIPT" "$repo" "$tip"
assert_eq "a duplicate the base already has exits 0" 0 "$rc"
assert_contains "reports none new" "jscpd-new-clones: 0 new" "$out"

echo "── the branch rewrites what the base deleted: refuses to judge ──"
repo="$WORK/conflict"
behind_fixture "$repo"
for file in one.py two.py; do
    dup_block | sed -e 's/alpha/kappa/g' -e 's/beta/lambda/g' -e 's/blend/mix/' > "$repo/$file"
done
git -C "$repo" add one.py two.py
commit "$repo" "replaces the duplicate with another"
run_check bash "$SCRIPT" "$repo" "$tip"
assert_eq "a conflicting merge exits 2" 2 "$rc"
assert_contains "says the merge conflicts" "conflict" "$(last_line)"
assert_contains "names the conflicting file" "two.py" "$(last_line)"
assert_lacks "prints no verdict" "jscpd-new-clones:" "$out"

echo "── criss-cross history with identical trees: PASS ──"
repo="$WORK/criss"
new_repo "$repo"
commit "$repo" base
git -C "$repo" checkout -q -b work
commit_dup "$repo" "one copy" one.py
git -C "$repo" checkout -q main
commit_dup "$repo" "the other copy" two.py
git_as "$repo" merge -q --no-edit work
other=$(git_as "$repo" commit-tree 'HEAD^{tree}' -p work -p 'HEAD^1' -m reverse)
run_check bash "$SCRIPT" "$repo" "$other"
assert_eq "an inherited duplicate exits 0" 0 "$rc"
assert_contains "reports none new" "jscpd-new-clones: 0 new" "$out"

finish
