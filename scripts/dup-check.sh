#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# dup-check.sh — CI's quality:jscpd duplication ratchet, run locally
# (vauchi/private#1506).
#
# Usage: dup-check.sh <repo-dir> [base-ref]     (base-ref: origin/main)
#
# Judges COMMITTED state: <repo-dir>'s HEAD against <base-ref>, the way
# the job judges a merge request's head against the default branch. A
# HEAD that does not contain <base-ref> is judged as its merge with it,
# what a merged-result pipeline or a rebase would see (git 2.38 or later:
# merge-tree --write-tree). A merge that conflicts, or whose common
# history a shallow clone lacks, is not guessed at (exit 2). A dirty
# working tree is warned about, not scanned. The base ref is read as it
# is locally; fetch it first for CI's view of main.
#
# The jscpd version, formats, ignore list and thresholds are read from
# ci-templates/duplication.yml, the job's own definition, so the two
# cannot drift apart: a setting the template no longer carries in the
# expected shape stops this script (exit 2) instead of being guessed.
# DUP_CHECK_TEMPLATE names another template (the sentinel test uses it).
#
# Steps, as the job runs them: jscpd with --baseline-from-ref on HEAD's
# tree checked out in a throwaway repository borrowing the source's
# objects (so .gitignore and the base ref behave as in CI's checkout),
# jscpd on the base's `git archive`, then jscpd-new-clones.py over both
# reports and the diff between them.
#
# jscpd is installed once per version into
# ${XDG_CACHE_HOME:-$HOME/.cache}/vauchi/jscpd-<version> (the only
# network use); never into the repository, never globally.
#
# Exit: 0 PASS, 1 FAIL (new clones or grown totals), 2 could not run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="${DUP_CHECK_TEMPLATE:-$SCRIPT_DIR/../ci-templates/duplication.yml}"
NEW_CLONES="$SCRIPT_DIR/jscpd-new-clones.py"

die() {
    printf 'dup-check: %s\n' "$1" >&2
    exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || die "usage: dup-check.sh <repo-dir> [base-ref]"
repo="$1"
base_ref="${2:-origin/main}"
[ -d "$repo" ] || die "no directory $repo"
[ -f "$TEMPLATE" ] || die "no CI template at $TEMPLATE"

# One value of a `NAME: "value"` variable in the template.
template_var() {
    value=$(sed -n "s/^ *$1: *\"\\([^\"]*\\)\".*/\\1/p" "$TEMPLATE")
    [ -n "$value" ] && [ "$(printf '%s\n' "$value" | wc -l | tr -d ' ')" = 1 ] \
        || die "cannot read $1 from $TEMPLATE"
    printf '%s\n' "$value"
}

# The one value a jscpd flag takes in every jscpd command of the template.
template_flag() {
    values=$(grep -v '^[[:space:]]*#' "$TEMPLATE" | grep -o -e "$1 [0-9][0-9]*" | sort -u)
    [ -n "$values" ] && [ "$(printf '%s\n' "$values" | wc -l | tr -d ' ')" = 1 ] \
        || die "cannot read one value of $1 from $TEMPLATE"
    printf '%s\n' "${values#"$1 "}"
}

version=$(template_var JSCPD_VERSION)
formats=$(template_var JSCPD_FORMATS)
ignore=$(template_var JSCPD_IGNORE)
min_lines=$(template_flag --min-lines)
min_tokens=$(template_flag --min-tokens)
threshold=$(template_flag --threshold)

install_hint="install Node.js 22 with npm (macOS: brew install node; Alpine: apk add nodejs npm; Debian: apt-get install nodejs npm)"
command -v node >/dev/null 2>&1 || die "node not found on PATH: $install_hint"
command -v git >/dev/null 2>&1 || die "git not found on PATH"
command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH (jscpd-new-clones.py needs it)"

head=$(git -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}') \
    || die "$repo has no HEAD commit"
base=$(git -C "$repo" rev-parse --verify --quiet "$base_ref^{commit}") \
    || die "base $base_ref not found in $repo (fetch it: git -C $repo fetch origin main)"

work=$(mktemp -d "${TMPDIR:-/tmp}/dup-check.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT

cache="${XDG_CACHE_HOME:-$HOME/.cache}/vauchi/jscpd-$version"
jscpd="$cache/node_modules/.bin/jscpd"
if [ ! -x "$jscpd" ]; then
    command -v npm >/dev/null 2>&1 || die "npm not found on PATH: $install_hint"
    mkdir -p "${cache%/*}"
    # A staging directory moved into place: an interrupted install never
    # leaves a half-filled cache that the check above would trust.
    staging=$(mktemp -d "$cache.partial.XXXXXX")
    echo "dup-check: installing jscpd $version into $cache (once)"
    if ! npm install --prefix "$staging" --no-save --no-audit --no-fund \
        "jscpd@$version" > "$work/npm.log" 2>&1; then
        tail -n 20 "$work/npm.log" >&2
        rm -rf "${staging:?}"
        die "npm install jscpd@$version failed"
    fi
    mv "$staging" "$cache" 2>/dev/null || rm -rf "${staging:?}"
fi
[ -x "$jscpd" ] || die "no jscpd at $jscpd after install"

# CI's git has no user configuration; neither does this one, so a local
# diff.noprefix or diff.algorithm cannot change the diff the ratchet reads.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# A repository borrowing the source's objects, not `git clone --shared`:
# a clone of a shallow source copies only what its branches reach, which
# can leave the base out. Objects the merge below writes stay in it.
tree="$work/tree"
objects=$(cd "$repo" && cd "$(git rev-parse --git-path objects)" && pwd)
shallow=$(cd "$repo" && cd "$(git rev-parse --git-path objects)/.." && pwd)/shallow
git init -q "$tree"
printf '%s\n' "$objects" > "$tree/.git/objects/info/alternates"
[ ! -f "$shallow" ] || cp "$shallow" "$tree/.git/shallow"

git_has_merge_tree() {
    git_version=$(git --version | sed -n 's/^git version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
    [ -n "$git_version" ] || return 1
    major=${git_version%%.*}
    minor=${git_version#*.}
    [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -ge 38 ]; }
}

short_head=$(git -C "$repo" rev-parse --short "$head")
short_base=$(git -C "$repo" rev-parse --short "$base")
judged="$head"
if git -C "$tree" merge-base --is-ancestor "$base" "$head"; then
    echo "dup-check: $repo committed HEAD $short_head against $base_ref $short_base (jscpd $version)"
else
    git_has_merge_tree \
        || die "$(git --version) cannot merge HEAD with $base_ref without a checkout; git 2.38 or later has merge-tree --write-tree (or rebase onto $base_ref)"
    if ! git -C "$tree" merge-base "$base" "$head" > /dev/null; then
        [ ! -f "$shallow" ] \
            || die "HEAD and $base_ref share no commit in this shallow clone, so their merge cannot be computed; fetch their history (git -C $repo fetch --unshallow origin)"
        die "HEAD and $base_ref have no common history; there is no merge to judge"
    fi
    merge_rc=0
    git -C "$tree" merge-tree --write-tree --name-only "$base" "$head" \
        > "$work/merge.txt" 2>&1 || merge_rc=$?
    case "$merge_rc" in
        0) ;;
        1)
            sed '1,/^$/d' "$work/merge.txt" >&2
            conflicts=$(sed -e '1d' -e '/^$/,$d' "$work/merge.txt" | sort -u | tr '\n' ' ')
            die "HEAD and $base_ref conflict in ${conflicts% }; no merge to judge: rebase onto $base_ref, resolve, and run again"
            ;;
        *)
            cat "$work/merge.txt" >&2
            die "git merge-tree could not merge HEAD with $base_ref (exit $merge_rc)"
            ;;
    esac
    judged=$(git -C "$tree" -c user.name=dup-check -c user.email=dup-check@example.invalid \
        commit-tree "$(head -n 1 "$work/merge.txt")" -p "$base" -p "$head" \
        -m "dup-check: merge of HEAD and $base_ref")
    echo "dup-check: HEAD does not contain $base_ref; judging their merge, as a merged-result pipeline does"
    echo "dup-check: $repo merge of HEAD $short_head and $base_ref $short_base against $base_ref $short_base (jscpd $version)"
