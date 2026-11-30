#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Regression suite for path-overrides.sh.
# Exercises apply / clean / idempotency. The check subcommand requires
# a real cargo workspace and is exercised end-to-end via session-init.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/../path-overrides.sh"

pass=0
fail=0

mk_workspace() {
    local root="$1"
    mkdir -p "$root/cli" "$root/tui" "$root/linux-gtk" "$root/linux-app" \
             "$root/web-demo/wasm" "$root/relay" "$root/e2e" \
             "$root/core/vauchi-core" "$root/core/vauchi-app" \
             "$root/core/vauchi-protocol" "$root/scripts/scripts"
    # Minimal Cargo.toml stubs — apply only appends, doesn't parse.
    for d in cli tui linux-gtk linux-app web-demo/wasm relay e2e; do
        printf '[package]\nname = "test-%s"\nversion = "0.1.0"\nedition = "2021"\n' \
            "$(echo "$d" | tr '/' '-')" > "$root/$d/Cargo.toml"
    done
    # Symlink the script into place so it discovers consumers
    # relative to the fixture root via cwd.
    cp "$SCRIPT" "$root/path-overrides.sh"
    chmod +x "$root/path-overrides.sh"
}

assert_exit() {
    local name="$1" want="$2" got="$3"
    if [[ "$want" == "$got" ]]; then
        printf '  PASS %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL %s — want exit %s, got %s\n' "$name" "$want" "$got" >&2
        fail=$((fail + 1))
    fi
}

assert_contains() {
    local name="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        printf '  PASS %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL %s — missing %q\n    haystack: %s\n' "$name" "$needle" "$haystack" >&2
        fail=$((fail + 1))
    fi
}

assert_not_contains() {
    local name="$1" needle="$2" haystack="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        printf '  PASS %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL %s — unexpected %q\n    haystack: %s\n' "$name" "$needle" "$haystack" >&2
        fail=$((fail + 1))
    fi
}

# The fence, in the workspace's own Cargo configuration since ADR-078 item
# 10 (vauchi/private#1447): cargo reads .cargo/config.toml from the
# workspace root for every repository below it, so no manifest is touched.
BEGIN_FENCE="# >>> setup-path-overrides BEGIN"
END_FENCE="# <<< setup-path-overrides END"
MANIFESTS="cli tui linux-gtk linux-app web-demo/wasm relay e2e"

root_config() {
    cat "$1/.cargo/config.toml" 2>/dev/null || true
}

# ── 1. Apply writes one fenced region to the workspace's cargo config ──
test_apply_writes_root_config() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    set +e
    out="$(cd "$root" && bash ./path-overrides.sh apply 2>&1)"
    rc=$?
    set -e

    assert_exit "apply exit 0" 0 "$rc"
    local config
    config=$(root_config "$root")
    assert_contains "root config has BEGIN fence" "$BEGIN_FENCE" "$config"
    assert_contains "root config has END fence" "$END_FENCE" "$config"
    assert_contains "root config patches the core source" \
        "[patch.'https://gitlab.com/vauchi/core.git']" "$config"
    assert_contains "root config patches vauchi-core from the workspace root" \
        'vauchi-core = { path = "core/vauchi-core" }' "$config"
    assert_contains "root config patches vauchi-app" \
        'vauchi-app = { path = "core/vauchi-app" }' "$config"
    # e2e decodes signed OHTTP records with vauchi-protocol directly (#288);
    # unpatched, it would be a second copy beside core's local one.
    assert_contains "root config patches vauchi-protocol" \
        'vauchi-protocol = { path = "core/vauchi-protocol" }' "$config"
    assert_contains "root config patches the relay source" \
        "[patch.'https://gitlab.com/vauchi/relay.git']" "$config"
    assert_contains "root config patches vauchi-relay" \
        'vauchi-relay = { path = "relay" }' "$config"
    assert_not_contains "the removed Core hardware crate is not patched" \
        'vauchi-hardware' "$config"
    local d
    for d in $MANIFESTS; do
        assert_not_contains "$d/Cargo.toml carries no fence" "$BEGIN_FENCE" \
            "$(cat "$root/$d/Cargo.toml")"
    done
}

