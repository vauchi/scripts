#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Sentinel suite for `fetch_ref` in ci-templates/rust-base.yml, the
# checkout every shell-executor job runs under GIT_STRATEGY: none. Both
# copies (.shell-checkout and .self-hosted), and lint:reuse's own copy in
# ci-templates/reuse.yml, and the two in this repository's .gitlab-ci.yml,
# are extracted and run against a local origin that carries a main branch,
# a feature branch behind it, and the merge request's train and merge refs.
#
# On a merge-train pipeline the job must test the car GitLab merges,
# refs/merge-requests/<iid>/train at CI_COMMIT_SHA, not the branch head the
# train is about to rebase past (vauchi/private#1214). On a merged-result
# pipeline it must test refs/merge-requests/<iid>/merge at CI_COMMIT_SHA,
# the branch merged with main, not the branch head (vauchi/private#1561).
# A detached merge-request pipeline checks out the branch head, and a push
# pipeline checks out CI_COMMIT_SHA from CI_COMMIT_REF_NAME. The log line
# after the checkout names which of these it did.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="$SCRIPT_DIR/../../ci-templates/rust-base.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0

cat > "$WORK/refuse-sha-fetch.sh" <<'SEAM'
git() {
    if [ "$1" = fetch ] && [ "$2" = origin ] \
        && printf '%s\n' "${3:-}" | grep -Eq '^([0-9a-f]{40}|[0-9a-f]{64})$'; then
        if [ "${REFUSE_SHA_FETCH:-0}" = 1 ]; then
            echo "fatal: fetch by commit refused (fixture)" >&2
            return 128
        fi
        if [ -n "${REFUSE_FIRST_SHA_FETCHES:-}" ]; then
            refused=$(cat "$REFUSE_COUNT_FILE" 2>/dev/null || echo 0)
            if [ "$refused" -lt "$REFUSE_FIRST_SHA_FETCHES" ]; then
                echo $((refused + 1)) > "$REFUSE_COUNT_FILE"
                echo "fatal: fetch by commit refused (fixture, $((refused + 1)))" >&2
                return 128
            fi
        fi
    fi
    command git "$@"
}
SEAM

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