fi
if [ -n "$(git -C "$repo" status --porcelain)" ]; then
    echo "dup-check: WARNING: $repo has uncommitted changes; they are not judged, commit them to check them"
fi
git -C "$tree" update-ref refs/remotes/origin/dup-check-base "$base"
git -C "$tree" checkout -q --detach "$judged"

run_jscpd() {
    dir="$1"; output="$2"; shift 2
    log="$output.log"
    if ! (cd "$dir" && "$jscpd" --min-lines "$min_lines" --min-tokens "$min_tokens" \
        --threshold "$threshold" --format "$formats" --ignore "$ignore" \
        "$@" --reporters json --output "$output" .) > "$log" 2>&1; then
        tail -n 20 "$log" >&2
        die "jscpd failed in $dir (CI fails the job here too)"
    fi
}

run_jscpd "$tree" "$work/branch-report" --baseline-from-ref origin/dup-check-base
mkdir "$work/main"
git -C "$tree" archive "$base" | tar -x -C "$work/main"
run_jscpd "$work/main" "$work/main-report"

git -C "$tree" diff --name-status -M "$base" "$judged" > "$work/name-status.txt"
git -C "$tree" diff -U0 -M "$base" "$judged" > "$work/line-shifts.diff"

rc=0
python3 "$NEW_CLONES" \
    --branch "$work/branch-report/jscpd-report.json" \
    --main "$work/main-report/jscpd-report.json" \
    --name-status "$work/name-status.txt" \
    --diff "$work/line-shifts.diff" --allowed 0 > "$work/verdict.txt" 2>&1 || rc=$?
cat "$work/verdict.txt"
new=$(grep -c '^new clone: ' "$work/verdict.txt" || true)
case "$rc" in
    0) echo "dup-check: PASS" ;;
    1) echo "dup-check: FAIL ($new new)"; exit 1 ;;
    *) die "jscpd-new-clones.py could not compare the reports (exit $rc)" ;;
esac
