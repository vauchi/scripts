#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Sentinel suite for agent-team.sh. Stubs `claude`/`codex`/`kimi` on PATH so
# the contract is exercised without spending a provider call.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$SCRIPT_DIR/agent-team.sh"
WORK="/tmp/agent-team.test.$$"
trap 'rm -rf "$WORK"' EXIT
# The script reads each provider's configured model from its home config;
# a home of our own keeps the suite independent of the host's.
mkdir -p "$WORK/home/.codex"
export HOME="$WORK/home"
unset CODEX_HOME
# The script works out which provider the calling session is from its
# environment; the suite states it, so a host that runs it inside an agent
# session and a CI runner that does not see the same thing.
unset CLAUDECODE VAUCHI_SESSION_ID
export VAUCHI_AGENT=claude
# No model table and no TypeSafe key unless a case names them: providers
# keep their CLI defaults and paths alone decide the level.
export AGENT_TEAM_MODELS="$WORK/no-table.tsv"
unset AGENT_TEAM_ROUTE TYPESAFE_API_KEY_FILE TYPESAFE_API_KEY AGENT_TEAM_TIMEOUT
printf 'model = "stub-codex-model"\n' > "$HOME/.codex/config.toml"

pass=0
fail=0
assert_eq() {
    name="$1"; want="$2"; got="$3"
    if [ "$want" = "$got" ]; then
        pass=$((pass + 1)); printf '  PASS %s\n' "$name"
    else
        fail=$((fail + 1))
        printf '  FAIL %s\n    want: %s\n    got:  %s\n' "$name" "$want" "$got" >&2
    fi
}
has() { if printf '%s' "$1" | grep -qF -- "$2"; then echo 1; else echo 0; fi; }
file_has() { if grep -qF -- "$2" "$1" 2>/dev/null; then echo 1; else echo 0; fi; }
runs_counted() { ledger | grep -v 'tainted' | grep -cE "\| run \| r[0-9]+ \| $1 \|${2:+ $2 \|}"; }
runs() { ledger | grep -cE "\| run \| r[0-9]+ \| $1 \|${2:+ $2 \|}"; }
line_of() { grep -nF -- "$2" "$1" 2>/dev/null | head -n 1 | cut -d: -f1; }

# --- throwaway repos: origin/main plus a branch touching the given paths ---
new_repo() { # $1=dir name, then paths to change on the branch
    repo="$WORK/$1"; shift
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email t@example.com
    git -C "$repo" config user.name Test
    git -C "$repo" config commit.gpgsign false
    printf 'base\n' > "$repo/base.txt"
    git -C "$repo" add base.txt
    git -C "$repo" commit -q -m "chore: base"
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" checkout -q -b issue/1
    for p in "$@"; do
        mkdir -p "$repo/$(dirname "$p")"
        printf 'changed-line-of %s\n' "$p" > "$repo/$p"
        git -C "$repo" add "$p"
    done
    git -C "$repo" commit -q -m "feat: the-author-subject"
}

# --- stub providers: record argv and the prompt, emit a canned answer -------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/codex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/codex.args"
[ -n "\${TYPESAFE_API_KEY+x}" ] && printf 'seen\n' > "$WORK/codex.saw_key"
pwd > "$WORK/codex.cwd"
outfile=""; prev=""
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then outfile="\$a"; fi
    prev="\$a"
done
cat > "$WORK/codex.prompt"
[ -f "$WORK/codex.fail" ] && { echo "codex exploded" >&2; exit 1; }
[ -f "$WORK/codex.exit" ] && { echo "codex stopped" >&2; exit "\$(cat "$WORK/codex.exit")"; }
cat "$WORK/codex.answer" > "\$outfile"
EOF
cat > "$WORK/bin/kimi" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/kimi.args"
[ -n "\${TYPESAFE_API_KEY+x}" ] && printf 'seen\n' > "$WORK/kimi.saw_key"
pwd > "$WORK/kimi.cwd"
ls -ld . | awk '{print \$1}' > "$WORK/kimi.cwd_mode"
[ -f "uncommitted-secret.txt" ] && printf 'leaked\n' > "$WORK/kimi.saw_uncommitted"
[ -f "$WORK/kimi.probe_write" ] && { ( touch "./write-probe" 2>/dev/null && printf 'writable\n' > "$WORK/kimi.cwd_writable" ) || true; }
for a in "\$@"; do last="\$a"; done
printf '%s' "\$last" > "$WORK/kimi.prompt"
printf '%s' "\${KIMI_MODEL_THINKING_EFFORT:-unset}" > "$WORK/kimi.effort"
[ -f "$WORK/kimi.touch" ] && printf 'x\n' > "\$(cat "$WORK/kimi.touch")"
[ -f "$WORK/kimi.link" ] && ln -s /bin/sh "\$(cat "$WORK/kimi.link")"
[ -f "$WORK/kimi.sleep" ] && { echo \$\$ > "$WORK/kimi.pid"; sleep 30; }
cat "$WORK/kimi.answer"
EOF
cat > "$WORK/bin/claude" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/claude.args"
[ -n "\${TYPESAFE_API_KEY+x}" ] && printf 'seen\n' > "$WORK/claude.saw_key"
cat > "$WORK/claude.prompt"
[ -f "$WORK/claude.exit" ] && { echo "claude stopped" >&2; exit "\$(cat "$WORK/claude.exit")"; }
[ -f "$WORK/claude.sleep" ] && exec sleep 30
cat "$WORK/claude.answer"
EOF
chmod +x "$WORK/bin/codex" "$WORK/bin/kimi" "$WORK/bin/claude"
answers() {
    printf 'INTENT: adds a line\nF1 [a.rs:1] codex finding one\nF2 [a.rs:2] codex finding two\n' > "$WORK/codex.answer"
    printf '• F1 [a.rs:1] kimi finding one\n' > "$WORK/kimi.answer"
    printf 'NO FINDINGS\n' > "$WORK/claude.answer"
}
answers