# The Nth `fetch_ref() {` ... `}` block of the template, de-indented.
extract_fetch_ref() {
    awk -v want="$1" '
        /^      (fetch_ref|fetch_and_checkout)\(\) \{$/ { n += 1; if (n == want) on = 1 }
        on { line = $0; sub(/^      /, "", line); sub(/fetch_and_checkout/, "fetch_ref", line); print line }
        on && /^      \}$/ { exit }
    ' "${2:-$TEMPLATE}"
}
extract_fetch_ref 1 > "$WORK/light.sh"
extract_fetch_ref 2 > "$WORK/full.sh"
extract_fetch_ref 1 "$SCRIPT_DIR/../../ci-templates/reuse.yml" > "$WORK/reuse.sh"
extract_fetch_ref 1 "$SCRIPT_DIR/../../.gitlab-ci.yml" > "$WORK/shellcheck.sh"
extract_fetch_ref 2 "$SCRIPT_DIR/../../.gitlab-ci.yml" > "$WORK/ci-lint.sh"
extract_checkout_block() {
    awk -v want="$1" '
        /^      REPO_URL=/ { n += 1; if (n == want) on = 1 }
        on && (/^    - / || /^  [a-zA-Z_]+:/ || /^[^ #]/) { exit }
        on { line = $0; sub(/^      /, "", line); print line }
    ' "${2:-$TEMPLATE}"
}
extract_checkout_block 1 > "$WORK/light-block.sh"
extract_checkout_block 2 > "$WORK/full-block.sh"
extract_checkout_block 1 "$SCRIPT_DIR/../../ci-templates/reuse.yml" > "$WORK/reuse-block.sh"
extract_checkout_block 1 "$SCRIPT_DIR/../../.gitlab-ci.yml" > "$WORK/shellcheck-block.sh"
extract_checkout_block 2 "$SCRIPT_DIR/../../.gitlab-ci.yml" > "$WORK/ci-lint-block.sh"
assert_eq "both fetch_ref copies were found in the template" "yes" \
    "$(grep -q 'fetch_ref' "$WORK/light.sh" && grep -q 'fetch_ref' "$WORK/full.sh" && echo yes || echo no)"
# One text in five places: each job defines how it fetches (_fetch_once,
# _fetch_retrying) and shares what it fetches. A copy that drifts from
# the others fails here before any case runs it.
for copy in full reuse shellcheck ci-lint; do
    assert_eq "$copy: fetch_ref is the same text as .shell-checkout's" same \
        "$(cmp -s "$WORK/light.sh" "$WORK/$copy.sh" && echo same || echo differs)"
done
for id in "$(printf '%040d' 0 | tr 0 a)" "$(printf '%064d' 0 | tr 0 b)"; do
    assert_eq "the refusal seam refuses a fetch by the ${#id}-digit commit id" \
        "fatal: fetch by commit refused (fixture)" \
        "$(cd "$WORK" && REFUSE_SHA_FETCH=1 bash -c '. "$1"; git fetch origin "$2"' _ \
            "$WORK/refuse-sha-fetch.sh" "$id" 2>&1)"
done

# ── Fixture: main moved past a feature branch; the train car is the
#    branch rebased onto the new main. ───────────────────────────────
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git init -q --bare "$WORK/origin.git"
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/main
git init -q "$WORK/seed"
( cd "$WORK/seed" || exit 1
  git remote add origin "file://$WORK/origin.git"
  git checkout -q -b main
  echo a > a; git add a; git commit -q -m base
  git checkout -q -b feature
  echo b > b; git add b; git commit -q -m "feature work"
  git checkout -q main
  echo a2 > a; echo fix > main-fix; git add a main-fix
  git commit -q -m "main moved on"
  git checkout -q -b train main
  git cherry-pick feature >/dev/null
  git checkout -q -b merged main
  git merge -q --no-ff -m "Merge branch 'feature' into 'main'" feature
  git push -q origin main feature
  git push -q origin train:refs/merge-requests/7/train
  git push -q origin merged:refs/merge-requests/7/merge
)
MAIN_SHA=$(git -C "$WORK/seed" rev-parse main)
BRANCH_SHA=$(git -C "$WORK/seed" rev-parse feature)
TRAIN_SHA=$(git -C "$WORK/seed" rev-parse train)
MERGED_SHA=$(git -C "$WORK/seed" rev-parse merged)
assert_eq "the fixture's train car differs from the branch head" "no" \
    "$([ "$TRAIN_SHA" = "$BRANCH_SHA" ] && echo yes || echo no)"
assert_eq "the fixture's branch head lacks the file its merged result has" \
    "no yes" \
    "$(git -C "$WORK/seed" cat-file -e "$BRANCH_SHA:main-fix" 2>/dev/null && echo yes || echo no) $(git -C "$WORK/seed" cat-file -e "$MERGED_SHA:main-fix" && echo yes || echo no)"

# $1 = copy (light|full), then the job's CI variables as NAME=VALUE pairs.
# Prints the sha the checkout left at HEAD, or FAILED.
checkout_with() {
    copy="$1"; shift
    rm -rf "$WORK/job" && mkdir -p "$WORK/job"
    (
        cd "$WORK/job" || exit 99
        git init -q
        git remote add origin "file://${FIXTURE_ORIGIN:-$WORK/origin.git}"
        # The full copy fetches through this wrapper; the light copy calls
        # git directly.
        # CI variables must expand inside the child shell.
        # shellcheck disable=SC2016
        env "$@" bash -c '
            . "${0%/*}/refuse-sha-fetch.sh"
            fetch_with_retry() { git fetch origin "$1" --depth 20; }
            _git_fetch_bounded() { git fetch "$@"; }
            _fetch_once() { git fetch origin "$1" --depth 20; }
            _fetch_retrying() { _fetch_once "$1"; }
            . "$0"
            fetch_ref >/dev/null 2>&1 && git rev-parse HEAD || echo FAILED
        ' "$WORK/$copy.sh"
    )
}

# A real origin loses a ref after the job has cached its objects and
# remote-tracking branches. Conditional invocation matches CI's `if !`
# caller, where Bash does not enforce implicit errexit (#1268).
checkout_after_ref_removed() {
    copy="$1"; removed_ref="$2"; shift 2
    rm -rf "$WORK/cached-job" "$WORK/broken-origin.git"
    git clone -q --mirror "$WORK/origin.git" "$WORK/broken-origin.git" || return 99
    mkdir -p "$WORK/cached-job" || return 99
    (
        cd "$WORK/cached-job" || exit 99
        git init -q || exit 99
        git remote add origin "file://$WORK/broken-origin.git" || exit 99
        git fetch -q origin main feature refs/merge-requests/7/train \
            refs/merge-requests/7/merge --depth 20 || exit 99
        git checkout -q origin/feature || exit 99
        git rev-parse origin/main >/dev/null || exit 99
        git cat-file -e "${TRAIN_SHA}^{commit}" || exit 99
        git cat-file -e "${MERGED_SHA}^{commit}" || exit 99
        if [ "$removed_ref" = recover ]; then
            git config --add remote.origin.fetch 'invalid refspec' || exit 99
        elif [ "$removed_ref" = move-merge-ref ] || [ "$removed_ref" = cold-move-merge-ref ]; then
            git -C "$WORK/broken-origin.git" fetch -q "$WORK/moved-origin.git" \
                +refs/merge-requests/7/merge:refs/merge-requests/7/merge || exit 99
            git -C "$WORK/broken-origin.git" update-ref "refs/keep-around/$MERGED_SHA" "$MERGED_SHA" || exit 99
            git -C "$WORK/broken-origin.git" config transfer.hideRefs refs/keep-around || exit 99
            git -C "$WORK/broken-origin.git" config uploadpack.allowReachableSHA1InWant true || exit 99
            if [ "$removed_ref" = cold-move-merge-ref ]; then
                rm -rf .git || exit 99
            fi
        elif [ -n "$removed_ref" ]; then
            git -C "$WORK/broken-origin.git" show-ref --verify --quiet "$removed_ref" || exit 99
            git -C "$WORK/broken-origin.git" update-ref -d "$removed_ref" || exit 99
        fi
        fixture_job_token="fixture-${WORK##*/}"
        rm -f "$WORK/refused-sha-fetches"
        # CI variables must expand inside the child shell.
        # shellcheck disable=SC2016
        if result=$(env \
            GIT_CONFIG_COUNT=1 \
            GIT_CONFIG_KEY_0="url.file://$WORK/broken-origin.git.insteadOf" \
            GIT_CONFIG_VALUE_0="https://gitlab-ci-token:${fixture_job_token}@gitlab.com/fixture/project.git" \
            CI_JOB_TOKEN="$fixture_job_token" \
            REFUSE_COUNT_FILE="$WORK/refused-sha-fetches" \
            "$@" bash -c '
            set -e
            . "${0%/*}/refuse-sha-fetch.sh"
            if [ "${CHECKOUT_BLOCK:-0}" = 1 ]; then
                timeout() { shift; "$@"; }
                sleep() { :; }
                . "${0%.sh}-block.sh"
                if [ "${CHECKOUT_RECOVERY:-0}" = 1 ]; then
                    test "$(git config --get-all remote.origin.fetch)" = "+refs/heads/*:refs/remotes/origin/*"
                fi
                echo "VALIDATION_STARTED $(git rev-parse HEAD)"
                exit 0
            fi
            fetch_with_retry() { git fetch origin "$1" --depth 20; }
            _git_fetch_bounded() { git fetch "$@"; }
            _fetch_once() { git fetch origin "$1" --depth 20; }
            _fetch_retrying() { _fetch_once "$1"; }
            . "$0"
            fetch_ref >/dev/null 2>&1 && git rev-parse HEAD || echo FAILED
        ' "$WORK/$copy.sh" 2>&1); then
            printf '%s\n' "$result"
        else
            case "$result" in
                *VALIDATION_STARTED*) printf "UNEXPECTED VALIDATION: %s\n" "$result" ;;
                *"ERROR: source checkout failed after clean-clone recovery"*) echo FAILED ;;
                *) printf "UNEXPECTED FAILURE: %s\n" "$result" ;;
            esac
        fi
    )
}

