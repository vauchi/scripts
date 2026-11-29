#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Blocking checks for adr-constraints.md rules that a grep can decide
# (SC-64, private#972). Usage: check-adr-constraints.sh <core-checkout>
#
# Rules checked in the core crates' production code (`*/src`, Cargo.toml):
#   - no Platform trait in core (ADR-030/031)
#   - hardware depends on Core, never the reverse (owner 2026-10-30, #957)
#   - no hardware trait or mock hardware type in core (ADR-031, ADR-077);
#     a strategy seam's double such as MockProximityVerifier is not hardware
#   - no Transport generic on the user-facing Vauchi and AppEngine (ADR-030)
#   - Core never calls hardware: no core manifest names an OS hardware crate
#     (ADR-030/031, ADR-077)
#   - vauchi-core never depends on vauchi-app, not even for its tests: the
#     crates form a strict chain, so a change to vauchi-app never reaches
#     vauchi-core's build or tests (vauchi/private#1230)
# And in every project .rs file, tests included, because tests are where mocks live:
#   - never mock crypto (ADR-002): no Mock/Fake/Stub/Dummy crypto type and no
#     hand-written impl of a crypto trait; a storage or relay double is fine
# And in every test file whose path names the exchange (`*/tests/*exchange*.rs`):
#   - exchange tests are pure input/output (ADR-031): no Mock/Fake/Stub/Dummy
#     type is defined and no trait is implemented for one. Using the
#     library's own strategy seam, MockProximityVerifier, is not a definition
#
# Exits 1 naming each broken rule; exits 1 when the checkout is missing,
# so a wrong path cannot pass as "clean".

set -euo pipefail

CORE="${1:-}"
if [ -z "$CORE" ] || [ ! -d "$CORE" ]; then
    echo "check-adr-constraints: no core checkout at '${CORE}'" >&2
    exit 1
fi
CORE=$(cd -- "$CORE" && pwd -P)
scan_dir=$(mktemp -d "${TMPDIR:-/tmp}/vauchi-adr.XXXXXX")
trap 'rm -rf "$scan_dir"' EXIT

# CI restores dependency caches beside project files; tracked sources must
# still be checked even when their paths also match repository ignores (#773).
if [ -e "$CORE/.git" ] || [ -L "$CORE/.git" ]; then
    if ! git -C "$CORE" ls-files --cached --others --exclude-standard -z > "$scan_dir/files"; then
        echo "check-adr-constraints: unable to enumerate project files" >&2
        exit 1
    fi
else
    if ! (cd -- "$CORE" && find . \( -name .git -o -name .cargo -o -name target \) -type d -prune \
        -o \( -type f -o -type l \) -print0) > "$scan_dir/files"; then
        echo "check-adr-constraints: unable to enumerate exported project files" >&2
        exit 1
    fi
fi

HARDWARE_WORDS='Ble|BLE|Nfc|NFC|Accelerometer|Camera|Audio|Location|Biometric|Usb|USB|Wifi|WiFi'
HARDWARE_ROLES='Backend|Verifier|Driver|Port|Adapter|Hardware'
HARDWARE_CRATES='vauchi-hardware|vauchi-linux-hw|linux-hw|apple-hw|android-hw|windows-hw'
# BLE, NFC and smart cards, camera, audio, USB, serial, GPIO and input.
OS_HARDWARE_CRATES='btleplug|bluer|bluez-async|nfc1|pcsc|nokhwa|v4l|opencv|cpal|rodio|rusb|nusb|hidapi|serialport|rppal|evdev|objc2-core-bluetooth|objc2-av-foundation'
CRYPTO_WORDS='Cipher|Aead|Signer|Signature|Signing|Kdf|Hkdf|Hasher|Hash|Rng|Crypto|Encrypt|Decrypt|Ratchet|Seal|Keypair|KeyPair|Kem'
CRYPTO_TRAITS='RngCore|CryptoRng|CryptoRngCore|Signer|Verifier|Aead|AeadInPlace|AeadCore|KeyInit|Digest|Mac'

TEST_DOUBLE_PREFIXES='Mock|Fake|Stub|Dummy'