# ── 1b. A workspace without the relay gets no relay patch ─────────────
# A patch whose path does not exist makes every cargo call fail.
test_apply_omits_the_relay_patch_without_a_relay() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mkdir -p "$root/cli-display" "$root/tui-display" "$root/core/vauchi-core" \
             "$root/core/vauchi-app" "$root/core/vauchi-protocol"
    for d in cli-display tui-display; do
        printf '[package]\nname = "test-%s"\nversion = "0.1.0"\nedition = "2021"\n' "$d" \
            > "$root/$d/Cargo.toml"
    done
    cp "$SCRIPT" "$root/path-overrides.sh"
    chmod +x "$root/path-overrides.sh"

    set +e
    out="$(cd "$root" && bash ./path-overrides.sh apply 2>&1)"
    rc=$?
    set -e

    assert_exit "apply without a relay exit 0" 0 "$rc"
    assert_contains "core is patched" 'vauchi-app = { path = "core/vauchi-app" }' \
        "$(root_config "$root")"
    assert_not_contains "no relay patch without relay/" 'vauchi-relay' "$(root_config "$root")"
}

# ── 2. Apply is idempotent — re-running doesn't duplicate the region ──
test_apply_idempotent() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)

    local count
    count=$(grep -c "$BEGIN_FENCE" "$root/.cargo/config.toml")
    assert_exit "exactly one fence after double-apply" 1 "$count"
}

# ── 2b. Apply moves a block the old tool left in a manifest ───────────
# Workspaces set up before the move carry the fence in each consumer's
# Cargo.toml; left there it would shadow the root config and stay a
# do-not-commit hazard.
test_apply_migrates_manifest_blocks() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"
    cp "$root/cli/Cargo.toml" "$root/cli.before"
    printf '\n%s\n%s\n%s\n%s\n' "$BEGIN_FENCE — DO NOT COMMIT" \
        "[patch.'https://gitlab.com/vauchi/core.git']" \
        'vauchi-core = { path = "../core/vauchi-core" }' \
        "$END_FENCE" >> "$root/cli/Cargo.toml"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)

    if cmp -s "$root/cli.before" "$root/cli/Cargo.toml"; then
        printf '  PASS the old manifest block is gone, byte for byte\n'
        pass=$((pass + 1))
    else
        printf '  FAIL apply left the manifest changed\n' >&2
        fail=$((fail + 1))
    fi
    assert_contains "and the root config carries the patch" "$BEGIN_FENCE" \
        "$(root_config "$root")"
}

# ── 3. Clean removes the region, and the file when nothing else is in it ─
test_clean_removes_root_config() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    set +e
    out="$(cd "$root" && bash ./path-overrides.sh clean 2>&1)"
    rc=$?
    set -e

    assert_exit "clean exit 0" 0 "$rc"
    assert_exit "the generated config file is gone" 1 \
        "$([ -e "$root/.cargo/config.toml" ] && echo 0 || echo 1)"
    assert_exit "and its empty directory with it" 1 \
        "$([ -e "$root/.cargo" ] && echo 0 || echo 1)"
}

# ── 3b. Other settings in the root config survive apply and clean ─────
test_root_config_keeps_other_settings() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"
    mkdir -p "$root/.cargo"
    printf '%s\n' '[build]' 'rustflags = ["-D", "warnings"]' > "$root/.cargo/config.toml"
    cp "$root/.cargo/config.toml" "$root/config.before"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    assert_contains "apply keeps the other settings" 'rustflags' "$(root_config "$root")"
    assert_contains "apply adds the region" "$BEGIN_FENCE" "$(root_config "$root")"

    (cd "$root" && bash ./path-overrides.sh clean >/dev/null 2>&1)
    if cmp -s "$root/config.before" "$root/.cargo/config.toml"; then
        printf '  PASS apply→clean leaves the other settings byte for byte\n'
        pass=$((pass + 1))
    else
        printf '  FAIL apply→clean changed the root config\n' >&2
        fail=$((fail + 1))
    fi
}

