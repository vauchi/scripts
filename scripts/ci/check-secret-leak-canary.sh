#!/usr/bin/env sh
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Secret-leak canary for unscoped CI jobs (vauchi/private#807 Step S3).
#
# Runs on a protected ref (main) in a job that declares NO `environment:`.
# Fails with exit 1 if any secret variable belonging to the configured
# family/families is non-empty in the job environment. Never prints secret
# values — only the leaked variable name.
#
# Configuration (via environment):
#   CANARY_SECRET_FAMILIES  Comma- or space-separated list of families from
#                           _private/docs/problems/2026-10-25-ci-secrets-reach-every-job/investigation.md:
#                             github-mirror, bot-push, release-signing,
#                             ios-release, android-release, content-signing, all
#   CANARY_SECRET_VARS      Optional extra comma- or space-separated variable
#                           names to check in addition to CANARY_SECRET_FAMILIES.
#
# Exit codes:
#   0  All checked secret variables are unset or empty.
#   1  One or more checked secret variables are non-empty (leak detected).
#   2  Configuration error (no families/vars specified or unknown family).

set -eu

GITHUB_MIRROR_VARS="GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_PRIVATE_KEY"
BOT_PUSH_VARS="PROJECT_ACCESS_TOKEN CI_PUSH_TOKEN_SWIFT CI_PUSH_TOKEN_WINDOWS"
RELEASE_SIGNING_VARS="COSIGN_KEY COSIGN_PASSWORD"
IOS_RELEASE_VARS="ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_CONTENT APP_STORE_PROFILE_IOS APPLE_DIST_CERT APPLE_DIST_CERT_PASSWORD"
ANDROID_RELEASE_VARS="ANDROID_KEYSTORE ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD GOOGLE_PLAY_SA_JSON"
CONTENT_SIGNING_VARS="CONTENT_SIGNING_KEY"

ALL_VARS="$GITHUB_MIRROR_VARS $BOT_PUSH_VARS $RELEASE_SIGNING_VARS $IOS_RELEASE_VARS $ANDROID_RELEASE_VARS $CONTENT_SIGNING_VARS"

families_raw="${CANARY_SECRET_FAMILIES:-}"
extra_vars_raw="${CANARY_SECRET_VARS:-}"

# Normalize commas to spaces.
families=$(printf '%s' "$families_raw" | tr ',' ' ')
extra_vars=$(printf '%s' "$extra_vars_raw" | tr ',' ' ')

vars_to_check=""

for fam in $families; do
    case "$fam" in
        github-mirror)   vars_to_check="$vars_to_check $GITHUB_MIRROR_VARS" ;;
        bot-push)        vars_to_check="$vars_to_check $BOT_PUSH_VARS" ;;
        release-signing) vars_to_check="$vars_to_check $RELEASE_SIGNING_VARS" ;;
        ios-release)     vars_to_check="$vars_to_check $IOS_RELEASE_VARS" ;;
        android-release) vars_to_check="$vars_to_check $ANDROID_RELEASE_VARS" ;;
        content-signing) vars_to_check="$vars_to_check $CONTENT_SIGNING_VARS" ;;
        all)             vars_to_check="$vars_to_check $ALL_VARS" ;;
        *)
            printf 'ERROR: unknown CANARY_SECRET_FAMILIES entry: %s\n' "$fam" >&2
            exit 2
            ;;
    esac
done

for var in $extra_vars; do
    case "$var" in
        *[!A-Za-z0-9_]*|[0-9]*|"")
            printf 'ERROR: invalid variable name in CANARY_SECRET_VARS: %s\n' "$var" >&2
            exit 2
            ;;
    esac
    vars_to_check="$vars_to_check $var"
done

# Fail closed if nothing was configured — an empty canary must never pass silently.
if [ -z "$(printf '%s' "$vars_to_check" | tr -d '[:space:]')" ]; then
    printf 'ERROR: set CANARY_SECRET_FAMILIES and/or CANARY_SECRET_VARS\n' >&2
    exit 2
fi

leaked=""
checked=0
for var in $vars_to_check; do
    checked=$((checked + 1))
    val=$(printenv "$var" 2>/dev/null || true)
    if [ -n "$val" ]; then
        leaked="$leaked $var"
    fi
done

if [ -n "$leaked" ]; then
    printf 'FAIL: secret leak canary detected non-empty scoped secret(s) in an unscoped job:\n' >&2
    for var in $leaked; do
        printf '  - %s\n' "$var" >&2
    done
    exit 1
fi

printf 'OK: secret leak canary checked %d variable(s) — none visible without environment\n' "$checked"
