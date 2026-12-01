#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# agent-team.sh — run a critic role on the providers that did not write the
# change, and keep score of what their findings were worth.
#
# Usage: agent-team.sh tier    <repo_dir>
#        agent-team.sh review  <repo_dir> [auto|<provider>[,<provider>]]
#        agent-team.sh redteam <repo_dir> [auto|<provider>[,<provider>]]
#        agent-team.sh consult <file>     [auto|<provider>[,<provider>]]
#        agent-team.sh outcome <run-id> <provider> F<n> \
#                              <confirmed|refuted|duplicate|unactionable> [note...]
#        agent-team.sh score
#
# Advisory: a critic that finds defects still exits 0. A critic that fails
# to run, or a working tree that changed under the critics, exits 1.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BRIEFS=${AGENT_TEAM_BRIEFS:-$HERE/agent-team}
LEDGER=${AGENT_TEAM_LEDGER:-$HERE/../../_private/docs/agent-findings}
ALL_PROVIDERS=${AGENT_TEAM_PROVIDERS_ALL:-codex kimi claude}
MAX_BYTES=${AGENT_TEAM_MAX_BYTES:-200000}
TIMEOUT_SECS=${AGENT_TEAM_TIMEOUT:-900}
# kimi takes the prompt as one argument, and Linux caps a single argument at
# 131072 bytes (MAX_ARG_STRLEN); the margin holds the brief and the subjects.
ARGV_CEILING=100000
ARGV_MAX=131000
SUBJECTS_MAX=4000

WORKFLOW_RE='(^|/)\.gitlab-ci\.yml$|(^|/)\.gitlab/|^ci/|(^|/)ci-templates/|(^|/)hooks/|(^|/)justfile$|\.just$|^\.claude/(agents|rules|skills|settings)|^\.codex/|^\.kimi-code/|^scripts/[^/]+\.sh$|^scripts/agent-team/'
MECHANICAL_RE='\.(md|txt)$|^locales/'
SECRET_RE='glpat-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{36,}|sk-[A-Za-z0-9]{32,}|xox[baprs]-[A-Za-z0-9-]{10,}|-----BEGIN ([A-Z]+ )?PRIVATE KEY-----'

die() { echo "ERROR: $*" >&2; exit 2; }

usage() {
    sed -n '9,15p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

# One file per run: sessions in other slots add runs in parallel, and two
# merge requests that append to one shared file conflict.
require_ledger() {
    [[ -d "$LEDGER" ]] || die "findings ledger directory not found: $LEDGER (set AGENT_TEAM_LEDGER)"
}

ledger_lines() { cat "$LEDGER"/r[0-9]*.md 2>/dev/null || true; }

require_branch() { # $1=repo_dir → sets BRANCH
    git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repo: $1"
    BRANCH=$(git -C "$1" rev-parse --abbrev-ref HEAD)
    [[ "$BRANCH" != "main" ]] || die "on main: nothing to judge. Switch to a feature branch."
    git -C "$1" rev-parse --verify --quiet origin/main >/dev/null \
        || die "origin/main missing in $1: run \`just git fetch\` first."
}

repo_name() { basename "$(git -C "$1" rev-parse --show-toplevel)"; }

# Here-strings, not `printf | grep -q`: grep -q exits at the first match, and
# under pipefail a writer killed by SIGPIPE would read as "no match", which
# rates a large protocol change below its tier.
tier_of() { # $1=repo_dir → tags on stdout
    local paths high_re tags=""
    paths=$(git -C "$1" diff --name-only origin/main...HEAD)
    [[ -n "$paths" ]] || die "no changes on $BRANCH vs origin/main: nothing to judge."
    case "$(repo_name "$1")" in
        relay|ohttp-relay) high_re='^src/' ;;
        *) high_re='^(vauchi-core/src/(crypto|exchange|network|backup|recovery|sync|notice|identity|storage)/|vauchi-core/verification/|vauchi-protocol/src/)' ;;
    esac
    if grep -qE "$high_re" <<<"$paths"; then tags="high"; fi
    if grep -qE "$WORKFLOW_RE" <<<"$paths"; then tags="${tags:+$tags }workflow"; fi
    if [[ -z "$tags" ]]; then
        if grep -qvE "$MECHANICAL_RE" <<<"$paths"; then tags="standard"; else tags="mechanical"; fi
    fi
    printf '%s' "$tags"
}