LEDGER="$WORK/ledger"
ledger() { cat "$LEDGER"/r[0-9]*.txt 2>/dev/null; }
reset() {
    rm -rf "$LEDGER"; mkdir -p "$LEDGER"
    rm -f "$WORK"/*.args "$WORK"/*.prompt "$WORK/codex.fail" "$WORK/codex.exit" "$WORK/claude.exit" "$WORK/claude.sleep" "$WORK"/*.saw_key "$WORK/kimi.touch" "$WORK/kimi.link" "$WORK/kimi.sleep" "$WORK/kimi.pid"
    answers
}
run() {
    out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" "$@" 2>&1)"; rc=$?
}

new_repo docs-only README.md notes/guide.md
new_repo plain src/lib.rs
new_repo relay src/handler.rs
new_repo hooky hooks/pre-push src/lib.rs
new_repo both vauchi-core/src/exchange/session.rs .gitlab-ci.yml
new_repo rules .claude/rules/tdd.md

echo "--- tier ---"
reset
run tier "$WORK/docs-only"
assert_eq "docs only: mechanical" "1" "$(has "$out" 'tier: mechanical')"
assert_eq "docs only: mechanical-edit executes" "1" "$(has "$out" 'executor: mechanical-edit')"
assert_eq "docs only: no critics" "1" "$(has "$out" 'critics: none')"

run tier "$WORK/plain"
assert_eq "ordinary source: standard" "1" "$(has "$out" 'tier: standard')"
assert_eq "ordinary source: executor agent" "1" "$(has "$out" 'executor: executor')"
assert_eq "ordinary source: review before MR" "1" "$(has "$out" 'before-mr: review')"
assert_eq "ordinary source: one critic" "1" "$(has "$out" 'critics: one')"

# Every path VGT12 calls a protocol path must rate high here, or a protocol
# change could be handed to the cheaper executor.
for p in crypto/kdf.rs exchange/session.rs network/mailbox.rs backup/export.rs \
    recovery/claim.rs sync/delta.rs notice/publish.rs identity/succession.rs \
    storage/connection.rs; do
    slug=$(printf '%s' "$p" | tr '/.' '--')
    new_repo "core-$slug" "vauchi-core/src/$p"
    run tier "$WORK/core-$slug"
    assert_eq "vauchi-core/src/$p: high" "1" "$(has "$out" 'tier: high')"
done
new_repo core-verif vauchi-core/verification/model.spthy
run tier "$WORK/core-verif"
assert_eq "verification model: high" "1" "$(has "$out" 'tier: high')"
new_repo core-proto vauchi-protocol/src/lib.rs
run tier "$WORK/core-proto"
assert_eq "vauchi-protocol: high" "1" "$(has "$out" 'tier: high')"
assert_eq "high: the session writes" "1" "$(has "$out" 'executor: session')"
assert_eq "high: consult before code" "1" "$(has "$out" 'before-code: consult')"
assert_eq "high: review and red team before MR" "1" "$(has "$out" 'before-mr: review redteam')"
assert_eq "high: all independent critics" "1" "$(has "$out" 'critics: all')"

run tier "$WORK/relay"
assert_eq "relay src/: high" "1" "$(has "$out" 'tier: high')"
run tier "$WORK/hooky"
assert_eq "a hook: workflow" "1" "$(has "$out" 'tier: workflow')"
assert_eq "workflow: red team before MR" "1" "$(has "$out" 'before-mr: review redteam')"
run tier "$WORK/both"
assert_eq "protocol path and CI file: both tiers" "1" "$(has "$out" 'tier: high workflow')"
new_repo ci-template ci-templates/reuse.yml
run tier "$WORK/ci-template"
assert_eq "an included CI template: workflow" "1" "$(has "$out" 'tier: workflow')"
new_repo ci-dotdir .gitlab/ci/lint.yml
run tier "$WORK/ci-dotdir"
assert_eq "a CI file under .gitlab/: workflow" "1" "$(has "$out" 'tier: workflow')"
run tier "$WORK/rules"
assert_eq "an agent rule in Markdown: workflow, not mechanical" "1" "$(has "$out" 'tier: workflow')"

echo "--- review ---"
reset
run review "$WORK/both"
assert_eq "high tier from a Claude session: exit 0" "0" "$rc"
assert_eq "codex ran" "1" "$(has "$out" 'codex finding one')"
assert_eq "kimi ran" "1" "$(has "$out" 'kimi finding one')"
assert_eq "the session's own provider did not run" "0" "$([ -f "$WORK/claude.args" ] && echo 1 || echo 0)"
assert_eq "diff reached the critic" "1" "$(file_has "$WORK/codex.prompt" '+changed-line-of vauchi-core/src/exchange/session.rs')"
assert_eq "brief asks for intent from the diff" "1" "$(file_has "$WORK/codex.prompt" 'INTENT:')"
assert_eq "brief asks for a refuting observation" "1" "$(file_has "$WORK/kimi.prompt" 'Refute:')"
assert_eq "brief asks for the answer marker" "1" "$(file_has "$WORK/kimi.prompt" '=== ANSWER ===')"
diff_line=$(line_of "$WORK/codex.prompt" '+changed-line-of')
subject_line=$(line_of "$WORK/codex.prompt" 'the-author-subject')
assert_eq "the author's description comes after the diff" "1" \
    "$([ -n "$diff_line" ] && [ -n "$subject_line" ] && [ "$diff_line" -lt "$subject_line" ] && echo 1 || echo 0)"
assert_eq "codex runs in a read-only sandbox" "1" "$(file_has "$WORK/codex.args" '-s read-only')"
assert_eq "kimi runs with the read-only agent file" "1" "$(file_has "$WORK/kimi.args" 'kimi-critic.agent')"
assert_eq "ledger: codex run with its finding count" "1" \
    "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| codex \| [^|]+ \| both@issue/1 \| findings=2( \||$)')"
assert_eq "ledger: kimi finding counted behind its bullet" "1" \
    "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| kimi \| [^|]+ \| both@issue/1 \| findings=1( \||$)')"
assert_eq "ledger: codex model read from its config" "1" "$(ledger | grep -c '| codex | stub-codex-model |')"
assert_eq "ledger: no config, model recorded as default" "1" "$(ledger | grep -c '| kimi | default |')"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_KIMI_MODEL=pinned-kimi "$SCRIPT" review "$WORK/both" kimi 2>&1)"; rc=$?
assert_eq "a pinned model is passed to the CLI" "1" "$(file_has "$WORK/kimi.args" '-m pinned-kimi')"
assert_eq "a pinned model is recorded" "1" "$(ledger | grep -c '| kimi | pinned-kimi |')"
assert_eq "no effort named: kimi keeps its configured effort" "unset" "$(cat "$WORK/kimi.effort")"
reset
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_KIMI_EFFORT=low AGENT_TEAM_CODEX_EFFORT=medium "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "an effort for kimi reaches its call" "low" "$(cat "$WORK/kimi.effort")"
assert_eq "an effort for codex reaches its call" "1" "$(file_has "$WORK/codex.args" 'model_reasoning_effort=medium')"
assert_eq "the effort is recorded beside the model" "1" "$(ledger | grep -c '| codex | stub-codex-model@medium |')"

reset
run review "$WORK/plain"
assert_eq "standard tier: one critic only" "1" "$(runs review)"
assert_eq "standard tier: first in order with an empty ledger" "1" "$(runs review codex)"
run review "$WORK/plain"
assert_eq "standard tier: the provider with fewer runs goes next" "1" "$(runs review kimi)"

reset
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=codex "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "from a Codex session: exit 0" "0" "$rc"
assert_eq "from a Codex session: claude reviews" "1" "$(runs review claude)"
assert_eq "from a Codex session: codex does not" "0" "$(runs review codex)"
assert_eq "claude gets read tools only" "1" "$(file_has "$WORK/claude.args" '--tools Read,Grep,Glob')"
assert_eq "claude: NO FINDINGS counts as zero" "1" "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| claude \| [^|]+ \| both@issue/1 \| findings=0( \||$)')"

reset
run review "$WORK/both" claude
assert_eq "naming the session's own provider: refused" "2" "$rc"
assert_eq "refusal names the reason" "1" "$(has "$out" 'reviewing its own work')"
assert_eq "refused: nothing called" "0" "$([ -f "$WORK/claude.args" ] && echo 1 || echo 0)"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_ALLOW_SELF=1 "$SCRIPT" review "$WORK/both" claude 2>&1)"; rc=$?
assert_eq "self-review when explicitly allowed: exit 0" "0" "$rc"

reset
printf 'It all looks fine to me.\n' > "$WORK/kimi.answer"
run review "$WORK/both" kimi
assert_eq "answer in no known shape: recorded as unparsed" "1" "$(ledger | grep -cE 'findings=unparsed( \||$)')"
assert_eq "answer in no known shape: says so" "1" "$(has "$out" 'neither findings nor NO FINDINGS')"

reset
: > "$WORK/codex.fail"
run review "$WORK/both"
assert_eq "one critic fails to run: exit 1" "1" "$rc"
assert_eq "the other critic's answer is still shown" "1" "$(has "$out" 'kimi finding one')"
assert_eq "the failure is shown" "1" "$(has "$out" 'codex exploded')"
assert_eq "a failed run is not in the ledger" "0" "$(runs review codex)"
assert_eq "a failed run names its exit status" "1" "$(has "$out" 'FAILED to run (exit 1)')"

# Exit 124 alone is not a timeout: a critic that exits 124 at once failed,
# for codex and for claude alike, and the status is shown.
reset
printf '124' > "$WORK/codex.exit"
run review "$WORK/both"
assert_eq "codex exits 124 at once: exit 1" "1" "$rc"
assert_eq "codex exits 124 at once: reported as failed with its status" "1" "$(has "$out" 'FAILED to run (exit 124)')"
assert_eq "codex exits 124 at once: not reported as timed out" "0" "$(has "$out" 'TIMED OUT')"
reset
printf '124' > "$WORK/claude.exit"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=codex "$SCRIPT" review "$WORK/both" claude 2>&1)"; rc=$?
assert_eq "claude exits 124 at once: exit 1" "1" "$rc"
assert_eq "claude exits 124 at once: reported as failed with its status" "1" "$(has "$out" 'FAILED to run (exit 124)')"
assert_eq "claude exits 124 at once: not reported as timed out" "0" "$(has "$out" 'TIMED OUT')"
assert_eq "claude exits 124 at once: its error output is shown" "1" "$(has "$out" 'claude stopped')"
# A critic the guard stops after the configured time is reported as timed
# out, with the limit as the caller wrote it.
if command -v timeout >/dev/null 2>&1; then
    reset
    : > "$WORK/claude.sleep"
    out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=codex AGENT_TEAM_TIMEOUT=2s "$SCRIPT" review "$WORK/both" claude 2>&1)"; rc=$?
    assert_eq "claude stopped by the guard: exit 1" "1" "$rc"
    assert_eq "claude stopped by the guard: reported as timed out" "1" "$(has "$out" 'TIMED OUT after 2s ')"
    assert_eq "claude stopped by the guard: not reported as failed" "0" "$(has "$out" 'FAILED to run')"
else
    printf '  SKIP guard timeout cases: no timeout command on PATH\n'
fi
reset
printf '1' > "$WORK/claude.exit"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=codex "$SCRIPT" review "$WORK/both" claude 2>&1)"; rc=$?
assert_eq "claude fails: reported as failed with its status" "1" "$(has "$out" 'FAILED to run (exit 1)')"
assert_eq "claude fails: not reported as timed out" "0" "$(has "$out" 'TIMED OUT')"

reset
out="$(PATH="$WORK/bin:/usr/bin:/bin" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_PROVIDERS_ALL="codex kimi absent-cli claude" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "a provider CLI missing: exit 1" "1" "$rc"
assert_eq "a provider CLI missing: nothing called" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"

reset
run review "$WORK/both" bogus
assert_eq "unknown provider: exit 2" "2" "$rc"

reset
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$WORK/absent" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "no ledger directory: exit 2" "2" "$rc"
assert_eq "no ledger directory: nothing called" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"

echo "--- working tree guard ---"
reset
printf '%s' "$WORK/both/planted.txt" > "$WORK/kimi.touch"
run review "$WORK/both" kimi
assert_eq "a critic that writes to the tree: exit 1" "1" "$rc"
assert_eq "a critic that writes to the tree: named" "1" "$(has "$out" 'working tree changed during the run')"
rm -f "$WORK/both/planted.txt"
reset
printf '%s' "$WORK/both/.git/hooks/pre-push" > "$WORK/kimi.touch"
run review "$WORK/both" kimi
assert_eq "a critic that plants a git hook: exit 1" "1" "$rc"
rm -f "$WORK/both/.git/hooks/pre-push"
reset
printf 'before\n' > "$WORK/both/scratch-notes.txt"
printf '%s' "$WORK/both/scratch-notes.txt" > "$WORK/kimi.touch"
run review "$WORK/both" kimi
assert_eq "a critic that overwrites an untracked file: exit 1" "1" "$rc"
rm -f "$WORK/both/scratch-notes.txt"

echo "--- credential guard ---"
# Built from two halves so this file's own diff holds no token-shaped line.
token="glp""at-AAAAAAAAAAAAAAAAAAAAAAAA"
new_repo leaky src/config.rs
printf 'const T: &str = "%s";\n' "$token" >> "$WORK/leaky/src/config.rs"
git -C "$WORK/leaky" commit -q -am "feat: add config"
reset
run review "$WORK/leaky"
assert_eq "token-shaped line in the diff: refused" "2" "$rc"
assert_eq "token-shaped line: nothing sent" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"
assert_eq "token-shaped line: the token is not echoed" "0" "$(has "$out" "$token")"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_SECRET_OK="test vector" "$SCRIPT" review "$WORK/leaky" 2>&1)"; rc=$?
assert_eq "with a stated reason: runs" "0" "$rc"
assert_eq "with a stated reason: the ledger keeps it" "1" "$(ledger | grep -c 'secret-guard-off: test vector')"

echo "--- which provider is the session ---"
reset
out="$(env -u VAUCHI_AGENT PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "session provider unknown: refused" "2" "$rc"
assert_eq "session provider unknown: says what to set" "1" "$(has "$out" 'VAUCHI_AGENT')"
assert_eq "session provider unknown: nothing called" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"
out="$(env -u VAUCHI_AGENT VAUCHI_SESSION_ID=codex-0123abcd PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "a session the codex harness started: codex is left out" "0" "$(runs review codex)"
assert_eq "a session the codex harness started: claude reviews" "1" "$(runs review claude)"
reset
out="$(env -u VAUCHI_AGENT VAUCHI_SESSION_ID=kimi-0123abcd CLAUDECODE=1 PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "kimi started from inside a claude session: kimi is left out" "0" "$(runs review kimi)"
reset
out="$(env -u VAUCHI_AGENT CLAUDECODE=1 PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "a claude session: claude is left out" "0" "$(runs review claude)"
assert_eq "a claude session: the others review" "2" "$(runs review)"

echo "--- provider list ---"
reset
run review "$WORK/both" codex,codex
assert_eq "a provider named twice runs once" "1" "$(runs review codex)"

echo "--- answer section ---"
reset
printf '%s\n' '• Thinking it over. I might report this:' '  F4 [a.rs:9] a line of reasoning, not a finding' \
    '• === ANSWER ===' '  INTENT: adds a line' '  F1 [a.rs:1] the one real finding' > "$WORK/kimi.answer"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_OUT="$WORK/saved" "$SCRIPT" review "$WORK/both" kimi 2>&1)"; rc=$?
assert_eq "only findings after the answer marker count" "1" "$(ledger | grep -cE 'findings=1( \||$)')"
assert_eq "the reasoning before the marker is not shown" "0" "$(has "$out" 'a line of reasoning')"
assert_eq "the answer is shown" "1" "$(has "$out" 'the one real finding')"
assert_eq "the full output is kept when asked" "1" "$(cat "$WORK"/saved/*-review-kimi.md 2>/dev/null | grep -c 'a line of reasoning')"
reset
printf 'I cannot write NO FINDINGS because the diff was truncated.\n' > "$WORK/kimi.answer"
run review "$WORK/both" kimi
assert_eq "NO FINDINGS inside a sentence is not a zero" "1" "$(ledger | grep -cE 'findings=unparsed( \||$)')"

new_repo leaky-subject src/lib.rs
git -C "$WORK/leaky-subject" commit -q --amend -m "feat: rotate $token"
reset
run review "$WORK/leaky-subject"
assert_eq "token-shaped commit subject: refused" "2" "$rc"
assert_eq "token-shaped commit subject: nothing sent" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"

echo "--- red team ---"
reset
run redteam "$WORK/both"
assert_eq "red team: exit 0" "0" "$rc"
assert_eq "red team brief asks for a replay" "1" "$(file_has "$WORK/codex.prompt" 'Replay:')"
assert_eq "workflow tier adds the workflow attack list" "1" "$(file_has "$WORK/codex.prompt" 'without meeting its intent')"
assert_eq "ledger: red team run" "1" "$(runs redteam codex)"
reset
run redteam "$WORK/core-proto"
assert_eq "protocol-only change: no workflow attack list" "0" "$(file_has "$WORK/codex.prompt" 'without meeting its intent')"

echo "--- consult ---"
reset
printf 'PLAN-MARKER: derive the key from the day token\n' > "$WORK/plan.md"
run consult "$WORK/plan.md"
assert_eq "consult: exit 0" "0" "$rc"
assert_eq "consult: every independent provider" "2" "$(runs consult)"
assert_eq "consult: the document reached the critic" "1" "$(file_has "$WORK/kimi.prompt" 'PLAN-MARKER')"
assert_eq "consult: brief asks what would change the advice" "1" "$(file_has "$WORK/kimi.prompt" 'WOULD CHANGE')"
assert_eq "consult: target is the document" "2" "$(ledger | grep -c '| doc:plan.md |')"
run consult "$WORK/no-such-file.md"
assert_eq "consult on a missing file: exit 2" "2" "$rc"

echo "--- truncation ---"
new_repo big vauchi-core/src/sync/big.rs
head -c 300000 /dev/zero | tr '\0' 'a' | fold -w 100 > "$WORK/big/vauchi-core/src/sync/big.rs"
git -C "$WORK/big" commit -q -am "feat: big"
reset
run review "$WORK/big" codex
assert_eq "oversized diff: the caller is warned" "1" "$(has "$out" 'TRUNCATED')"
assert_eq "oversized diff: the critic is told" "1" "$(file_has "$WORK/codex.prompt" 'truncated')"
reset
run review "$WORK/big" kimi
assert_eq "kimi's prompt fits one argument" "1" \
    "$([ "$(wc -c < "$WORK/kimi.prompt" | tr -d ' ')" -lt 131072 ] && echo 1 || echo 0)"

new_repo chatty src/lib.rs
git -C "$WORK/chatty" commit -q --amend -m "feat: $(head -c 60000 /dev/zero | tr '\0' 'b')"
reset
run review "$WORK/chatty" kimi
assert_eq "huge commit subjects: kimi's prompt still fits one argument" "1" \
    "$([ -f "$WORK/kimi.prompt" ] && [ "$(wc -c < "$WORK/kimi.prompt" | tr -d ' ')" -lt 131072 ] && echo 1 || echo 0)"
assert_eq "huge commit subjects: the caller is told they were cut" "1" "$(has "$out" 'subjects cut')"

echo "--- outcome and score ---"
reset
run outcome r000000000000000 codex F1 confirmed "failing test added"
assert_eq "outcome with no recorded run: exit 2" "2" "$rc"
run review "$WORK/both"
rid=$(printf '%s\n' "$out" | sed -n 's/^  run: \(r[0-9]*\)$/\1/p' | head -n 1)
assert_eq "a run prints its id" "1" "$([ -n "$rid" ] && echo 1 || echo 0)"
run outcome "$rid" codex F1 confirmed "failing test added"
assert_eq "outcome: exit 0" "0" "$rc"
assert_eq "outcome: appended with the run's role and model" "1" \
    "$(ledger | grep -cE "\| outcome \| $rid \| review \| codex \| stub-codex-model \| F1 \| confirmed \| failing test added\$")"
run outcome "$rid" codex F1 refuted
assert_eq "a second outcome for one finding: refused" "2" "$rc"
run outcome "$rid" codex F3 refuted
assert_eq "a finding number the run never had: refused" "2" "$rc"
run outcome "$rid" codex F2 maybe
assert_eq "an outcome outside the four: refused" "2" "$rc"
run outcome "$rid" claude F1 refuted
assert_eq "a provider that was not in the run: refused" "2" "$rc"
run outcome "$rid" codex F0 confirmed
assert_eq "F0: refused" "2" "$rc"
run outcome "$rid" codex F2 refuted
for i in 1 2 3 4 5 6 7 8; do
    PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" outcome "$rid" kimi F1 duplicate "racer $i" >/dev/null 2>&1 &
done
wait
assert_eq "eight outcome commands at once for one finding: one is recorded" "1" \
    "$(ledger | grep -cE "\| outcome \| $rid \| review \| kimi \| [^|]+ \| F1 \|")"
run score
assert_eq "score: exit 0" "0" "$rc"
codex_row=$(printf '%s\n' "$out" | grep -E '^review +codex ' | tr -s ' ')
kimi_row=$(printf '%s\n' "$out" | grep -E '^review +kimi ' | tr -s ' ')
assert_eq "score: codex 1 run, 2 findings, 1 confirmed, 1 refuted, 0 open" \
    "1 2 1 1 0 0 0 0" "$(printf '%s' "$codex_row" | cut -d' ' -f4-11)"
assert_eq "score: kimi 1 run, 1 finding, 1 duplicate, 0 open" \
    "1 1 0 0 1 0 0 0" "$(printf '%s' "$kimi_row" | cut -d' ' -f4-11)"

echo "--- second round of critic findings ---"
reset
out="$(VAUCHI_AGENT=claud PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
assert_eq "a mistyped session provider: refused" "2" "$rc"
assert_eq "a mistyped session provider: nothing called" "0" "$([ -f "$WORK/claude.args" ] && echo 1 || echo 0)"

new_repo relay-work src/handler.rs
git -C "$WORK/relay-work" remote add origin https://example.invalid/vauchi/relay.git
run tier "$WORK/relay-work"
assert_eq "a relay checkout under another directory name: still high" "1" "$(has "$out" 'tier: high')"

new_repo pipes src/lib.rs
git -C "$WORK/pipes" checkout -q -b 'topic|x'
reset
run review "$WORK/pipes" kimi
assert_eq "a branch name with a bar keeps the line's fields" "1" "$(ledger | grep -c '| pipes@topic_x | findings=1')"

reset
printf '=== ANSWER ===\nF2 [a.rs:2] the only finding\n' > "$WORK/kimi.answer"
run review "$WORK/both" kimi
rid=$(printf '%s\n' "$out" | sed -n 's/^  run: \(r[0-9]*\)$/\1/p' | head -n 1)
run outcome "$rid" kimi F1 confirmed
assert_eq "an id the answer never used: refused" "2" "$rc"
run outcome "$rid" kimi F2 accepted "true, not worth the cost"
assert_eq "the id the answer used, judged accepted: recorded" "0" "$rc"
run score
assert_eq "score counts the accepted finding" "1 1 0 0 0 0 1 0" \
    "$(printf '%s\n' "$out" | grep -E '^review +kimi ' | tr -s ' ' | cut -d' ' -f4-11)"

reset
printf '=== ANSWER ===\nNO FINDINGS\nF1 [a.rs:1] an attempt I dropped\n  Refute: it holds\n' > "$WORK/kimi.answer"
run redteam "$WORK/both" kimi
assert_eq "NO FINDINGS above dropped attempts counts zero" "1" "$(ledger | grep -cE 'findings=0( \||$)')"

reset
printf 'F1 [a.rs:1] a finding with no marker line\n' > "$WORK/kimi.answer"
run review "$WORK/both" kimi
assert_eq "an answer without the marker: said so" "1" "$(has "$out" 'no answer marker')"

reset
printf '%s' "$WORK/both/.git/hooks/pre-push" > "$WORK/kimi.link"
run review "$WORK/both" kimi
assert_eq "a critic that plants a symlinked git hook: exit 1" "1" "$rc"
rm -f "$WORK/both/.git/hooks/pre-push"
assert_eq "a run on a changed tree is marked in its file" "1" "$(cat "$LEDGER"/r[0-9]*.txt | grep -c 'tainted')"
assert_eq "a run on a changed tree is left out of the counts" "0" "$(runs_counted review kimi)"
reset
mkdir -p "$WORK/both/.git/info"
printf '%s' "$WORK/both/.git/info/exclude" > "$WORK/kimi.touch"
run review "$WORK/both" kimi
assert_eq "a critic that rewrites the exclude file: exit 1" "1" "$rc"

reset
git -C "$WORK/both" worktree add -q "$WORK/both-linked" issue/1 2>/dev/null \
    || git -C "$WORK/both" worktree add -q --force "$WORK/both-linked" issue/1
run review "$WORK/both-linked" kimi
assert_eq "a linked worktree: the tree guard still runs" "0" "$rc"

reset
out="$(VAUCHI_AGENT=kimi AGENT_TEAM_ALLOW_SELF=1 PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" kimi 2>&1)"; rc=$?
assert_eq "an allowed self-review is marked in its file" "1" "$(ledger | grep -c 'self-review')"

reset
: > "$WORK/kimi.sleep"
PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" kimi >/dev/null 2>&1 &
script_pid=$!
tries=0
while [ ! -s "$WORK/kimi.pid" ] && [ "$tries" -lt 50 ]; do sleep 0.2; tries=$((tries + 1)); done
kill -TERM "$script_pid" 2>/dev/null
wait "$script_pid" 2>/dev/null
sleep 1
assert_eq "stopping the run stops its critic" "0" \
    "$(kill -0 "$(cat "$WORK/kimi.pid" 2>/dev/null)" 2>/dev/null && echo 1 || echo 0)"
kill "$(cat "$WORK/kimi.pid" 2>/dev/null)" 2>/dev/null

echo "--- level and models ---"
# The cases above run with a table that keeps every provider on its CLI
# default; these read the shipped one.
SHIPPED="$SCRIPT_DIR/agent-team/models.tsv"
for level in 1 2 3; do
    for p in kimi codex claude; do
        assert_eq "shipped table has a row for level $level $p" "1" \
            "$(grep -cE "^$level $p [^ ]+ [^ ]+$" "$SHIPPED")"
    done
done
assert_eq "shipped questions are the seven the level rule reads" \
    "concurrency cryptography kept_state outside_input runtime_behaviour secret_material weakens_check" \
    "$(jq -r 'keys | join(" ")' "$SCRIPT_DIR/agent-team/questions-diff.json")"

# A stub TypeSafe: records what it was sent, answers from a canned file.
cat > "$WORK/bin/curl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/curl.args"
[ -n "\${TYPESAFE_API_KEY+x}" ] && printf 'seen\n' > "$WORK/curl.saw_key"
out=""; prev=""
for a in "\$@"; do
    [ "\$prev" = "-o" ] && out="\$a"
    [ "\$prev" = "--data-binary" ] && cp "\${a#@}" "$WORK/curl.body"
    case "\$prev:\$a" in -H:@*) cp "\${a#@}" "$WORK/curl.header" ;; esac
    prev="\$a"
done
cat "$WORK/jev.answer" > "\$out"
cat "$WORK/jev.status"
STUB
chmod +x "$WORK/bin/curl"
jev_says() { # runtime outside kept secret crypto concurrency weakens
    printf '{"model":"jev-1.14.0","answers":{"runtime_behaviour":{"type":"noul","noul":%s},"outside_input":{"type":"noul","noul":%s},"kept_state":{"type":"noul","noul":%s},"secret_material":{"type":"noul","noul":%s},"cryptography":{"type":"noul","noul":%s},"concurrency":{"type":"noul","noul":%s},"weakens_check":{"type":"noul","noul":%s}},"usage":{"input_tokens":4000,"output_tokens":0}}' \
        "$@" > "$WORK/jev.answer"
    printf '200' > "$WORK/jev.status"
    rm -f "$WORK/curl.args" "$WORK/curl.body" "$WORK/curl.header"
}
printf 'stub-typesafe-key-value\n' > "$WORK/jev.key"
jev() {
    out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" \
        AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY_FILE="$WORK/jev.key" "$SCRIPT" "$@" 2>&1)"; rc=$?
}
level_of() { printf '%s\n' "$out" | sed -n 's/^ *level: \([0-9]\).*/\1/p' | head -n 1; }

reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
jev route "$WORK/plain"
assert_eq "behaviour only: level 1" "1" "$(level_of)"
assert_eq "level 1: one critic" "1" "$(has "$out" 'critics: one')"
assert_eq "level 1: kimi at low effort" "1" "$(has "$out" 'kimi: model=cli-default effort=low')"
assert_eq "level 1: codex on the cheaper model" "1" "$(has "$out" 'codex: model=gpt-6.2-sol effort=medium')"
assert_eq "the diff was sent as state" "1" "$(jq -r '.state.diff' "$WORK/curl.body" | grep -c 'changed-line-of src/lib.rs')"
assert_eq "the changed paths were sent" "src/lib.rs" "$(jq -r '.state.changed_paths | join(",")' "$WORK/curl.body")"
assert_eq "all seven questions were sent" "7" "$(jq -r '.questions | length' "$WORK/curl.body")"
assert_eq "the model version is pinned" "jev-1.14.0" "$(jq -r '.model' "$WORK/curl.body")"
assert_eq "the key is not on the command line" "0" "$(file_has "$WORK/curl.args" 'stub-typesafe-key-value')"
assert_eq "the cost is shown" "1" "$(has "$out" '4000 input tokens')"

reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
jev route "$WORK/plain"
assert_eq "one risk answer yes: level 2" "2" "$(level_of)"
assert_eq "level 2 names why" "1" "$(has "$out" 'kept_state=yes')"
reset; jev_says 0.98 0.80 0.90 0.02 0.02 0.10 0.05
jev route "$WORK/plain"
assert_eq "two risk answers yes: level 3" "3" "$(level_of)"
assert_eq "level 3: every critic" "1" "$(has "$out" 'critics: all')"
reset; jev_says 0.98 0.10 0.50 0.02 0.02 0.10 0.05
jev route "$WORK/plain"
assert_eq "one risk answer unsure: level 2" "2" "$(level_of)"
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.45 0.05
jev route "$WORK/plain"
assert_eq "one yes and one unsure: level 3" "3" "$(level_of)"
reset; jev_says 0.98 0.10 0.05 0.02 0.40 0.10 0.05
jev route "$WORK/plain"
assert_eq "cryptography unsure: level 3" "3" "$(level_of)"
reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.75
jev route "$WORK/plain"
assert_eq "a weakened check: level 3" "3" "$(level_of)"
reset; jev_says 0.98 0.10 0.05 0.30 0.30 0.30 0.30
jev route "$WORK/plain"
assert_eq "0.30 is a no: level 1" "1" "$(level_of)"

reset; jev_says 0.05 0.02 0.02 0.02 0.02 0.02 0.02
jev route "$WORK/both"
assert_eq "protocol path: level 3 whatever Jev would say" "3" "$(level_of)"
assert_eq "protocol path: nothing sent to TypeSafe" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"
jev route "$WORK/docs-only"
assert_eq "docs only: level 0" "0" "$(level_of)"
assert_eq "docs only: nothing sent to TypeSafe" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"

reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05; printf '500' > "$WORK/jev.status"
jev route "$WORK/plain"
assert_eq "TypeSafe answers 500: exit 1" "1" "$rc"
assert_eq "TypeSafe answers 500: no level is printed" "" "$(level_of)"
assert_eq "TypeSafe answers 500: the status is named" "1" "$(has "$out" 'HTTP 500')"
reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
printf '{"model":"jev-1.14.0","answers":{"runtime_behaviour":{"type":"noul","noul":0.9}},"usage":{"input_tokens":1}}' > "$WORK/jev.answer"
jev route "$WORK/plain"
assert_eq "an answer is missing: exit 1" "1" "$rc"
assert_eq "an answer is missing: no level is printed" "" "$(level_of)"

reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "jev asked for with no key file: exit 2" "2" "$rc"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "no key file and no route named: paths decide, level 2" "2" "$(level_of)"
assert_eq "no key file and no route named: nothing sent" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=paths TYPESAFE_API_KEY_FILE="$WORK/jev.key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "paths asked for: nothing sent although a key exists" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"

# The key's home exports TYPESAFE_API_KEY; the variable counts as a key
# where the file does, wins over it, and still reaches curl only through
# the header file.
reset; jev_says 0.98 0.80 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" TYPESAFE_API_KEY=stub-env-key-value TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "key in the variable, no file, no route named: exit 0" "0" "$rc"
assert_eq "key in the variable, no file, no route named: Jev decides" "1" "$(has "$out" 'via: jev')"
assert_eq "key in the variable, no file, no route named: Jev's level, not the paths' 2" "3" "$(level_of)"
assert_eq "key in the variable: the header carries it" "Authorization: Bearer stub-env-key-value" "$(cat "$WORK/curl.header" 2>/dev/null)"
assert_eq "key in the variable: not on the command line" "0" "$(file_has "$WORK/curl.args" 'stub-env-key-value')"
assert_eq "key in the variable: not in the output" "0" "$(has "$out" 'stub-env-key-value')"
assert_eq "key in the variable: curl was called" "1" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"
assert_eq "key in the variable: not in curl's environment" "0" "$([ -f "$WORK/curl.saw_key" ] && echo 1 || echo 0)"
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY=stub-env-key-value TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" review "$WORK/plain" 2>&1)"; rc=$?
assert_eq "jev asked for, key in the variable only: the review runs" "0" "$rc"
assert_eq "jev asked for, key in the variable only: Jev rated it" "1" "$(ledger | grep -c 'level=2 via jev')"
assert_eq "key in the variable: not in the run file" "0" "$(ledger | grep -c 'stub-env-key-value')"
# The key goes to TypeSafe only: no critic inherits it.
reset
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" TYPESAFE_API_KEY=stub-env-key-value "$SCRIPT" review "$WORK/both" kimi,codex 2>&1)"; rc=$?
assert_eq "key exported: codex and kimi ran" "2" "$(runs review)"
assert_eq "key exported: codex does not inherit it" "0" "$([ -f "$WORK/codex.saw_key" ] && echo 1 || echo 0)"
assert_eq "key exported: kimi does not inherit it" "0" "$([ -f "$WORK/kimi.saw_key" ] && echo 1 || echo 0)"
reset
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=codex TYPESAFE_API_KEY=stub-env-key-value "$SCRIPT" review "$WORK/both" claude 2>&1)"; rc=$?
assert_eq "key exported: claude ran" "1" "$(runs review claude)"
assert_eq "key exported: claude does not inherit it" "0" "$([ -f "$WORK/claude.saw_key" ] && echo 1 || echo 0)"
# A variable of line breaks only is no key: the file's key is used.
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" TYPESAFE_API_KEY=$'\r\n' TYPESAFE_API_KEY_FILE="$WORK/jev.key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "line breaks only in the variable: the file's key is sent" "Authorization: Bearer stub-typesafe-key-value" "$(cat "$WORK/curl.header" 2>/dev/null)"
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY=$'\r\n' TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "line breaks only and no file: jev asked for is refused" "2" "$rc"
assert_eq "line breaks only and no file: nothing sent" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" TYPESAFE_API_KEY=stub-env-key-value TYPESAFE_API_KEY_FILE="$WORK/jev.key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "key in the variable and the file: the variable wins" "Authorization: Bearer stub-env-key-value" "$(cat "$WORK/curl.header" 2>/dev/null)"
reset; jev_says 0.98 0.10 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY='' TYPESAFE_API_KEY_FILE="$WORK/no-key" "$SCRIPT" route "$WORK/plain" 2>&1)"; rc=$?
assert_eq "an empty variable and no file: jev asked for still refused" "2" "$rc"
assert_eq "the refusal names the variable" "1" "$(has "$out" 'TYPESAFE_API_KEY holds no key')"
assert_eq "the refusal does not call a set variable unset" "0" "$(has "$out" 'is unset')"

reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
jev route "$WORK/leaky"
assert_eq "credential-shaped diff: not sent to TypeSafe" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"
assert_eq "credential-shaped diff: refused" "2" "$rc"
reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
new_repo big-plain src/big.rs
head -c 120000 /dev/zero | tr '\0' 'a' | fold -w 100 > "$WORK/big-plain/src/big.rs"
git -C "$WORK/big-plain" commit -q -am "feat: big"
jev route "$WORK/big-plain"
assert_eq "a diff too large to rate: level 3" "3" "$(level_of)"
assert_eq "a diff too large to rate: not sent" "0" "$([ -f "$WORK/curl.args" ] && echo 1 || echo 0)"

reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
jev review "$WORK/plain"
assert_eq "review at level 1: exit 0" "0" "$rc"
assert_eq "review at level 1: one critic" "1" "$(runs review)"
assert_eq "review at level 1: codex runs the cheaper model" "1" "$(file_has "$WORK/codex.args" '-m gpt-6.2-sol')"
assert_eq "review at level 1: the run file keeps the level" "1" "$(ledger | grep -c 'level=1 via jev')"
reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05
jev review "$WORK/plain" kimi
assert_eq "review at level 1: kimi at low effort" "low" "$(cat "$WORK/kimi.effort")"
reset; jev_says 0.98 0.80 0.90 0.02 0.02 0.10 0.05
jev review "$WORK/plain"
assert_eq "review at level 3 on ordinary paths: every other provider" "2" "$(runs review)"
assert_eq "review at level 3: codex runs the strong model" "1" "$(file_has "$WORK/codex.args" '-m gpt-6.2-astra')"
reset; jev_says 0.98 0.80 0.90 0.02 0.02 0.10 0.05
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_MODELS="$SHIPPED" AGENT_TEAM_ROUTE=jev TYPESAFE_API_KEY_FILE="$WORK/jev.key" AGENT_TEAM_CODEX_MODEL=mine "$SCRIPT" review "$WORK/plain" codex 2>&1)"; rc=$?
assert_eq "a model named for the run beats the table" "1" "$(file_has "$WORK/codex.args" '-m mine')"
reset; jev_says 0.98 0.10 0.05 0.02 0.02 0.10 0.05; printf '429' > "$WORK/jev.status"
jev review "$WORK/plain"
assert_eq "review when TypeSafe fails: exit 1" "1" "$rc"
assert_eq "review when TypeSafe fails: no critic called" "0" "$([ -f "$WORK/codex.args" ] && echo 1 || echo 0)"

