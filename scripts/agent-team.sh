#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# agent-team.sh — run a critic role on the providers that did not write the
# change, and keep score of what their findings were worth.
#
# Usage: agent-team.sh tier    <repo_dir>
#        agent-team.sh route   <repo_dir>
#        agent-team.sh review  <repo_dir> [auto|<provider>[,<provider>]]
#        agent-team.sh redteam <repo_dir> [auto|<provider>[,<provider>]]
#        agent-team.sh consult <file>     [auto|<provider>[,<provider>]]
#        agent-team.sh outcome <run-id> <provider> F<n> \
#                              <confirmed|refuted|duplicate|unactionable|accepted> [note...]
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
MODELS=${AGENT_TEAM_MODELS:-$BRIEFS/models.tsv}
ROUTE=${AGENT_TEAM_ROUTE:-auto}
JEV_URL=${AGENT_TEAM_JEV_URL:-https://api.typesafe.ai/v1/systemone}
# Pinned: the questions were checked against this version on held-out diffs.
JEV_MODEL=${AGENT_TEAM_JEV_MODEL:-jev-1.14.0}
# The key comes from TYPESAFE_API_KEY when it holds one, else from this file.
# The variable leaves the environment here, so no critic, and not curl,
# inherits it; the key reaches curl only through a header file.
JEV_KEY_FILE=${TYPESAFE_API_KEY_FILE:-$HOME/.config/typesafe/api-key}
unset JEV_KEY_ENV
JEV_KEY_ENV=${TYPESAFE_API_KEY:-}
JEV_KEY_ENV=${JEV_KEY_ENV//[$'\r\n']/}
unset TYPESAFE_API_KEY
jev_key_ready() { [[ -n "$JEV_KEY_ENV" || -r "$JEV_KEY_FILE" ]]; }
JEV_MAX_BYTES=80000
JEV_USD_PER_MTOK=0.042
LEVEL=""
LEVEL_VIA="paths"
LEVEL_WHY=""
SUBJECTS_MAX=4000

WORKFLOW_RE='(^|/)\.gitlab-ci\.yml$|(^|/)\.gitlab/|^ci/|(^|/)ci-templates/|(^|/)hooks/|(^|/)justfile$|\.just$|^\.claude/(agents|rules|skills|settings)|^\.codex/|^\.kimi-code/|^scripts/[^/]+\.sh$|^scripts/agent-team/'
MECHANICAL_RE='\.(md|txt)$|^locales/'
SECRET_RE='glpat-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{36,}|sk-[A-Za-z0-9]{32,}|xox[baprs]-[A-Za-z0-9-]{10,}|-----BEGIN ([A-Z]+ )?PRIVATE KEY-----'

die() { echo "ERROR: $*" >&2; exit 2; }

usage() {
    sed -n '9,16p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

# One file per run: sessions in other slots add runs in parallel, and two
# merge requests that append to one shared file conflict.
require_ledger() {
    [[ -d "$LEDGER" ]] || die "findings ledger directory not found: $LEDGER (set AGENT_TEAM_LEDGER)"
}

ledger_lines() { cat "$LEDGER"/r[0-9]*.txt 2>/dev/null | grep -v ' | tainted' || true; }

require_branch() { # $1=repo_dir → sets BRANCH
    git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repo: $1"
    BRANCH=$(git -C "$1" rev-parse --abbrev-ref HEAD)
    [[ "$BRANCH" != "main" ]] || die "on main: nothing to judge. Switch to a feature branch."
    git -C "$1" rev-parse --verify --quiet origin/main >/dev/null \
        || die "origin/main missing in $1: run \`just git fetch\` first."
}

# From the remote when there is one: the directory a checkout sits in is
# the user's choice, and the tier of relay code must not depend on it.
repo_name() {
    local url
    url=$(git -C "$1" remote get-url origin 2>/dev/null || true)
    url=${url%/}; url=${url%.git}
    if [[ -n "$url" ]]; then printf '%s' "${url##*[/:]}"; return 0; fi
    basename "$(git -C "$1" rev-parse --show-toplevel)"
}

target_of() { # $1=repo_dir; reads BRANCH → a ledger field, so no bar and no space
    printf '%s@%s' "$(repo_name "$1")" "$BRANCH" | tr '| ' '__'
}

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

# Level 0 needs no critic, 1 a cheap one, 2 one at the default setting,
# 3 every other provider at the strong setting. Paths set the floor.
level_from_tags() { # $1=tags
    case " $1 " in
        *" high "*|*" workflow "*|*" doc "*) printf '3' ;;
        *" standard "*) printf '2' ;;
        *) printf '0' ;;
    esac
}