print_plan() { # $1=tags
    local executor before_code="-" before_mr="-" critics="none"
    case " $1 " in
        *" high "*) executor=session; before_code=consult; before_mr="review redteam"; critics=all ;;
        *" workflow "*) executor=session; before_mr="review redteam"; critics=all ;;
        *" standard "*) executor=executor; before_mr=review; critics=one ;;
        *) executor=mechanical-edit ;;
    esac
    printf 'tier: %s\nexecutor: %s\nbefore-code: %s\nbefore-mr: %s\ncritics: %s\n' \
        "$1" "$executor" "$before_code" "$before_mr" "$critics"
}

run_count() { # $1=role $2=provider
    ledger_lines | grep -cE "\| run \| r[0-9]+ \| $1 \| $2 \|" || true
}

# With one critic per run, send each run to the provider with the fewest
# runs so far: the ledger can only compare providers it has data on.
least_used() { # $1=role $2=providers
    local best="" best_n=0 p n
    for p in $2; do
        n=$(run_count "$1" "$p")
        if [[ -z "$best" || "$n" -lt "$best_n" ]]; then best=$p; best_n=$n; fi
    done
    printf '%s' "$best"
}

# `just harness codex|kimi` exports a session id with the harness as its
# prefix and nothing else; Claude Code sets CLAUDECODE. A session started
# some other way has to say what it is: guessing would let it review its
# own work.
session_provider() {
    if [[ -n "${VAUCHI_AGENT:-}" ]]; then printf '%s' "$VAUCHI_AGENT"; return 0; fi
    case "${VAUCHI_SESSION_ID:-}" in
        codex-*) printf 'codex'; return 0 ;;
        kimi-*) printf 'kimi'; return 0 ;;
    esac
    if [[ -n "${CLAUDECODE:-}" ]]; then printf 'claude'; fi
}

pick_providers() { # $1=request $2=role $3=tags → sets INVOKER, PROVIDERS
    local p independent="" named=""
    INVOKER=$(session_provider)
    [[ -n "$INVOKER" ]] || die "cannot tell which provider this session is, so cannot leave it out of its own review: set VAUCHI_AGENT to one of: $ALL_PROVIDERS"
    for p in $ALL_PROVIDERS; do
        if [[ "$p" != "$INVOKER" ]]; then independent="${independent:+$independent }$p"; fi
    done
    if [[ "$1" == "auto" ]]; then
        case " $3 " in
            *" high "*|*" workflow "*|*" doc "*) PROVIDERS=$independent ;;
            *) PROVIDERS=$(least_used "$2" "$independent") ;;
        esac
    else
        for p in ${1//,/ }; do
            case " $named " in
                *" $p "*) ;;
                *) named="${named:+$named }$p" ;;
            esac
        done
        PROVIDERS=$named
        for p in $PROVIDERS; do
            case " $ALL_PROVIDERS " in
                *" $p "*) ;;
                *) die "unknown provider '$p' (known: $ALL_PROVIDERS)" ;;
            esac
            if [[ "$p" == "$INVOKER" && -z "${AGENT_TEAM_ALLOW_SELF:-}" ]]; then
                die "'$p' is this session's own provider: it would be reviewing its own work. Name another, or set AGENT_TEAM_ALLOW_SELF=1 to accept that."
            fi
        done
    fi
    [[ -n "$PROVIDERS" ]] || die "no independent provider to run"
}

model_of() { # $1=provider → the model its run uses, with @<effort> when one is set, for the ledger
    local pinned="" cfg="" key="" found="" effort=""
    case "$1" in
        claude) pinned=${AGENT_TEAM_CLAUDE_MODEL:-opus}; effort=${AGENT_TEAM_CLAUDE_EFFORT:-} ;;
        codex) pinned=${AGENT_TEAM_CODEX_MODEL:-}; effort=${AGENT_TEAM_CODEX_EFFORT:-}
            cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"; key=model ;;
        kimi) pinned=${AGENT_TEAM_KIMI_MODEL:-}; effort=${AGENT_TEAM_KIMI_EFFORT:-}
            cfg="$HOME/.kimi-code/config.toml"; key=default_model ;;
    esac
    if [[ -z "$pinned" && -n "$cfg" && -f "$cfg" ]]; then
        found=$(sed -n "s/^$key *= *\"\\([^\"]*\\)\".*/\\1/p" "$cfg" | head -n 1)
    fi
    printf '%s' "${pinned:-${found:-default}}${effort:+@$effort}" | tr -d '| '
}

