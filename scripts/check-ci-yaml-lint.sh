#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# CI-yaml lint — deterministic checks for GitLab CI configuration
# mistakes that repeatedly shipped and failed later:
#   VCI02  job extends: a template AND declares its own before_script
#          without !reference — GitLab merges by REPLACING list keys,
#          silently dropping every template setup/cleanup step
#          (reasoning-error archive E23).
#   VCI03  `|| true` (or `|| :`) guarding state-changing git in CI —
#          the job continues green against stale state
#          (reasoning-error log L26: shallow-clone pull no-op'd).
#   VCI04  side-effecting merge/main jobs must reject schedules before
#          testing the branch. Scheduled pipelines run on the default branch,
#          so a branch-only rule also matches cron pipelines.
#   VCI05  a workflow under an interruptible auto-cancel policy (its own,
#          or rust-base.yml's) must keep the default branch out of it. The
#          template's rules carry that exemption, but a repo's own rules
#          replace them, and a repo without the template has none; a merge
#          then cancels main pipelines another repo's release waits on —
#          Core's tag behind e2e, its bump MR behind android (#632).
#   VCI07  a job declaring a release secret environment (release-signing,
#          android-release, ios-release, bot-push, github-mirror,
#          content-signing) must run on release-tier tags and never on
#          merge_request_event; a job on release-tier tags must never run
#          on merge_request_event (vauchi/private#807 Step 8).
#   VCI08  `git remote set-url` embedding a long-lived bot/push token
#          (PROJECT_ACCESS_TOKEN or CI_PUSH_TOKEN*) writes the credential
#          into .git/config on persistent runners (vauchi/private#807).
# Suppress per job with `# vci02-ok: <why>` / per line with
# `# vci03-ok: <why>` / `# vci04-ok: <why>` / in the workflow block with
# `# vci05-ok: <why>` / per job with `# vci07-ok: <why>` / per line with
# `# vci08-ok: <why>`.
# Rule pages: _private/docs/lint-errors/vci02-*.md … vci08-*.md
# Self-test: scripts/tests/check-ci-yaml-lint.test.sh
# Called by: pre-commit (staged *.gitlab-ci.yml, ci-templates/*.yml)

set -euo pipefail

VIOLATIONS=0