# Jev answers seven yes/no questions about the diff; this function, not
# Jev, turns the answers into a level. A failed call is an error: it never
# stands in for an answer.
jev_rate() { # $1=repo_dir $2=diff → sets LEVEL, LEVEL_VIA, LEVEL_WHY, JEV_SHOWN
    local req resp hdr status answers decision tokens
    command -v jq >/dev/null 2>&1 || { echo "ERROR: rating with Jev needs jq." >&2; exit 1; }
    command -v curl >/dev/null 2>&1 || { echo "ERROR: rating with Jev needs curl." >&2; exit 1; }
    LEVEL_VIA="jev"
    if [[ "$(printf '%s' "$2" | wc -c | tr -d ' ')" -gt "$JEV_MAX_BYTES" ]]; then
        LEVEL=3
        LEVEL_WHY="diff over $JEV_MAX_BYTES bytes, too large to rate"
        JEV_SHOWN="not asked: $LEVEL_WHY"
        return 0
    fi
    req=$(mktemp); resp=$(mktemp); hdr=$(mktemp)
    printf '%s' "$2" > "$req.diff"
    jq -n --arg model "$JEV_MODEL" --arg repo "$(repo_name "$1")" \
        --arg paths "$(git -C "$1" diff --name-only origin/main...HEAD)" \
        --rawfile diff "$req.diff" --slurpfile q "$BRIEFS/questions-diff.json" \
        '{model: $model, questions: $q[0],
          state: {repository: $repo, changed_paths: ($paths | split("\n")), diff: $diff}}' > "$req"
    # In a header file, not an argument: arguments show in the process list.
    if [[ -n "$JEV_KEY_ENV" ]]; then
        printf 'Authorization: Bearer %s\n' "$JEV_KEY_ENV" > "$hdr"
    else
        printf 'Authorization: Bearer %s\n' "$(tr -d '\r\n' < "$JEV_KEY_FILE")" > "$hdr"
    fi
    status=$(curl -sS -o "$resp" -w '%{http_code}' --max-time 60 -H @"$hdr" \
        -H 'Content-Type: application/json' --data-binary @"$req" "$JEV_URL") || status="000"
    rm -f "$hdr" "$req" "$req.diff"
    if [[ "$status" != "200" ]]; then
        echo "ERROR: TypeSafe answered HTTP $status, so no level was decided. Its answer: $(head -c 300 "$resp")" >&2
        echo "       Run again, or set AGENT_TEAM_ROUTE=paths to let the changed paths decide." >&2
        rm -f "$resp"
        exit 1
    fi
    answers=$(jq -r --slurpfile q "$BRIEFS/questions-diff.json" \
        '. as $r | $q[0] | keys[] | "\(.) \($r.answers[.].noul // "missing")"' "$resp")
    tokens=$(jq -r '.usage.input_tokens // 0' "$resp")
    JEV_SHOWN="$(jq -r '.model // "unknown"' "$resp"): $(printf '%s' "$answers" | tr '\n' ' ' | sed 's/ \([0-9m]\)/=\1/g')