brief_text() { grep -v '^<!--' "$BRIEFS/$1.md"; }

# From a file, never `printf | head -c`: head exits at the cap and the
# writer's SIGPIPE aborts the script on exactly the large inputs. The last
# line goes because a byte cut can land inside a UTF-8 character.
head_bytes() { # $1=text $2=max bytes → whole lines within the cap
    local tmp
    tmp=$(mktemp)
    printf '%s' "$1" > "$tmp"
    head -c "$2" "$tmp" | sed '$d'
    rm -f "$tmp"
}

bound_payload() { # bounds PAYLOAD to MAX_BYTES → sets PAYLOAD_BYTES, TRUNCATED
    case "$MAX_BYTES" in
        ''|*[!0-9]*|0) die "AGENT_TEAM_MAX_BYTES must be a positive integer (got '$MAX_BYTES')" ;;
    esac
    case " $PROVIDERS " in
        *" kimi "*) if [[ "$MAX_BYTES" -gt "$ARGV_CEILING" ]]; then MAX_BYTES=$ARGV_CEILING; fi ;;
    esac
    PAYLOAD_BYTES=$(printf '%s' "$PAYLOAD" | wc -c | tr -d ' ')
    TRUNCATED=""
    if [[ "$PAYLOAD_BYTES" -gt "$MAX_BYTES" ]]; then
        PAYLOAD=$(head_bytes "$PAYLOAD" "$MAX_BYTES")
        TRUNCATED="yes"
        [[ -n "$PAYLOAD" ]] || die "AGENT_TEAM_MAX_BYTES=$MAX_BYTES is too small to hold one line."
    fi
}

guard_secrets() { # $1=everything a provider will be sent → sets SECRET_NOTE
    local n
    SECRET_NOTE=""
    n=$(grep -cE -e "$SECRET_RE" <<<"$1" || true)
    if [[ "$n" -eq 0 ]]; then return 0; fi
    if [[ -n "${AGENT_TEAM_SECRET_OK:-}" ]]; then
        SECRET_NOTE=" | secret-guard-off: $(printf '%s' "$AGENT_TEAM_SECRET_OK" | tr '|\n' '  ')"
        echo "  WARNING: $n credential-shaped line(s) sent on your word: $AGENT_TEAM_SECRET_OK"
        return 0
    fi
    die "$n line(s) look like a token or private key; nothing was sent to any provider. Remove them from the branch, or set AGENT_TEAM_SECRET_OK='<why this is not a secret>' (the reason goes in the ledger)."
}

GUARD=()
if command -v timeout >/dev/null 2>&1; then GUARD=(timeout "$TIMEOUT_SECS"); fi

# Every critic is started without a tool that writes: codex in its read-only
# sandbox, kimi with an agent file that lists read tools only (plain
# `kimi -p` wrote a file when asked, observed 2026-12-01), claude with a
# read-only tool list.
run_provider() { # $1=provider $2=answer file; reads BRIEF
    local model effort
    case "$1" in
        codex)
            model=${AGENT_TEAM_CODEX_MODEL:-}
            effort=${AGENT_TEAM_CODEX_EFFORT:-}
            if printf '%s' "$BRIEF" \
                | ${GUARD[@]+"${GUARD[@]}"} codex exec -s read-only ${model:+-m "$model"} \
                    ${effort:+-c "model_reasoning_effort=$effort"} -o "$2" - \
                >/dev/null 2>"$2.err"; then
                return 0
            fi
            cat "$2.err" >>"$2"
            return 1
            ;;
        kimi)
            model=${AGENT_TEAM_KIMI_MODEL:-}
            if [[ -n "${AGENT_TEAM_KIMI_EFFORT:-}" ]]; then
                export KIMI_MODEL_THINKING_EFFORT=$AGENT_TEAM_KIMI_EFFORT
            fi
            ${GUARD[@]+"${GUARD[@]}"} kimi --agent-file "$BRIEFS/kimi-critic.md" \
                ${model:+-m "$model"} -p "$BRIEF" >"$2" 2>&1
            ;;
        claude)
            effort=${AGENT_TEAM_CLAUDE_EFFORT:-}
            if printf '%s' "$BRIEF" \
                | ${GUARD[@]+"${GUARD[@]}"} claude -p --model "${AGENT_TEAM_CLAUDE_MODEL:-opus}" \
                    ${effort:+--effort "$effort"} \
                    --tools Read,Grep,Glob --no-session-persistence >"$2" 2>"$2.err"; then
                return 0
            fi
            cat "$2.err" >>"$2"
            return 1
            ;;
    esac
}