check_file() {
    file="$1"
    # POSIX awk (BusyBox-safe): block state machine keyed on top-level
    # yml keys; VCI03 evaluated per line.
    if ! awk '
        function side_effect_job(name) {
            return name == ".main-only" || name == ".mr-or-main" ||
                name == ".auto-tag" || name == ".release-trigger-multiple" ||
                name == ".trigger-on-merge" || name == ".trigger-parallel" ||
                name == ".badges-pages" || name == ".github-mirror" ||
                name == "auto-tag:version" || name == "deploy:trigger" ||
                name == "pages" || name == "github-mirror" ||
                name == "promote:latest" || name == "promote:docker:latest" ||
                name ~ /^publish:package:/
        }
        function is_release_env(name) {
            return name == "release-signing" || name == "android-release" ||
                name == "ios-release" || name == "bot-push" ||
                name == "github-mirror" || name == "content-signing"
        }
        function flush() {
            if (mr_rule_pending) {
                mr_active = 1
                mr_rule_pending = 0
            }
            if (top != "" && has_ext && has_bs && !has_ref && !ok2) {
                printf "  %s:%d: VCI02: job \"%s\" extends a template but replaces its before_script — fix: start the list with !reference [<template>, before_script] (or annotate # vci02-ok: <why>). [_private/docs/lint-errors/vci02-before-script-override.md]\n", FILENAME, bs_line, top
                bad = 1
            }
            if (top_full != "" && side_effect_job(top_full) && unsafe_main && !ok4) {
                printf "  %s:%d: VCI04: side-effect job \"%s\" matches the default branch before excluding schedules — fix: put `if: $CI_PIPELINE_SOURCE == \"schedule\"` + `when: never` before the branch rule (or annotate # vci04-ok: <why>). [_private/docs/lint-errors/vci04-schedule-before-branch.md]\n", FILENAME, main_line, top_full
                bad = 1
            }
            if (top_full != "" && !ok7) {
                if (rel_env != "" && !rel_tag) {
                    printf "  %s:%d: VCI07: job \"%s\" declares release environment \"%s\" without release-tier runner tags — fix: route the job to release-linux / release-macos / $RELEASE_TIER_* (or annotate # vci07-ok: <why>). [_private/docs/lint-errors/vci07-release-secret-runner-tier.md]\n", FILENAME, env_line, top_full, rel_env
                    bad = 1
                }
                if (rel_env != "" && mr_active) {
                    printf "  %s:%d: VCI07: job \"%s\" declares release environment \"%s\" on merge_request_event — fix: remove the MR rule or add `when: never` (or annotate # vci07-ok: <why>). [_private/docs/lint-errors/vci07-release-secret-runner-tier.md]\n", FILENAME, mr_line, top_full, rel_env
                    bad = 1
                } else if (rel_tag && mr_active) {
                    printf "  %s:%d: VCI07: release-tier job \"%s\" matches merge_request_event — fix: exclude MR pipelines or use test-tier runner tags (or annotate # vci07-ok: <why>). [_private/docs/lint-errors/vci07-release-secret-runner-tier.md]\n", FILENAME, mr_line, top_full
                    bad = 1
                }
            }
        }
        /^[^ \t#][^:]*:/ {
            flush()
            in_wf = ($0 ~ /^workflow:/)
            top_full = $0; sub(/:[ \t]*(#.*)?$/, "", top_full)
            top = top_full; sub(/:.*/, "", top)
            has_ext = 0; has_bs = 0; has_ref = 0; ok2 = 0; ok4 = 0; ok7 = 0
            schedule_rule = 0; schedule_never = 0; unsafe_main = 0; main_line = 0
            in_env = 0; rel_env = ""; env_line = 0
            in_tags = 0; rel_tag = 0; tag_line = 0
            mr_rule_pending = 0; mr_active = 0; mr_line = 0
        }
        /^workflow:/ { wf_line = NR }
        !/^[ \t]*#/ && /rust-base\.yml/ { rust_base = 1 }
        in_wf && /vci05-ok/ { ok5 = 1 }
        in_wf && /^[ \t]+rules:/ { wf_rules = 1 }
        in_wf && /on_new_commit:[ \t]*none/ { wf_none = 1 }
        in_wf && /on_new_commit:[ \t]*(interruptible|conservative)/ { wf_cancel = 1 }
        /vci02-ok/  { ok2 = 1 }
        /vci04-ok/  { ok4 = 1 }
        /vci07-ok/  { ok7 = 1 }
        /^[ \t][ \t]?[A-Za-z_][A-Za-z0-9_-]*:/ {
            in_env = 0
            in_tags = 0
        }
        /^[ \t][ \t]?environment:/ {
            in_env = 1
            val = $0
            sub(/^[ \t]*environment:[ \t]*/, "", val)
            sub(/[ \t]*(#.*)?$/, "", val)
            gsub(/^["\047]|["\047]$/, "", val)
            if (is_release_env(val)) {
                rel_env = val
                env_line = NR
            }
        }
        in_env && /^[ \t]+name:/ {
            val = $0
            sub(/^[ \t]*name:[ \t]*/, "", val)
            sub(/[ \t]*(#.*)?$/, "", val)
            gsub(/^["\047]|["\047]$/, "", val)
            if (is_release_env(val)) {
                rel_env = val
                env_line = NR
            }
        }
        /^[ \t][ \t]?tags:/ {
            in_tags = 1
            if ($0 ~ /(release-linux|release-macos|\$RELEASE_TIER_[A-Z0-9_]*)/) {
                rel_tag = 1
                tag_line = NR
            }
        }
        in_tags && /^[ \t]+-[ \t]+/ {
            if ($0 ~ /(release-linux|release-macos|\$RELEASE_TIER_[A-Z0-9_]*)/) {
                rel_tag = 1
                tag_line = NR
            }
        }
        /^[ \t]+extends:/        { has_ext = 1 }
        /^[ \t]+before_script:/  { has_bs = 1; bs_line = NR }
        /!reference \[[^]]*before_script[^]]*\]/ { has_ref = 1 }
        /^[ \t]+-[ \t]+if:/ {
            if (mr_rule_pending) {
                mr_active = 1
                mr_rule_pending = 0
            }
            schedule_rule = ($0 ~ /CI_PIPELINE_SOURCE[ \t]*==[ \t]*["\047]schedule["\047]/ &&
                $0 !~ /&&|\|\|/)
            if ($0 ~ /CI_PIPELINE_SOURCE[ \t]*==[ \t]*["\047]merge_request_event["\047]/) {
                mr_rule_pending = 1
                mr_line = NR
            }
        }
        schedule_rule && /^[ \t]+when:[ \t]+never([ \t]|$)/ {
            schedule_never = 1
            schedule_rule = 0
        }
        mr_rule_pending && /^[ \t]+when:[ \t]+never([ \t]|$)/ {
            mr_rule_pending = 0
        }
        /CI_COMMIT_BRANCH/ && (/CI_DEFAULT_BRANCH/ || /["\047]main["\047]/) {
            if (!schedule_never) {
                unsafe_main = 1
                main_line = NR
            }
        }
        !/^[ \t]*#/ && /git[ \t]+(pull|fetch|checkout|reset|push)/ && /\|\|[ \t]*(true|:)([ \t]|$)/ && !/vci03-ok/ {
            printf "  %s:%d: VCI03: || true swallows a state-changing git failure in CI (job continues on stale state) — fix: let git fail the job; prefer fetch + reset --hard over pull (or annotate # vci03-ok: <why>). [_private/docs/lint-errors/vci03-or-true-in-ci.md]\n", FILENAME, NR
            bad = 1
        }
        !/^[ \t]*#/ && /git[ \t]+remote[ \t]+set-url/ && /\$\{?(PROJECT_ACCESS_TOKEN|CI_PUSH_TOKEN[A-Z0-9_]*)\}?/ && !/vci08-ok/ {
            printf "  %s:%d: VCI08: git remote set-url persists a long-lived token in .git/config — fix: authenticate with an ephemeral GIT_ASKPASS helper and a credential-free remote URL (or annotate # vci08-ok: <why>). [_private/docs/lint-errors/vci08-token-in-git-remote-url.md]\n", FILENAME, NR
            bad = 1
        }
        END {
            flush()
            # The template cancels interruptibly; its own rules exempt the
            # default branch only while the repo does not replace them.
            cancels = wf_cancel || rust_base
            exempt = wf_none || (rust_base && !wf_rules)
            if (cancels && !exempt && !ok5) {
                printf "  %s:%d: VCI05: main pipelines can be auto-canceled by a merge — fix: add `- if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH` with `auto_cancel: on_new_commit: none` to the workflow rules (or annotate # vci05-ok: <why> where canceling a superseded main pipeline is intended). [_private/docs/lint-errors/vci05-workflow-rules-drop-main-guard.md]\n", FILENAME, wf_line
                bad = 1
            }
            exit bad
        }
    ' "$file"; then
        VIOLATIONS=$((VIOLATIONS + 1))
    fi
}

if [[ $# -eq 0 ]]; then
    echo "Usage: check-ci-yaml-lint.sh <file.yml> [...]" >&2
    exit 2
fi

for f in "$@"; do
    [[ -f "$f" ]] || continue
    check_file "$f"
done

if [[ "$VIOLATIONS" -gt 0 ]]; then
    echo ""
    printf 'FAILED: %d CI yml file(s) with configuration hazards.\n' "$VIOLATIONS"
    exit 1
fi
