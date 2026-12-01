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
outfile=""; prev=""
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then outfile="\$a"; fi
    prev="\$a"
done
cat > "$WORK/codex.prompt"
[ -f "$WORK/codex.fail" ] && { echo "codex exploded" >&2; exit 1; }
cat "$WORK/codex.answer" > "\$outfile"
EOF
cat > "$WORK/bin/kimi" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/kimi.args"
for a in "\$@"; do last="\$a"; done
printf '%s' "\$last" > "$WORK/kimi.prompt"
[ -f "$WORK/kimi.touch" ] && printf 'x\n' > "\$(cat "$WORK/kimi.touch")"
cat "$WORK/kimi.answer"
EOF
cat > "$WORK/bin/claude" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/claude.args"
cat > "$WORK/claude.prompt"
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
ledger() { cat "$LEDGER"/r[0-9]*.md 2>/dev/null; }
reset() {
    rm -rf "$LEDGER"; mkdir -p "$LEDGER"
    rm -f "$WORK"/*.args "$WORK"/*.prompt "$WORK/codex.fail" "$WORK/kimi.touch"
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
diff_line=$(line_of "$WORK/codex.prompt" '+changed-line-of')
subject_line=$(line_of "$WORK/codex.prompt" 'the-author-subject')
assert_eq "the author's description comes after the diff" "1" \
    "$([ -n "$diff_line" ] && [ -n "$subject_line" ] && [ "$diff_line" -lt "$subject_line" ] && echo 1 || echo 0)"
assert_eq "codex runs in a read-only sandbox" "1" "$(file_has "$WORK/codex.args" '-s read-only')"
assert_eq "kimi runs with the read-only agent file" "1" "$(file_has "$WORK/kimi.args" 'kimi-critic.md')"
assert_eq "ledger: codex run with its finding count" "1" \
    "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| codex \| [^|]+ \| both@issue/1 \| findings=2$')"
assert_eq "ledger: kimi finding counted behind its bullet" "1" \
    "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| kimi \| [^|]+ \| both@issue/1 \| findings=1$')"
assert_eq "ledger: codex model read from its config" "1" "$(ledger | grep -c '| codex | stub-codex-model |')"
assert_eq "ledger: no config, model recorded as default" "1" "$(ledger | grep -c '| kimi | default |')"
out="$(PATH="$WORK/bin:$PATH" AGENT_TEAM_LEDGER="$LEDGER" AGENT_TEAM_KIMI_MODEL=pinned-kimi "$SCRIPT" review "$WORK/both" kimi 2>&1)"; rc=$?
assert_eq "a pinned model is passed to the CLI" "1" "$(file_has "$WORK/kimi.args" '-m pinned-kimi')"
assert_eq "a pinned model is recorded" "1" "$(ledger | grep -c '| kimi | pinned-kimi |')"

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
assert_eq "claude: NO FINDINGS counts as zero" "1" "$(ledger | grep -cE '\| run \| r[0-9]+ \| review \| claude \| [^|]+ \| both@issue/1 \| findings=0$')"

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
assert_eq "answer in no known shape: recorded as unparsed" "1" "$(ledger | grep -c 'findings=unparsed$')"
assert_eq "answer in no known shape: says so" "1" "$(has "$out" 'neither findings nor NO FINDINGS')"

reset
: > "$WORK/codex.fail"
run review "$WORK/both"
assert_eq "one critic fails to run: exit 1" "1" "$rc"
assert_eq "the other critic's answer is still shown" "1" "$(has "$out" 'kimi finding one')"
assert_eq "the failure is shown" "1" "$(has "$out" 'codex exploded')"
assert_eq "a failed run is not in the ledger" "0" "$(runs review codex)"

reset
out="$(PATH="$WORK/bin:/usr/bin:/bin" AGENT_TEAM_LEDGER="$LEDGER" VAUCHI_AGENT=nobody AGENT_TEAM_PROVIDERS_ALL="codex kimi absent-cli" "$SCRIPT" review "$WORK/both" 2>&1)"; rc=$?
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
run outcome "$rid" codex F2 refuted
run outcome "$rid" kimi F1 duplicate
run score
assert_eq "score: exit 0" "0" "$rc"
codex_row=$(printf '%s\n' "$out" | grep -E '^review +codex ' | tr -s ' ')
kimi_row=$(printf '%s\n' "$out" | grep -E '^review +kimi ' | tr -s ' ')
assert_eq "score: codex 1 run, 2 findings, 1 confirmed, 1 refuted, 0 open" \
    "1 2 1 1 0 0 0" "$(printf '%s' "$codex_row" | cut -d' ' -f4-10)"
assert_eq "score: kimi 1 run, 1 finding, 1 duplicate, 0 open" \
    "1 1 0 0 1 0 0" "$(printf '%s' "$kimi_row" | cut -d' ' -f4-10)"

echo "--- usage ---"
run
assert_eq "no arguments: exit 2" "2" "$rc"
run review "$WORK/not-a-repo"
assert_eq "not a repository: exit 2" "2" "$rc"

echo ""
echo "agent-team: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