# A provider's output can carry its reasoning before the answer, and a line
# of reasoning that quotes a finding must not be counted as one.
answer_of() { # $1=raw output → what follows the last answer marker, or all of it
    awk '{ line[NR] = $0; t = $0; gsub(/^[^=A-Za-z0-9]+|[ \t`]+$/, "", t)
           if (t == "=== ANSWER ===") start = NR }
         END { for (i = start + 1; i <= NR; i++) print line[i] }' "$1"
}

count_findings() { # $1=answer file
    local n
    n=$(grep -cE '^[^A-Za-z0-9]*F[0-9]+ \[' "$1" || true)
    if [[ "$n" -gt 0 ]]; then
        printf '%s' "$n"
    elif grep -qE '^[^A-Za-z0-9]*NO FINDINGS[^A-Za-z0-9]*$' "$1"; then
        printf '0'
    else
        printf 'unparsed'
    fi
}

# Status labels alone miss an overwritten untracked file, and nothing in the
# work tree shows a hook planted under the git directory.
tree_state() { # $1=dir; empty for a document that lives outside a repository
    local gitdir
    git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || return 0
    gitdir=$(git -C "$1" rev-parse --absolute-git-dir)
    git -C "$1" rev-parse HEAD 2>/dev/null || true
    git -C "$1" status --porcelain
    git -C "$1" diff | cksum
    git -C "$1" diff --cached | cksum
    (cd "$1" && git ls-files --others --exclude-standard -z | xargs -0 cksum 2>/dev/null || true) | cksum
    # File contents, not a listing: `ls -la` shows the git directory's own
    # mtime, which git moves whenever it refreshes the index.
    find "$gitdir/hooks" -type f -exec cksum {} + 2>/dev/null | sort | cksum
    cksum < "$gitdir/config"
}

WORK=""
PIDS=""
cleanup() {
    local entry
    for entry in $PIDS; do kill "${entry%%:*}" 2>/dev/null || true; done
    if [[ -n "$WORK" ]]; then rm -rf "$WORK"; fi
}

run_critics() { # $1=role $2=directory the critics run in; reads BRIEF, PROVIDERS, TARGET
    local role="$1" cwd="$2" p entry pid before after n run_id failed=0 today
    case " $PROVIDERS " in
        *" kimi "*)
            if [[ "$(printf '%s' "$BRIEF" | wc -c | tr -d ' ')" -gt "$ARGV_MAX" ]]; then
                die "the prompt is over $ARGV_MAX bytes, more than kimi takes as one argument. Lower AGENT_TEAM_MAX_BYTES or name other providers."
            fi
            ;;
    esac
    for p in $PROVIDERS; do
        if ! command -v "$p" >/dev/null 2>&1; then
            echo "ERROR: '$p' not on PATH: install it or name the providers to use." >&2
            exit 1
        fi
    done
    WORK=$(mktemp -d)
    trap cleanup EXIT INT TERM
    today=$(date +%Y-%m-%d)
    run_id="r$(date +%y%m%d%H%M%S)$(printf '%05d' $(($$ % 100000)))"
    before=$(tree_state "$cwd")

    echo "=== agent-team $role: $TARGET ==="
    echo "  run: $run_id"
    echo "  session provider: $INVOKER    critics: $PROVIDERS"
    echo "  sent: ${PAYLOAD_BYTES} bytes$([[ -n "$TRUNCATED" ]] && printf ' (TRUNCATED to %s)' "$MAX_BYTES")"
    if [[ "$role" != "consult" ]]; then
        echo "  scope: committed changes only; the working tree is not judged"
    fi
    echo ""

    for p in $PROVIDERS; do
        ( cd "$cwd" && run_provider "$p" "$WORK/$p.out" ) &
        PIDS="$PIDS $!:$p"
    done
    for entry in $PIDS; do
        pid=${entry%%:*}; p=${entry##*:}
        echo "───── $p ($(model_of "$p")) ─────"
        if wait "$pid"; then
            answer_of "$WORK/$p.out" > "$WORK/$p.answer"
            cat "$WORK/$p.answer"
            n=$(count_findings "$WORK/$p.answer")
            if [[ "$n" == "unparsed" ]]; then
                echo "  WARNING: $p answered with neither findings nor NO FINDINGS; recorded as unparsed."
            fi
            printf -- '- %s | run | %s | %s | %s | %s | %s | findings=%s%s\n' \
                "$today" "$run_id" "$role" "$p" "$(model_of "$p")" "$TARGET" "$n" "$SECRET_NOTE" >>"$LEDGER/$run_id.md"
            if [[ -n "${AGENT_TEAM_OUT:-}" ]]; then
                mkdir -p "$AGENT_TEAM_OUT"
                cp "$WORK/$p.out" "$AGENT_TEAM_OUT/$run_id-$role-$p.md"
            fi
        else
            failed=1
            echo "  FAILED to run:"
            cat "$WORK/$p.out" 2>/dev/null || true
        fi
        echo ""
    done
    PIDS=""

    after=$(tree_state "$cwd")
    if [[ "$before" != "$after" ]]; then
        echo "ERROR: working tree changed during the run in $cwd. Critics are read-only; inspect \`git status\` before trusting anything above." >&2
        exit 1
    fi
    echo "Check each finding yourself, then record what it was worth:"
    echo "  just agent-team outcome $run_id <provider> F<n> <confirmed|refuted|duplicate|unactionable> [note]"
    exit "$failed"
}