cost: $tokens input tokens (\$$(awk -v t="$tokens" -v r="$JEV_USD_PER_MTOK" 'BEGIN { printf "%.5f", t * r / 1000000 }'))"
    rm -f "$resp"
    decision=$(printf '%s\n' "$answers" | awk '
        $2 !~ /^[0-9.]+$/ { bad = bad " " $1; next }
        {
            band = ($2 >= 0.7) ? "yes" : (($2 > 0.3) ? "unsure" : "no")
            if ($1 ~ /^(secret_material|cryptography|weakens_check)$/) {
                if (band != "no") critical = critical " " $1 "=" band
            } else if ($1 ~ /^(outside_input|kept_state|concurrency)$/) {
                if (band == "yes") { yes++; why = why " " $1 "=yes" }
                if (band == "unsure") { unsure++; why = why " " $1 "=unsure" }
            }
        }
        END {
            if (bad != "") { print "bad" bad; exit }
            level = 1
            if (critical != "") level = 3
            else {
                if (yes >= 2) level = 3; else if (yes == 1) level = 2
                if (unsure > 0 && level < 3) level++
            }
            reasons = critical why
            print level (reasons == "" ? " no risk answer above 0.3" : reasons)
        }')
    case "$decision" in
        bad*)
            echo "ERROR: TypeSafe's answer lacks a number for:${decision#bad}. No level was decided." >&2
            exit 1
            ;;
    esac
    LEVEL=${decision%% *}
    LEVEL_WHY=${decision#* }
}

decide_level() { # $1=repo_dir $2=tags $3=diff → sets LEVEL, LEVEL_VIA, LEVEL_WHY
    LEVEL=$(level_from_tags "$2")
    LEVEL_VIA="paths"
    LEVEL_WHY="tier $2"
    JEV_SHOWN=""
    # Jev can only raise a level, and only `standard` has room above it.
    case " $2 " in
        *" standard "*) ;;
        *) return 0 ;;
    esac
    case "$ROUTE" in
        paths) return 0 ;;
        jev) jev_key_ready || die "AGENT_TEAM_ROUTE=jev but there is no TypeSafe key: TYPESAFE_API_KEY holds no key and no key file is readable at $JEV_KEY_FILE (set TYPESAFE_API_KEY, or TYPESAFE_API_KEY_FILE)." ;;
        auto) jev_key_ready || return 0 ;;
        *) die "AGENT_TEAM_ROUTE must be auto, jev or paths (got '$ROUTE')" ;;
    esac
    jev_rate "$1" "$3"
}

table_value() { # $1=provider $2=column → the model table's value at LEVEL; empty for "-" or no row
    [[ -n "$LEVEL" && -f "$MODELS" ]] || return 0
    awk -v l="$LEVEL" -v p="$1" -v c="$2" '$1 == l && $2 == p && $c != "-" { print $c; exit }' "$MODELS"
}

provider_setting() { # $1=provider $2=MODEL|EFFORT → the run's override, else the table's, else empty
    local var column=3
    var="AGENT_TEAM_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')_$2"
    if [[ -n "${!var:-}" ]]; then printf '%s' "${!var}"; return 0; fi
    if [[ "$2" == "EFFORT" ]]; then column=4; fi
    table_value "$1" "$column"
}