# ── 4. Clean preserves user-authored Cargo.toml content ───────────────
test_clean_preserves_user_content() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    # Use printf to avoid heredoc indentation issues with set -e.
    printf '%s\n' \
        '[package]' \
        'name = "test-cli"' \
        'version = "0.1.0"' \
        'edition = "2021"' \
        '' \
        '[dependencies]' \
        'serde = "1"' \
        > "$root/cli/Cargo.toml"
    local before
    before=$(cat "$root/cli/Cargo.toml")

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    (cd "$root" && bash ./path-overrides.sh clean >/dev/null 2>&1)

    local after
    after=$(cat "$root/cli/Cargo.toml")
    # Compare line-for-line ignoring trailing whitespace
    if diff <(printf '%s' "$before") <(printf '%s' "$after") >/dev/null; then
        printf '  PASS user content preserved through apply→clean\n'
        pass=$((pass + 1))
    else
        printf '  FAIL user content changed by apply→clean\n' >&2
        printf '  diff:\n%s\n' "$(diff <(printf '%s' "$before") <(printf '%s' "$after"))" >&2
        fail=$((fail + 1))
    fi
}

# ── 5. Clean is idempotent — runs cleanly on a tree without fences ────
test_clean_idempotent() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    set +e
    out="$(cd "$root" && bash ./path-overrides.sh clean 2>&1)"
    rc=$?
    set -e

    assert_exit "clean on no-fence exit 0" 0 "$rc"
    assert_contains "clean reports nothing to strip" "Nothing to strip" "$out"
}

# ── 6. Apply removes legacy .cargo/config.toml from previous recipe ──
test_apply_removes_legacy_config() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    # Simulate the old (broken) layout
    mkdir -p "$root/cli/.cargo"
    printf '%s\n' \
        '# Auto-generated by: just setup-path-overrides' \
        "[patch.'https://gitlab.com/vauchi/core.git']" \
        'vauchi-core = { path = "../core/vauchi-core" }' \
        > "$root/cli/.cargo/config.toml"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)

    if [[ -f "$root/cli/.cargo/config.toml" ]]; then
        printf '  FAIL legacy .cargo/config.toml not removed\n' >&2
        fail=$((fail + 1))
    else
        printf '  PASS legacy .cargo/config.toml removed\n'
        pass=$((pass + 1))
    fi
}

# ── 7. Apply preserves a non-empty .cargo/config.toml (other settings) ─
test_apply_preserves_non_patch_config() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    # User has unrelated cargo settings
    mkdir -p "$root/cli/.cargo"
    printf '%s\n' \
        '[build]' \
        'rustflags = ["-D", "warnings"]' \
        > "$root/cli/.cargo/config.toml"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)

    if [[ -f "$root/cli/.cargo/config.toml" ]] \
       && grep -q "rustflags" "$root/cli/.cargo/config.toml"; then
        printf '  PASS non-patch config preserved\n'
        pass=$((pass + 1))
    else
        printf '  FAIL non-patch config dropped\n' >&2
        fail=$((fail + 1))
    fi
}

# ── 8. Status reports whether any consumer carries the fence ─────────
# `just git sync` branches on this exit code to decide whether to
# restore overrides it stripped for the pull, so the 1-when-absent case
# matters as much as the 0-when-present one.
test_status_tracks_fence() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    set +e
    (cd "$root" && bash ./path-overrides.sh status)
    local rc_clean=$?
    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    (cd "$root" && bash ./path-overrides.sh status)
    local rc_applied=$?
    (cd "$root" && bash ./path-overrides.sh clean >/dev/null 2>&1)
    (cd "$root" && bash ./path-overrides.sh status)
    local rc_stripped=$?
    set -e

    assert_exit "status exit 1 before apply" 1 "$rc_clean"
    assert_exit "status exit 0 after apply" 0 "$rc_applied"
    assert_exit "status exit 1 after clean" 1 "$rc_stripped"
}