cmd_critique() { # $1=role $2=repo_dir $3=provider request
    local role="$1" dir="$2" tags subjects
    require_ledger
    require_branch "$dir"
    tags=$(tier_of "$dir")
    TARGET="$(repo_name "$dir")@$BRANCH"
    pick_providers "$3" "$role" "$tags"
    PAYLOAD=$(git -C "$dir" diff origin/main...HEAD)
    bound_payload
    subjects=$(git -C "$dir" log origin/main..HEAD --reverse --format='- %s')
    if [[ "$(printf '%s' "$subjects" | wc -c | tr -d ' ')" -gt "$SUBJECTS_MAX" ]]; then
        subjects="$(head_bytes "$subjects" "$SUBJECTS_MAX")
(subjects cut at $SUBJECTS_MAX bytes)"
        echo "  WARNING: commit subjects cut at $SUBJECTS_MAX bytes."
    fi
    guard_secrets "$PAYLOAD
$subjects"
    BRIEF=$(brief_text "$role")
    if [[ "$role" == "redteam" ]]; then
        case " $tags " in
            *" workflow "*) BRIEF="$BRIEF

$(brief_text redteam-workflow)" ;;
        esac
    fi
    BRIEF="$BRIEF

Tier of this change: $tags

=== DIFF (git diff origin/main...HEAD) ===
$PAYLOAD
=== END DIFF ==="
    if [[ -n "$TRUNCATED" ]]; then
        BRIEF="$BRIEF

NOTE: the diff was truncated at ${MAX_BYTES} of ${PAYLOAD_BYTES} bytes. Say so
when a finding depends on the part you cannot see."
        echo "  WARNING: critics see only the first ${MAX_BYTES} of ${PAYLOAD_BYTES} bytes (TRUNCATED). Judge smaller branches."
    fi
    BRIEF="$BRIEF

Commit subjects, the author's own description. Read them after the diff:
$subjects"
    run_critics "$role" "$dir"
}

cmd_consult() { # $1=file $2=provider request
    local file="$1"
    [[ -f "$file" ]] || die "no such document: $file"
    require_ledger
    TARGET="doc:$(basename "$file")"
    pick_providers "$2" consult doc
    PAYLOAD=$(cat "$file")
    bound_payload
    guard_secrets "$PAYLOAD"
    BRIEF="$(brief_text consult)

=== DOCUMENT ($(basename "$file")) ===
$PAYLOAD
=== END DOCUMENT ==="
    if [[ -n "$TRUNCATED" ]]; then
        BRIEF="$BRIEF

NOTE: the document was truncated at ${MAX_BYTES} of ${PAYLOAD_BYTES} bytes."
        echo "  WARNING: critics see only the first ${MAX_BYTES} of ${PAYLOAD_BYTES} bytes (TRUNCATED)."
    fi
    run_critics consult "$(cd "$(dirname "$file")" && pwd)"
}