print_settings() { # $1=providers
    local p model effort
    for p in $1; do
        model=$(provider_setting "$p" MODEL); effort=$(provider_setting "$p" EFFORT)
        if [[ "$p" == "claude" && -z "$model" ]]; then model=opus; fi
        printf '%s: model=%s effort=%s\n' "$p" "${model:-cli-default}" "${effort:-cli-default}"
    done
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

pick_providers() { # $1=request $2=role; reads LEVEL → sets INVOKER, PROVIDERS
    local p independent="" named=""
    INVOKER=$(session_provider)
    [[ -n "$INVOKER" ]] || die "cannot tell which provider this session is, so cannot leave it out of its own review: set VAUCHI_AGENT to one of: $ALL_PROVIDERS"
    case " $ALL_PROVIDERS " in
        *" $INVOKER "*) ;;
        *) die "this session's provider reads as '$INVOKER', which is not one of: $ALL_PROVIDERS. A name that matches none would leave nobody out." ;;
    esac
    SELF_NOTE=""
    for p in $ALL_PROVIDERS; do
        if [[ "$p" != "$INVOKER" ]]; then independent="${independent:+$independent }$p"; fi
    done
    if [[ "$1" == "auto" ]]; then
        if [[ "$LEVEL" -ge 3 ]]; then
            PROVIDERS=$independent
        else
            PROVIDERS=$(least_used "$2" "$independent")
        fi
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
    case " $PROVIDERS " in
        *" $INVOKER "*) SELF_NOTE=" | self-review allowed" ;;
    esac
}

model_of() { # $1=provider → the model its run uses, with @<effort> when one is set, for the ledger
    local model effort cfg="" key="" found=""
    model=$(provider_setting "$1" MODEL)
    effort=$(provider_setting "$1" EFFORT)
    if [[ -z "$model" ]]; then
        case "$1" in
            claude) model=opus ;;
            codex) cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"; key=model ;;
            kimi) cfg="$HOME/.kimi-code/config.toml"; key=default_model ;;
        esac
        if [[ -n "$cfg" && -f "$cfg" ]]; then
            found=$(sed -n "s/^$key *= *\"\\([^\"]*\\)\".*/\\1/p" "$cfg" | head -n 1)
        fi
        model=${model:-${found:-default}}
    fi
    printf '%s' "$model${effort:+@$effort}" | tr -d '| '
}

brief_text() { grep -v '^<!--' "$BRIEFS/$1.brief"; }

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

timeout_label() { # AGENT_TEAM_TIMEOUT as written, with "s" when it is a bare number
    if [[ "$TIMEOUT_SECS" =~ ^[0-9]+$ ]]; then printf '%ss' "$TIMEOUT_SECS"; else printf '%s' "$TIMEOUT_SECS"; fi
}

timeout_seconds() { # AGENT_TEAM_TIMEOUT in whole seconds; empty when it is no whole number of s, m, h or d
    local n=${TIMEOUT_SECS%[smhd]}
    [[ "$n" =~ ^[0-9]+$ ]] || return 0
    case "${TIMEOUT_SECS:${#n}}" in
        ''|s) echo "$n" ;;
        m) echo $((n * 60)) ;;
        h) echo $((n * 3600)) ;;
        d) echo $((n * 86400)) ;;
    esac
}