# ── 9. Unknown subcommand exits 2 (usage error) ──────────────────────
test_unknown_subcommand() {
    set +e
    out="$(bash "$SCRIPT" frobnicate 2>&1)"
    rc=$?
    set -e
    assert_exit "unknown subcommand exit 2" 2 "$rc"
    assert_contains "usage hint shown" "Usage:" "$out"
}

# ── 10. clean --restore-lock reverts apply's Cargo.lock churn ────────
# Stripping the fence alone leaves Cargo.lock rewritten to local paths,
# which is enough to make `pull --rebase --autostash` fail to pop once
# main moves the lock. Plain `clean` must keep its narrower contract.
test_clean_restore_lock() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    local repo="$root/cli"
    git -C "$repo" init -q
    printf 'committed-lock\n' > "$repo/Cargo.lock"
    git -C "$repo" add Cargo.toml Cargo.lock
    git -C "$repo" -c user.email=t@t -c user.name=t commit -qm init

    # Simulate apply: the region in the root config + rewritten Cargo.lock.
    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    printf 'rewritten-by-apply\n' > "$repo/Cargo.lock"

    (cd "$root" && bash ./path-overrides.sh clean >/dev/null 2>&1)
    assert_contains "plain clean leaves Cargo.lock churn" \
        'rewritten-by-apply' "$(cat "$repo/Cargo.lock")"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    printf 'rewritten-by-apply\n' > "$repo/Cargo.lock"

    (cd "$root" && bash ./path-overrides.sh clean --restore-lock >/dev/null 2>&1)
    assert_contains "clean --restore-lock reverts Cargo.lock" \
        'committed-lock' "$(cat "$repo/Cargo.lock")"
    assert_not_contains "clean --restore-lock still removes the region" \
        "$BEGIN_FENCE" "$(root_config "$root")"
}

# ── 11. apply→clean restores Cargo.toml byte for byte ────────────────
# Test 4 compares through $(cat), which drops trailing newlines, so it
# passed while every clean left an extra blank line at end of file.
test_clean_round_trip_is_byte_exact() {
    local root
    root="$(mktemp -d)"
    trap 'rm -rf "$root"' RETURN
    mk_workspace "$root"

    printf '[package]\nname = "test-cli"\n' > "$root/cli/Cargo.toml"
    printf '[package]\nname = "test-tui"\n\n' > "$root/tui/Cargo.toml"
    cp "$root/cli/Cargo.toml" "$root/cli.before"
    cp "$root/tui/Cargo.toml" "$root/tui.before"
    cp "$root/linux-app/Cargo.toml" "$root/linux-app.before"

    (cd "$root" && bash ./path-overrides.sh apply >/dev/null 2>&1)
    (cd "$root" && bash ./path-overrides.sh clean >/dev/null 2>&1)

    local ending
    for ending in cli tui linux-app; do
        if cmp -s "$root/$ending.before" "$root/$ending/Cargo.toml"; then
            printf '  PASS apply→clean is byte-exact (%s)\n' "$ending"
            pass=$((pass + 1))
        else
            printf '  FAIL apply→clean changed bytes (%s): %d → %d\n' "$ending" \
                "$(wc -c < "$root/$ending.before")" \
                "$(wc -c < "$root/$ending/Cargo.toml")" >&2
            fail=$((fail + 1))
        fi
    done
}

# ── Run all ───────────────────────────────────────────────────────────

echo "── path-overrides.sh tests ──"
test_apply_writes_root_config
test_apply_omits_the_relay_patch_without_a_relay
test_apply_idempotent
test_apply_migrates_manifest_blocks
test_clean_removes_root_config
test_root_config_keeps_other_settings
test_clean_preserves_user_content
test_clean_idempotent
test_apply_removes_legacy_config
test_apply_preserves_non_patch_config
test_status_tracks_fence
test_clean_restore_lock
test_clean_round_trip_is_byte_exact
test_unknown_subcommand

echo ""
echo "── results: $pass pass, $fail fail ──"
[[ "$fail" == 0 ]]