failures=0
report() {
    rule="$1"; hits="$2"
    [ -n "$hits" ] || return 0
    failures=$((failures + 1))
    printf 'adr-constraints: %s\n%s\n\n' "$rule" "$hits" >&2
}

scan() {
    local scope="$1" pattern="$2" path file status
    while IFS= read -r -d '' path; do
        file="$CORE/${path#./}"
        case "$scope" in
            production) case "/${path#./}" in */src/*.rs) ;; *) continue ;; esac ;;
            manifests) case "$file" in */Cargo.toml) ;; *) continue ;; esac ;;
            core-manifest) [ "$file" = "$CORE/vauchi-core/Cargo.toml" ] || continue ;;
            rust) case "$file" in *.rs) ;; *) continue ;; esac ;;
            exchange-tests) case "/${path#./}" in */tests/*exchange*.rs) ;; *) continue ;; esac ;;
        esac
        if grep -H -n -E -- "$pattern" "$file"; then
            :
        else
            status=$?
            [ "$status" -eq 1 ] || return 1
        fi
    done < "$scan_dir/files"
}

check() {
    local rule="$1" scope="$2" pattern="$3" hits
    if ! scan "$scope" "$pattern" > "$scan_dir/hits"; then
        printf 'check-adr-constraints: source scan failed for %s\n' "$rule" >&2
        exit 1
    fi
    hits=$(cat "$scan_dir/hits")
    report "$rule" "$hits"
}

check "no Platform trait in core (ADR-030/031)" production \
    '(^|[^A-Za-z0-9_])trait[[:space:]]+Platform([^A-Za-z0-9_]|$)'

check "hardware depends on Core, never the reverse (#957): a core crate names a hardware crate" manifests \
    "^[[:space:]]*($HARDWARE_CRATES)[[:space:]]*=|package[[:space:]]*=[[:space:]]*\"($HARDWARE_CRATES)\""

check "vauchi-core never depends on vauchi-app, not even for its tests (#1230)" core-manifest \
    '^[[:space:]]*vauchi-app[[:space:]]*[.=]|package[[:space:]]*=[[:space:]]*"vauchi-app"'

check "no hardware trait or mock hardware type in core (ADR-031, ADR-077)" production \
    "pub[[:space:]]+(trait|struct)[[:space:]]+(Mock)?($HARDWARE_WORDS)[A-Za-z0-9_]*($HARDWARE_ROLES)([^A-Za-z0-9_]|$)"

check "no Transport generic on user-facing types (ADR-030): Vauchi and AppEngine take no type parameter" production \
    'pub[[:space:]]+struct[[:space:]]+(Vauchi|AppEngine)[[:space:]]*<'

check "Core never calls hardware (ADR-030/031, ADR-077): a core crate names an OS hardware crate" manifests \
    "^[[:space:]]*($OS_HARDWARE_CRATES)[[:space:]]*=|package[[:space:]]*=[[:space:]]*\"($OS_HARDWARE_CRATES)\""

check "never mock crypto (ADR-002): use real crypto operations" rust \
    "(struct|enum)[[:space:]]+(Mock|Fake|Stub|Dummy)[A-Za-z0-9_]*($CRYPTO_WORDS)|impl([[:space:]]*<[^>]*>)?[[:space:]]+([A-Za-z0-9_]+::)*($CRYPTO_TRAITS)([[:space:]]*<[^>]*>)?[[:space:]]+for[[:space:]]"

check "exchange tests are pure input/output: events in, commands out, no double of a trait (ADR-031)" exchange-tests \
    "(struct|enum|trait)[[:space:]]+($TEST_DOUBLE_PREFIXES)[A-Za-z0-9_]*|impl([[:space:]]*<[^>]*>)?[[:space:]]+[^{;]*[[:space:]]for[[:space:]]+($TEST_DOUBLE_PREFIXES)[A-Za-z0-9_]*"

if [ "$failures" -gt 0 ]; then
    echo "check-adr-constraints: $failures rule(s) broken; see _private/.claude/rules/adr-constraints.md" >&2
    exit 1
fi
echo "check-adr-constraints: clean"