for copy in light full reuse shellcheck ci-lint; do
    got=$(checkout_with "$copy" \
        CI_MERGE_REQUEST_EVENT_TYPE=merge_train CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$TRAIN_SHA")
    assert_eq "$copy: a merge-train pipeline checks out the train car at CI_COMMIT_SHA" \
        "$TRAIN_SHA" "$got"

    got=$(checkout_with "$copy" \
        CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")
    assert_eq "$copy: a detached pipeline checks out the branch head" \
        "$BRANCH_SHA" "$got"

    # This suite itself runs inside a merge-request job, whose
    # CI_MERGE_REQUEST_* variables the inner shell would inherit; the push
    # case names them empty, which fetch_ref reads as unset.
    got=$(checkout_with "$copy" \
        CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
        CI_COMMIT_REF_NAME=main CI_COMMIT_SHA="$MAIN_SHA")
    assert_eq "$copy: a push pipeline checks out CI_COMMIT_SHA of its ref" \
        "$MAIN_SHA" "$got"
done

for copy in light full reuse shellcheck ci-lint; do
    got=$(checkout_after_ref_removed "$copy" refs/heads/feature \
        CHECKOUT_BLOCK=1 CI_PROJECT_PATH=fixture/project \
        CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")
    assert_eq "$copy: exhausted clean-clone recovery cannot start validation" "FAILED" "$got"

    got=$(checkout_after_ref_removed "$copy" '' \
        CHECKOUT_BLOCK=1 CI_PROJECT_PATH=fixture/project \
        CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")
    assert_eq "$copy: successful bootstrap validates the fetched source" \
        "VALIDATION_STARTED $BRANCH_SHA" "$(printf '%s\n' "$got" | tail -n 1)"

    if [ "$copy" = light ] || [ "$copy" = full ]; then
        assert_eq "$copy: checkout records last use for warm storage retention" yes \
            "$(test -f "$WORK/cached-job/.cache/vauchi-ci/last-used" && echo yes || echo no)"
    fi

    got=$(checkout_after_ref_removed "$copy" recover \
        CHECKOUT_BLOCK=1 CHECKOUT_RECOVERY=1 CI_PROJECT_PATH=fixture/project \
        CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
        CI_COMMIT_REF_NAME=main CI_COMMIT_SHA="$MAIN_SHA")
    assert_eq "$copy: clean-clone recovery repairs invalid cached fetch configuration" \
        "VALIDATION_STARTED $MAIN_SHA" "$(printf '%s\n' "$got" | tail -n 1)"

    got=$(checkout_after_ref_removed "$copy" '' \
        CHECKOUT_BLOCK=1 CI_PROJECT_PATH=fixture/project \
        CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
        CI_COMMIT_REF_NAME=main CI_COMMIT_SHA=0000000000000000000000000000000000000000)
    assert_eq "$copy: successful fetch with failed checkout cannot start validation" "FAILED" "$got"
done

for copy in reuse shellcheck ci-lint; do
got=$(checkout_with "$copy" \
    CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
    CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
    CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")
assert_eq "$copy: a healthy MR checks out its branch head" "$BRANCH_SHA" "$got"
got=$(checkout_with "$copy" \
    CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
    CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
    CI_COMMIT_REF_NAME=main CI_COMMIT_SHA="$MAIN_SHA")
assert_eq "$copy: a healthy push checks out its commit" "$MAIN_SHA" "$got"
done

for copy in light full reuse shellcheck ci-lint; do
    got=$(checkout_after_ref_removed "$copy" refs/heads/feature \
        CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")
    assert_eq "$copy: failed MR fetch cannot use a cached branch" "FAILED" "$got"

    got=$(checkout_after_ref_removed "$copy" refs/heads/main \
        CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
        CI_COMMIT_REF_NAME=main CI_COMMIT_SHA="$MAIN_SHA")
    assert_eq "$copy: failed push fetch cannot use cached commit objects" "FAILED" "$got"
done

for copy in light full reuse shellcheck ci-lint; do
    got=$(checkout_after_ref_removed "$copy" refs/merge-requests/7/train \
        CI_MERGE_REQUEST_EVENT_TYPE=merge_train CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$TRAIN_SHA")
    assert_eq "$copy: failed train fetch cannot use cached commit objects" "FAILED" "$got"
done

# GitLab regenerates refs/merge-requests/<iid>/merge when main moves, while
# the pipeline created on the old merge commit is still running or is
# retried; the merge ref no longer leads to that commit. This origin
# serves the old commit by its full id from a ref it does not advertise.
# Over SSH gitlab.com did that for a superseded merge commit (private#1561);
# whether a job token's HTTPS fetch does is not observed, which is why the
# merge ref stays the fallback. Under protocol v2, git's default and the
# one file:// uses here, upload-pack serves any object it holds by id;
# allowReachableSHA1InWant gives v0 the same for a commit only a hidden
# ref holds (seen with git 2.56.0 and 2.50.1).
git clone -q --mirror "$WORK/origin.git" "$WORK/moved-origin.git"
git -C "$WORK/moved-origin.git" config uploadpack.allowReachableSHA1InWant true
git -C "$WORK/moved-origin.git" config transfer.hideRefs refs/keep-around
git -C "$WORK/moved-origin.git" update-ref "refs/keep-around/$MERGED_SHA" "$MERGED_SHA"
( cd "$WORK/seed" || exit 1
  git checkout -q main
  echo again > main-again; git add main-again
  git commit -q -m "main moved again"
  git checkout -q -b merged-again main
  git merge -q --no-ff -m "Merge branch 'feature' into 'main'" feature
  git push -q -f "file://$WORK/moved-origin.git" \
      main merged-again:refs/merge-requests/7/merge
)
MOVED_MERGE_SHA=$(git -C "$WORK/moved-origin.git" rev-parse refs/merge-requests/7/merge)
assert_eq "the moved merge ref no longer leads to the pipeline's merge commit" no \
    "$(git -C "$WORK/moved-origin.git" merge-base --is-ancestor "$MERGED_SHA" "$MOVED_MERGE_SHA" && echo yes || echo no)"

for copy in light full reuse shellcheck ci-lint; do
    got=$(FIXTURE_ORIGIN="$WORK/moved-origin.git" checkout_with "$copy" \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: a merged-result job after the merge ref moved checks out the pipeline's sha" \
        "$MERGED_SHA" "$got"
done

# The log line after the checkout, from a run of the whole checkout block
# that went on to validation: a block that logs and then stops is a
# failure, not a log line. rust-base's blocks also log their directory,
# "Checked out in" (#1607).
checkout_log() {
    copy="$1"; shift
    checkout_log_after "$copy" '' "$@"
}
checkout_log_after() {
    copy="$1"; change="$2"; shift 2
    out=$(checkout_after_ref_removed "$copy" "$change" \
        CHECKOUT_BLOCK=1 CI_PROJECT_PATH=fixture/project "$@")
    line=$(printf '%s\n' "$out" | grep -E '^Checked out [0-9a-f]+: ' || echo "no Checked out line")
    case "$(printf '%s\n' "$out" | tail -n 1)" in
        "VALIDATION_STARTED "*) printf '%s\n' "$line" ;;
        *) printf 'validation never started after: %s\n' "$line" ;;
    esac
}

for copy in light full reuse shellcheck ci-lint; do
    got=$(checkout_with "$copy" \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: a merged-result pipeline checks out the merged result at CI_COMMIT_SHA" \
        "$MERGED_SHA" "$got"
    assert_eq "$copy: the merged result has main's file the branch head lacks" yes \
        "$(test -f "$WORK/job/main-fix" && echo yes || echo no)"

    got=$(checkout_with "$copy" REFUSE_SHA_FETCH=1 \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: a refused fetch by commit falls back to the merge ref" \
        "$MERGED_SHA" "$got"

    got=$(checkout_after_ref_removed "$copy" refs/merge-requests/7/merge \
        REFUSE_SHA_FETCH=1 \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: both fetches refused cannot use cached commit objects" "FAILED" "$got"

    got=$(FIXTURE_ORIGIN="$WORK/moved-origin.git" checkout_with "$copy" \
        REFUSE_SHA_FETCH=1 \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: a refused fetch by commit and a moved merge ref fail, never another tree" \
        "FAILED" "$got"

    assert_eq "$copy: the log names the merged result fetched by commit" \
        "Checked out $MERGED_SHA: the merged result, by commit" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")"
    assert_eq "$copy: the log names the merged result fetched by merge ref" \
        "Checked out $MERGED_SHA: the merged result, by merge ref refs/merge-requests/7/merge" \
        "$(checkout_log "$copy" REFUSE_SHA_FETCH=1 \
            CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")"
    assert_eq "$copy: the log names the branch head" \
        "Checked out $BRANCH_SHA: the branch head, feature" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$BRANCH_SHA")"
    assert_eq "$copy: the log names the pipeline commit" \
        "Checked out $MAIN_SHA: the pipeline commit of main" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
            CI_COMMIT_REF_NAME=main CI_COMMIT_SHA="$MAIN_SHA")"
done

# The log names what supplied the merged result: the fetch by commit, the
# merge ref, or the job's own cache when the merge ref has moved on.
for copy in light full reuse shellcheck ci-lint; do
    assert_eq "$copy: a warm job whose merge ref moved on logs the commit as already present" \
        "Checked out $MERGED_SHA: the merged result, already present (refs/merge-requests/7/merge has moved on)" \
        "$(checkout_log_after "$copy" move-merge-ref REFUSE_SHA_FETCH=1 \
            CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")"

    # Only the commit itself supplies a cold job once its merge ref has
    # moved on: transient refusals of that fetch must not use up the
    # retries and the clean-clone recovery on the merge ref.
    assert_eq "$copy: a cold job whose merge ref moved on gets past two refused fetches by commit" \
        "Checked out $MERGED_SHA: the merged result, by commit" \
        "$(checkout_log_after "$copy" cold-move-merge-ref REFUSE_FIRST_SHA_FETCHES=2 \
            CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")"

    got=$(checkout_after_ref_removed "$copy" cold-move-merge-ref \
        CHECKOUT_BLOCK=1 CI_PROJECT_PATH=fixture/project REFUSE_SHA_FETCH=1 \
        CI_MERGE_REQUEST_EVENT_TYPE=merged_result CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
        CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$MERGED_SHA")
    assert_eq "$copy: a cold job whose merge ref moved on and whose fetch by commit is refused cannot start validation" \
        "FAILED" "$got"
done

# A branch name is data: git accepts pretty-format placeholders in one,
# and the log prints them as they are.
PLACEHOLDER_BRANCH='fmt-%H%n%h'
git -C "$WORK/seed" push -q origin "feature:refs/heads/$PLACEHOLDER_BRANCH"
for copy in light full reuse shellcheck ci-lint; do
    assert_eq "$copy: the log prints a branch name with format placeholders as it is" \
        "Checked out $BRANCH_SHA: the branch head, $PLACEHOLDER_BRANCH" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE=detached CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME="$PLACEHOLDER_BRANCH" \
            CI_COMMIT_REF_NAME="$PLACEHOLDER_BRANCH" CI_COMMIT_SHA="$BRANCH_SHA")"
    assert_eq "$copy: the log prints a ref name with format placeholders as it is" \
        "Checked out $BRANCH_SHA: the pipeline commit of $PLACEHOLDER_BRANCH" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE= CI_MERGE_REQUEST_IID= \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME= \
            CI_COMMIT_REF_NAME="$PLACEHOLDER_BRANCH" CI_COMMIT_SHA="$BRANCH_SHA")"
done

for copy in light full reuse shellcheck ci-lint; do
    assert_eq "$copy: the log names the train car" \
        "Checked out $TRAIN_SHA: the train car, refs/merge-requests/7/train" \
        "$(checkout_log "$copy" \
            CI_MERGE_REQUEST_EVENT_TYPE=merge_train CI_MERGE_REQUEST_IID=7 \
            CI_MERGE_REQUEST_SOURCE_BRANCH_NAME=feature \
            CI_COMMIT_REF_NAME=feature CI_COMMIT_SHA="$TRAIN_SHA")"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