echo "--- isolated read-only snapshot and critic lock ---"
reset
rm -f "$WORK/kimi.cwd" "$WORK/codex.cwd" "$WORK/kimi.cwd_mode" "$WORK/kimi.saw_uncommitted" "$WORK/kimi.cwd_writable" "$WORK/kimi.probe_write"
: > "$WORK/kimi.probe_write"
printf 'dirty-only\n' > "$WORK/both/uncommitted-secret.txt"
run review "$WORK/both" kimi,codex
rm -f "$WORK/kimi.probe_write" "$WORK/both/write-probe"
assert_eq "review runs cleanly with dirty untracked file present" "0" "$rc"
assert_eq "critic runs in an isolated snapshot, not the live repo" "0" "$([ "$(cat "$WORK/kimi.cwd" 2>/dev/null)" = "$(cd "$WORK/both" && pwd)" ] && echo 1 || echo 0)"
assert_eq "each provider gets its own snapshot directory" "0" "$([ "$(cat "$WORK/kimi.cwd" 2>/dev/null)" = "$(cat "$WORK/codex.cwd" 2>/dev/null)" ] && echo 1 || echo 0)"
assert_eq "critic snapshot omits uncommitted working-tree files" "0" "$([ -f "$WORK/kimi.saw_uncommitted" ] && echo 1 || echo 0)"
# Check mode bits (works under root in Docker CI as well as non-root; review F2).
assert_eq "critic snapshot cwd has no write bits" "0" "$(grep -c 'w' "$WORK/kimi.cwd_mode" 2>/dev/null || true)"
if [ "$(id -u)" -ne 0 ]; then
    assert_eq "non-root write to snapshot cwd fails" "0" "$([ -f "$WORK/kimi.cwd_writable" ] && echo 1 || echo 0)"
