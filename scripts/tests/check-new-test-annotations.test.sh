#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

set -eu
# dash has no pipefail, and this file runs under sh, dash and bash.
if (set -o pipefail) 2>/dev/null; then set -o pipefail; fi
checker=$(cd "$(dirname "$0")/.." && pwd)/check-new-test-annotations.sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
git init -q "$scratch/repo"
cd "$scratch/repo"
git config user.name Fixture
git config user.email fixture@example.invalid
git config diff.renames copy
mkdir src
cat > src/old.rs <<'RS'
#[test]
fn moved_contract() {
    let value = 42;
    assert_eq!(value, 42);
}
RS
git add src/old.rs
git commit -qm 'fixture: original test'
base=$(git rev-parse HEAD)
cp src/old.rs src/new.rs
printf 'pub use crate::new::*;\n' > src/old.rs
git add src
git commit -qm 'fixture: relocate test and retain alias'
if bash "$checker" "$base" > "$scratch/red.log" 2>&1; then
    echo 'FAIL: copy detection hid an unannotated relocated test' >&2
    exit 1
fi
grep -q '1 new test(s) missing annotations' "$scratch/red.log"
{
    printf '// @internal — fixture contract\n'
    cat src/new.rs
} > "$scratch/annotated.rs"
cp "$scratch/annotated.rs" src/new.rs
git add src/new.rs
git commit -qm 'fixture: annotate relocated test'
bash "$checker" "$base" > "$scratch/green.log"
grep -q 'All 1 new test(s) have annotations' "$scratch/green.log"
echo 'PASS: relocated tests are checked independently of Git copy detection'

# A base the repository does not have (a shallow clone, a mistyped sha)
# must stop the gate: with no diff it used to count zero new tests and
# pass (vauchi/private#203).
missing_base=0000000000000000000000000000000000000001
if bash "$checker" "$missing_base" > "$scratch/no-base.log" 2>&1; then
    echo 'FAIL: the gate passed although its diff base does not exist' >&2
    cat "$scratch/no-base.log" >&2
    exit 1
fi
if grep -q 'nothing to check' "$scratch/no-base.log"; then
    echo 'FAIL: the gate reported nothing to check for a base it could not read' >&2
    exit 1
fi
grep -q "$missing_base" "$scratch/no-base.log"
echo 'PASS: an unreadable diff base fails the gate and is named'

# A depth-1 CI clone of a long branch holds both ends of the diff but
# none of the commits between them, so git merge-base fails although
# the histories meet (vauchi/private#1477). The gate must fetch the
# missing history before it gives up, and still fail closed when the
# histories are unrelated or origin cannot be reached.
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
git init -q "$scratch/work"
cd "$scratch/work"
git checkout -q -b main
git commit -q --allow-empty -m 'fixture: main root'
git checkout -q -b long
mkdir src
{
    printf '// @internal — fixture contract\n'
    printf '#[test]\nfn long_branch_contract() {}\n'
} > src/long.rs
git add src/long.rs
git commit -q -m 'fixture: annotated test early on the long branch'
commit_count=0
while [ "$commit_count" -lt 70 ]; do
    commit_count=$((commit_count + 1))
    git commit -q --allow-empty -m "fixture: long branch commit $commit_count"
done
git checkout -q main
git commit -q --allow-empty -m 'fixture: main moves on'
git checkout -q --orphan unrelated
git commit -q --allow-empty -m 'fixture: unrelated root'
git clone -q --bare "$scratch/work" "$scratch/origin.git"
main_tip=$(git -C "$scratch/origin.git" rev-parse main)
unrelated_tip=$(git -C "$scratch/origin.git" rev-parse unrelated)

shallow_clone() { # $1 = destination
    git clone -q --depth 1 --branch long "file://$scratch/origin.git" "$1"
    if [ "$(git -C "$1" rev-parse --is-shallow-repository)" != true ]; then
        echo "FAIL: fixture clone $1 is not shallow" >&2
        exit 1
    fi
}

expect_no_history() { # $1 = case label, $2 = base, $3 = log
    rc=0
    bash "$checker" "$2" > "$3" 2>&1 || rc=$?
    if [ "$rc" -ne 2 ]; then
        echo "FAIL: $1: the gate exited $rc, expected 2" >&2
        cat "$3" >&2
        exit 1
    fi
    if ! grep -q "$2 and HEAD share no history here; the gate did not run" "$3"; then
        echo "FAIL: $1: the gate did not say the histories do not meet" >&2
        cat "$3" >&2
        exit 1
    fi
}

shallow_clone "$scratch/shallow"
cd "$scratch/shallow"
rc=0
bash "$checker" "$main_tip" > "$scratch/shallow.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: a depth-1 clone of a long branch stopped the gate (exit $rc)" >&2
    cat "$scratch/shallow.log" >&2
    exit 1
fi
grep -q 'All 1 new test(s) have annotations' "$scratch/shallow.log"
echo 'PASS: a depth-1 clone of a long branch fetches the history the gate needs'

shallow_clone "$scratch/shallow-unrelated"
cd "$scratch/shallow-unrelated"
expect_no_history 'shallow clone, unrelated base' "$unrelated_tip" "$scratch/shallow-unrelated.log"
echo 'PASS: unrelated histories still fail the gate in a shallow clone'

for unreachable in removed missing; do
    shallow_clone "$scratch/offline-$unreachable"
    cd "$scratch/offline-$unreachable"
    git fetch -q --depth 1 origin main
    if [ "$unreachable" = removed ]; then
        git remote remove origin
    else
        git remote set-url origin "file://$scratch/no-such-origin.git"
    fi
    expect_no_history "origin $unreachable" "$main_tip" "$scratch/offline-$unreachable.log"
done
echo 'PASS: a shallow clone that cannot reach origin fails the gate'

git clone -q --no-single-branch "file://$scratch/origin.git" "$scratch/full"
cd "$scratch/full"
git checkout -q long
bash "$checker" "$main_tip" > "$scratch/full.log"
grep -q 'All 1 new test(s) have annotations' "$scratch/full.log"
expect_no_history 'full clone, unrelated base' "$unrelated_tip" "$scratch/full-unrelated.log"
echo 'PASS: a full clone runs the gate and fails it for unrelated histories'