# Only the guard stops a critic on time: GNU timeout then exits 124 and
# BusyBox's 143 (TERM). Either status from a critic that ended early is its
# own failure.
critic_timed_out() { # $1=exit status $2=seconds the critic ran
    local limit
    [[ ${#GUARD[@]} -gt 0 ]] || return 1
    [[ "$1" -eq 124 || "$1" -eq 143 ]] || return 1
    limit=$(timeout_seconds)
    [[ -n "$limit" && -n "$2" ]] || return 1
    (( $2 + 1 >= limit ))
}

# Every critic is started without a tool that writes: codex in its read-only
# sandbox, kimi with an agent file that lists read tools only (plain
# `kimi -p` wrote a file when asked, observed 2026-12-01), claude with a
# read-only tool list.
run_provider() { # $1=provider $2=answer file; reads BRIEF → the provider's exit status (124: timed out)
    local model effort rc
    case "$1" in
        codex)
            model=$(provider_setting codex MODEL)
            effort=$(provider_setting codex EFFORT)
            printf '%s' "$BRIEF" \
                | ${GUARD[@]+"${GUARD[@]}"} codex exec -s read-only ${ISOLATED_SNAPSHOT:+--skip-git-repo-check} \
                    ${model:+-m "$model"} \
                    ${effort:+-c "model_reasoning_effort=$effort"} -o "$2" - \
                >/dev/null 2>"$2.err" && return 0
            rc=$?
            cat "$2.err" >>"$2"
            return "$rc"
            ;;
        kimi)
            model=$(provider_setting kimi MODEL)
            effort=$(provider_setting kimi EFFORT)
            if [[ -n "$effort" ]]; then export KIMI_MODEL_THINKING_EFFORT=$effort; fi
            ${GUARD[@]+"${GUARD[@]}"} kimi --agent-file "$BRIEFS/kimi-critic.agent" \
                ${model:+-m "$model"} -p "$BRIEF" >"$2" 2>&1
            ;;
        claude)
            model=$(provider_setting claude MODEL)
            effort=$(provider_setting claude EFFORT)
            printf '%s' "$BRIEF" \
                | ${GUARD[@]+"${GUARD[@]}"} claude -p --model "${model:-opus}" \
                    ${effort:+--effort "$effort"} \
                    --tools Read,Grep,Glob --no-session-persistence >"$2" 2>"$2.err" && return 0
            rc=$?
            cat "$2.err" >>"$2"
            return "$rc"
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

has_marker() { # $1=raw output
    awk '{ t = $0; gsub(/^[^=A-Za-z0-9]+|[ \t`]+$/, "", t); if (t == "=== ANSWER ===") found = 1 }
         END { exit !found }' "$1"
}

finding_ids() { # $1=answer file → F1,F3 in the order of first use
    grep -oE '^[^A-Za-z0-9]*F[0-9]+ \[' "$1" | grep -oE 'F[0-9]+' | awk '!seen[$0]++' | tr '\n' ',' | sed 's/,$//'
}

# NO FINDINGS first: the red-team brief asks for the dropped attempts below
# that line, and those carry finding numbers too.
count_findings() { # $1=answer file
    local ids
    if grep -qE '^[^A-Za-z0-9]*NO FINDINGS[^A-Za-z0-9]*$' "$1"; then printf '0'; return 0; fi
    ids=$(finding_ids "$1" || true)
    if [[ -n "$ids" ]]; then
        printf '%s' "$ids" | awk -F, '{ printf "%d", NF }'
    else
        printf 'unparsed'
    fi
}

# Status labels alone miss an overwritten untracked file, and nothing in the
# work tree shows a hook planted under the git directory.
tree_state() { # $1=dir; empty for a document that lives outside a repository
    local gitdir
    git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || return 0
    # The common directory: a linked worktree's own git directory holds no
    # hooks and no config.
    gitdir=$(cd "$1" && cd "$(git rev-parse --git-common-dir)" && pwd)
    git -C "$1" rev-parse HEAD 2>/dev/null || true
    git -C "$1" status --porcelain
    git -C "$1" diff | cksum
    git -C "$1" diff --cached | cksum
    (cd "$1" && git ls-files --others --exclude-standard -z | xargs -0 cksum 2>/dev/null || true) | cksum
    # Each entry by itself, never the directory: its mtime moves whenever
    # git refreshes the index. `ls -l` shows a symlink's target, which a
    # checksum of regular files would miss.
    find "$gitdir/hooks" ! -type d -exec ls -l {} + 2>/dev/null | sort | cksum
    cat "$gitdir/config" "$gitdir/info/exclude" 2>/dev/null | cksum
}

WORK=""
ISOLATED_SNAPSHOT=""
LOCKFILE=""
LOCKDIR=""
PIDS=""
release_lock() {
    if [[ -n "$LOCKFILE" ]]; then rm -f "$LOCKFILE"; LOCKFILE=""; fi
    if [[ -n "$LOCKDIR" ]]; then rmdir "$LOCKDIR" 2>/dev/null || true; LOCKDIR=""; fi
}
cleanup() {
    local entry
    for entry in $PIDS; do
        # The wrapper subshell first: its children are the provider (and
        # `timeout`), which would otherwise outlive the run.
        if command -v pkill >/dev/null 2>&1; then pkill -P "${entry%%:*}" 2>/dev/null || true; fi
        kill "${entry%%:*}" 2>/dev/null || true
    done
    release_lock
    if [[ -n "$WORK" ]]; then
        chmod -R u+w "$WORK" 2>/dev/null || true
        rm -rf "$WORK"
    fi
}

run_critics() { # $1=role $2=directory the critics run in; reads BRIEF, PROVIDERS, TARGET
    local role="$1" cwd="$2" p entry pid before after n ids run_id failed=0 today rc started ended
    local gitdir="" run_cwd="$cwd"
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
    ISOLATED_SNAPSHOT=""
    LOCKFILE=""
    LOCKDIR=""
    trap cleanup EXIT INT TERM
    today=$(date +%Y-%m-%d)
    run_id="r$(date +%y%m%d%H%M%S)$(printf '%05d' $(($$ % 100000)))"
    before=$(tree_state "$cwd")
    if git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1; then
        gitdir=$(cd "$cwd" && cd "$(git rev-parse --git-common-dir)" && pwd)
    fi
    if [[ "$role" != "consult" && -n "$gitdir" ]]; then
        # Export committed HEAD into a per-provider read-only snapshot so
        # critics never see uncommitted working-tree files, cannot write to
        # their cwd, and cannot cross-contaminate sibling providers (review F7).
        ISOLATED_SNAPSHOT=1
        git -C "$cwd" archive -o "$WORK/head.tar" HEAD
        for p in $PROVIDERS; do
            mkdir -p "$WORK/tree-$p"
            tar -xf "$WORK/head.tar" -C "$WORK/tree-$p"
            chmod -R a-w "$WORK/tree-$p"
        done
        rm -f "$WORK/head.tar"
    fi
    if [[ -n "$gitdir" ]]; then
        # Per-run lockfile under a shared directory so overlapping critic runs
        # in the same repo/worktree never unlink each other's lock (review F3).
        LOCKDIR="$gitdir/agent-team-critic.locks"
        mkdir -p "$LOCKDIR"
        LOCKFILE="$LOCKDIR/$run_id.lock"
        printf 'pid=%s\nrun=%s\nrole=%s\nrepo=%s\n' "$$" "$run_id" "$role" "$cwd" > "$LOCKFILE"
    fi

    echo "=== agent-team $role: $TARGET ==="
    echo "  run: $run_id"
    echo "  level: $LEVEL (via $LEVEL_VIA: $LEVEL_WHY)"
    if [[ ${#GUARD[@]} -eq 0 ]]; then
        echo "  WARNING: no \`timeout\` on PATH, so the critics run with no time limit."
    fi
    echo "  session provider: $INVOKER    critics: $PROVIDERS"
    echo "  sent: ${PAYLOAD_BYTES} bytes$([[ -n "$TRUNCATED" ]] && printf ' (TRUNCATED to %s)' "$MAX_BYTES")"
    if [[ "$role" != "consult" ]]; then
        echo "  scope: committed changes only; the working tree is not judged"
    fi
    echo ""

    started=$(date +%s)
    for p in $PROVIDERS; do
        run_cwd="$cwd"
        if [[ -n "$ISOLATED_SNAPSHOT" ]]; then run_cwd="$WORK/tree-$p"; fi
        # The end time is written by the critic's own subshell: waiting in
        # turn would count a critic that ended early up to the slowest one.
        ( trap 'date +%s > "$WORK/$p.end"' EXIT; cd "$run_cwd" && run_provider "$p" "$WORK/$p.out" ) &
        PIDS="$PIDS $!:$p"
    done
    for entry in $PIDS; do
        pid=${entry%%:*}; p=${entry##*:}
        echo "───── $p ($(model_of "$p")) ─────"
        if wait "$pid"; then
            answer_of "$WORK/$p.out" > "$WORK/$p.answer"
            cat "$WORK/$p.answer"
            if ! has_marker "$WORK/$p.out"; then
                echo "  WARNING: $p gave no answer marker line; findings are counted over its whole output."
            fi
            n=$(count_findings "$WORK/$p.answer")
            ids=$(finding_ids "$WORK/$p.answer" || true)
            if [[ "$n" == "0" || "$n" == "unparsed" ]]; then ids=""; fi
            if [[ "$n" == "unparsed" ]]; then
                echo "  WARNING: $p answered with neither findings nor NO FINDINGS; recorded as unparsed."
            fi
            printf -- '- %s | run | %s | %s | %s | %s | %s | findings=%s%s%s\n' \
                "$today" "$run_id" "$role" "$p" "$(model_of "$p")" "$TARGET" "$n" "${ids:+ | ids=$ids}" \
                "$SECRET_NOTE$LEVEL_NOTE$SELF_NOTE" >>"$WORK/ledger.lines"
            if [[ -n "${AGENT_TEAM_OUT:-}" ]]; then
                mkdir -p "$AGENT_TEAM_OUT"
                cp "$WORK/$p.out" "$AGENT_TEAM_OUT/$run_id-$role-$p.md"
            fi
        else
            rc=$?
            failed=1
            ended=$(cat "$WORK/$p.end" 2>/dev/null || true)
            if critic_timed_out "$rc" "${ended:+$((ended - started))}"; then
                echo "  TIMED OUT after $(timeout_label) (rerun at a lower effort or raise AGENT_TEAM_TIMEOUT):"
            else
                echo "  FAILED to run (exit $rc):"
            fi
            cat "$WORK/$p.out" 2>/dev/null || true
        fi
        echo ""
    done
    PIDS=""
    release_lock

    after=$(tree_state "$cwd")
    if [[ "$before" != "$after" ]]; then
        # Kept for the record, left out of every count.
        if [[ -s "$WORK/ledger.lines" ]]; then
            sed 's/$/ | tainted: working tree changed during the run/' "$WORK/ledger.lines" >>"$LEDGER/$run_id.txt"
        fi
        echo "ERROR: working tree changed during the run in $cwd. Critics are read-only; inspect \`git status\` before trusting anything above." >&2
        exit 1
    fi
    if [[ -s "$WORK/ledger.lines" ]]; then cat "$WORK/ledger.lines" >>"$LEDGER/$run_id.txt"; fi
    echo "Check each finding yourself, then record what it was worth:"
    echo "  just agent-team outcome $run_id <provider> F<n> <confirmed|refuted|duplicate|unactionable|accepted> [note]"
    exit "$failed"
}

cmd_critique() { # $1=role $2=repo_dir $3=provider request
    local role="$1" dir="$2" tags subjects
    require_ledger
    require_branch "$dir"
    tags=$(tier_of "$dir")
    TARGET=$(target_of "$dir")
    PAYLOAD=$(git -C "$dir" diff origin/main...HEAD)
    subjects=$(git -C "$dir" log origin/main..HEAD --reverse --format='- %s')
    # Before anything leaves, TypeSafe included, and on the whole diff.
    guard_secrets "$PAYLOAD
$subjects"
    decide_level "$dir" "$tags" "$PAYLOAD"
    LEVEL_NOTE=""
    if [[ "$LEVEL_VIA" == "jev" ]]; then LEVEL_NOTE=" | level=$LEVEL via jev: $LEVEL_WHY"; fi
    pick_providers "$3" "$role"
    bound_payload
    if [[ "$(printf '%s' "$subjects" | wc -c | tr -d ' ')" -gt "$SUBJECTS_MAX" ]]; then
        subjects="$(head_bytes "$subjects" "$SUBJECTS_MAX")
(subjects cut at $SUBJECTS_MAX bytes)"
        echo "  WARNING: commit subjects cut at $SUBJECTS_MAX bytes."
    fi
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
    PAYLOAD=$(cat "$file")
    guard_secrets "$PAYLOAD"
    LEVEL=3
    LEVEL_WHY="a plan before code"
    LEVEL_NOTE=""
    pick_providers "$2" consult
    bound_payload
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

cmd_route() { # $1=repo_dir
    local dir="$1" tags diff critics="one"
    require_branch "$dir"
    tags=$(tier_of "$dir")
    diff=$(git -C "$dir" diff origin/main...HEAD)
    guard_secrets "$diff
$(git -C "$dir" log origin/main..HEAD --format='%s')"
    decide_level "$dir" "$tags" "$diff"
    if [[ "$LEVEL" -ge 3 ]]; then critics="all"; fi
    if [[ "$LEVEL" -eq 0 ]]; then critics="none"; fi
    printf 'tier: %s\nlevel: %s\nvia: %s\nwhy: %s\n' "$tags" "$LEVEL" "$LEVEL_VIA" "$LEVEL_WHY"
    if [[ -n "$JEV_SHOWN" ]]; then printf 'jev: %s\n' "$JEV_SHOWN"; fi
    printf 'critics: %s\n' "$critics"
    if [[ "$LEVEL" -gt 0 ]]; then print_settings "$ALL_PROVIDERS"; fi
}

cmd_outcome() { # $1=run-id $2=provider $3=F<n> $4=result [note...]
    local run_id="$1" provider="$2" finding="$3" result="$4" note run_line role model count ids file
    shift 4
    note=$(printf '%s' "${*:--}" | tr '|\n' '  ')
    require_ledger
    [[ "$finding" =~ ^F[1-9][0-9]*$ ]] || die "finding must be F<n>, counted from F1 (got '$finding')"
    case "$result" in
        confirmed|refuted|duplicate|unactionable|accepted) ;;
        *) die "outcome must be confirmed, refuted, duplicate, unactionable or accepted (got '$result')" ;;
    esac
    case "$run_id" in
        r[0-9]*) ;;
        *) die "run id must be r<digits>, as a run prints it (got '$run_id')" ;;
    esac
    file="$LEDGER/$run_id.txt"
    run_line=""
    if [[ -f "$file" ]]; then
        run_line=$(grep -F "| run | $run_id | " "$file" | grep -F " | $provider | " | tail -n 1 || true)
    fi
    [[ -n "$run_line" ]] || die "no run $run_id by $provider in the ledger: an outcome needs the run it judges."
    role=$(printf '%s' "$run_line" | awk -F' [|] ' '{print $4}')
    model=$(printf '%s' "$run_line" | awk -F' [|] ' '{print $6}')
    count=$(printf '%s' "$run_line" | sed -n 's/.*findings=\([0-9]*\).*/\1/p')
    ids=$(printf '%s' "$run_line" | sed -n 's/.* | ids=\([F0-9,]*\).*/\1/p')
    if [[ -n "$ids" ]]; then
        case ",$ids," in
            *",$finding,"*) ;;
            *) die "run $run_id by $provider has findings $ids; there is no $finding." ;;
        esac
    elif [[ -n "$count" && "${finding#F}" -gt "$count" ]]; then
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
            printf "%-8s %-7s %-24s %4s %8s %9s %7s %9s %12s %8s %4s\n",
                "role", "critic", "model", "runs", "findings", "confirmed", "refuted", "duplicate", "unactionable", "accepted", "open"
            for (key in seen) {
                split(key, k, " ")
                open = findings[key] - judged[key]; if (open < 0) open = 0
                printf "%-8s %-7s %-24s %4d %8d %9d %7d %9d %12d %8d %4d\n", k[1], k[2], k[3],
                    runs[key], findings[key], got[key, "confirmed"], got[key, "refuted"],
                    got[key, "duplicate"], got[key, "unactionable"], got[key, "accepted"], open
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
    route)
        [[ $# -eq 2 ]] || usage
        cmd_route "$2"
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