fi
assert_eq "codex receives --skip-git-repo-check in archive snapshot" "1" "$(file_has "$WORK/codex.args" '--skip-git-repo-check')"
assert_eq "critic lockdir is removed after run finishes" "0" "$([ -d "$WORK/both/.git/agent-team-critic.locks" ] && echo 1 || echo 0)"
rm -f "$WORK/both/uncommitted-secret.txt"

# While a critic is running, the repo's git common dir carries a per-run
# lockfile so editor hooks can block edits, and overlapping runs never remove
# each other's lockfile (review F3).
reset
: > "$WORK/kimi.sleep"
PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" kimi >/dev/null 2>&1 &
runner_pid=$!
lock_seen=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if ls "$WORK/both/.git/agent-team-critic.locks"/r*.lock >/dev/null 2>&1; then
        lock_seen=1
        break
    fi
    sleep 0.1
done
assert_eq "live critic run creates per-run lockfile" "1" "$lock_seen"
# Overlapping fast codex run finishes without removing the sleeping kimi run's lock.
PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" "$SCRIPT" review "$WORK/both" codex >/dev/null 2>&1
assert_eq "overlapping run finishing keeps other live lock intact" "1" "$(ls "$WORK/both/.git/agent-team-critic.locks"/r*.lock >/dev/null 2>&1 && echo 1 || echo 0)"
kill -TERM "$runner_pid" 2>/dev/null || true
wait "$runner_pid" 2>/dev/null || true
assert_eq "SIGTERM cleanup removes per-run lockfile and empty lockdir" "0" "$(ls "$WORK/both/.git/agent-team-critic.locks"/r*.lock >/dev/null 2>&1 && echo 1 || echo 0)"

echo "--- usage ---"
run
assert_eq "no arguments: exit 2" "2" "$rc"
run review "$WORK/not-a-repo"
assert_eq "not a repository: exit 2" "2" "$rc"

echo ""
echo "agent-team: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