cmd_outcome() { # $1=run-id $2=provider $3=F<n> $4=result [note...]
    local run_id="$1" provider="$2" finding="$3" result="$4" note run_line role model count file
    shift 4
    note=$(printf '%s' "${*:--}" | tr '|\n' '  ')
    require_ledger
    [[ "$finding" =~ ^F[1-9][0-9]*$ ]] || die "finding must be F<n>, counted from F1 (got '$finding')"
    case "$result" in
        confirmed|refuted|duplicate|unactionable) ;;
        *) die "outcome must be confirmed, refuted, duplicate or unactionable (got '$result')" ;;
    esac
    case "$run_id" in
        r[0-9]*) ;;
        *) die "run id must be r<digits>, as a run prints it (got '$run_id')" ;;
    esac
    file="$LEDGER/$run_id.md"
    run_line=""
    if [[ -f "$file" ]]; then
        run_line=$(grep -F "| run | $run_id | " "$file" | grep -F " | $provider | " | tail -n 1 || true)
    fi
    [[ -n "$run_line" ]] || die "no run $run_id by $provider in the ledger: an outcome needs the run it judges."
    role=$(printf '%s' "$run_line" | awk -F' [|] ' '{print $4}')
    model=$(printf '%s' "$run_line" | awk -F' [|] ' '{print $6}')
    count=$(printf '%s' "$run_line" | sed -n 's/.*findings=\([0-9]*\).*/\1/p')
    if [[ -n "$count" && "${finding#F}" -gt "$count" ]]; then
        die "run $run_id by $provider had $count finding(s); there is no $finding."
    fi
    # Check and append are two steps; without this, two commands at once
    # both find no outcome and both write one.
    OUTCOME_LOCK="$file.$provider.$finding.lock"
    mkdir "$OUTCOME_LOCK" 2>/dev/null \
        || die "another outcome command is judging $finding of run $run_id by $provider (if none is running, remove $OUTCOME_LOCK)."
    trap 'rmdir "$OUTCOME_LOCK" 2>/dev/null || true' EXIT
    if grep -qF "| outcome | $run_id | $role | $provider | $model | $finding |" "$file"; then
        die "$finding of run $run_id by $provider already has an outcome."
    fi
    printf -- '- %s | outcome | %s | %s | %s | %s | %s | %s | %s\n' \
        "$(date +%Y-%m-%d)" "$run_id" "$role" "$provider" "$model" "$finding" "$result" "$note" >>"$file"
    echo "recorded: $run_id $role $provider $finding $result"
}

cmd_score() {
    require_ledger
    ledger_lines | awk -F' [|] ' '
        $2 == "run" {
            key = $4 " " $5 " " $6; seen[key] = 1; runs[key]++
            split($8, f, "="); if (f[2] ~ /^[0-9]+$/) findings[key] += f[2]
        }
        $2 == "outcome" {
            key = $4 " " $5 " " $6; seen[key] = 1; judged[key]++; got[key, $8]++
        }
        END {
            printf "%-8s %-7s %-24s %4s %8s %9s %7s %9s %12s %4s\n",
                "role", "critic", "model", "runs", "findings", "confirmed", "refuted", "duplicate", "unactionable", "open"
            for (key in seen) {
                split(key, k, " ")
                open = findings[key] - judged[key]; if (open < 0) open = 0
                printf "%-8s %-7s %-24s %4d %8d %9d %7d %9d %12d %4d\n", k[1], k[2], k[3],
                    runs[key], findings[key], got[key, "confirmed"], got[key, "refuted"],
                    got[key, "duplicate"], got[key, "unactionable"], open
            }
        }'
}

case "${1:-}" in
    tier)
        [[ $# -eq 2 ]] || usage
        require_branch "$2"
        tags=$(tier_of "$2")
        print_plan "$tags"
        ;;
    review|redteam)
        [[ $# -ge 2 && $# -le 3 ]] || usage
        cmd_critique "$1" "$2" "${3:-auto}"
        ;;
    consult)
        [[ $# -ge 2 && $# -le 3 ]] || usage
        cmd_consult "$2" "${3:-auto}"
        ;;
    outcome)
        [[ $# -ge 5 ]] || usage
        shift
        cmd_outcome "$@"
        ;;
    score)
        cmd_score
        ;;
    *) usage ;;
esac
