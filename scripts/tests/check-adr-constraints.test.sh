#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Sentinel suite for check-adr-constraints.sh: each rule passes on a clean
# core tree and fails, naming the rule, on a seeded violation (CC-27).
# Builds throwaway core trees; no dependency on the live one.

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/check-adr-constraints.sh"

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

# A core tree with one crate and a clean source file.
make_core() {
    core="$(mktemp -d)"
    mkdir -p "$core/vauchi-core/src"
    printf '[package]\nname = "vauchi-core"\n\n[dependencies]\nzeroize = "1"\n' \
        > "$core/vauchi-core/Cargo.toml"
    printf 'pub trait ProximityVerifier {}\npub struct MockProximityVerifier;\n' \
        > "$core/vauchi-core/src/lib.rs"
    printf '%s' "$core"
}
rc() { "$SCRIPT" "$1" >/dev/null 2>&1; printf '%s' "$?"; }
says() { "$SCRIPT" "$1" 2>&1 | grep -c -- "$2"; }

core=$(make_core)
assert_eq "clean tree passes" "0" "$(rc "$core")"
rm -rf "$core"

core=$(make_core)
printf 'pub trait Platform {\n    fn now(&self) -> u64;\n}\n' > "$core/vauchi-core/src/platform.rs"
assert_eq "a Platform trait fails" "1" "$(rc "$core")"
assert_eq "it names the Platform rule" "1" "$(says "$core" "no Platform trait")"
rm -rf "$core"

for crate in vauchi-hardware vauchi-linux-hw; do
    core=$(make_core)
    printf '%s = { path = "../x" }\n' "$crate" >> "$core/vauchi-core/Cargo.toml"
    assert_eq "a core dependency on $crate fails" "1" "$(rc "$core")"
    assert_eq "it names the dependency rule for $crate" "1" \
        "$(says "$core" "hardware depends on Core")"
    rm -rf "$core"
done

for item in "pub trait AccelerometerBackend: Send {}" \
    "pub struct MockBLEVerifier { d: f32 }" \
    "pub trait NfcAdapter {}"; do
    core=$(make_core)
    printf '%s\n' "$item" > "$core/vauchi-core/src/hw.rs"
    assert_eq "'$item' fails" "1" "$(rc "$core")"
    assert_eq "it names the hardware-type rule for '$item'" "1" \
        "$(says "$core" "no hardware trait or mock")"
    rm -rf "$core"
done

core=$(make_core)
printf 'pub struct Vauchi {\n    sync: Box<dyn Transport>,\n}\n' > "$core/vauchi-core/src/api.rs"
assert_eq "Vauchi without a type parameter passes" "0" "$(rc "$core")"
rm -rf "$core"

for item in "pub struct Vauchi<T: Transport> {" "pub struct AppEngine<T> {"; do
    core=$(make_core)
    printf '%s\n}\n' "$item" > "$core/vauchi-core/src/api.rs"
    assert_eq "'$item' fails" "1" "$(rc "$core")"
    assert_eq "it names the Transport rule for '$item'" "1" \
        "$(says "$core" "no Transport generic")"
    rm -rf "$core"
done

core=$(make_core)
mkdir -p "$core/vauchi-core/tests"
printf 'pub trait Platform {}\npub struct MockBLEVerifier;\n' \
    > "$core/vauchi-core/tests/fixture.rs"
assert_eq "test code is not production code" "0" "$(rc "$core")"
rm -rf "$core"

for crate in btleplug cpal nokhwa pcsc; do
    core=$(make_core)
    printf '%s = "1"\n' "$crate" >> "$core/vauchi-core/Cargo.toml"
    assert_eq "a core dependency on the OS hardware crate $crate fails" "1" "$(rc "$core")"
    assert_eq "it names the never-calls-hardware rule for $crate" "1" \
        "$(says "$core" "Core never calls hardware")"
    rm -rf "$core"
done

for section in dependencies dev-dependencies; do
    core=$(make_core)
    printf '\n[%s]\nvauchi-app = { workspace = true }\n' "$section" >> "$core/vauchi-core/Cargo.toml"
    assert_eq "vauchi-core naming vauchi-app in [$section] fails" "1" "$(rc "$core")"
    assert_eq "it names the strict-chain rule for [$section]" "1" \
        "$(says "$core" "vauchi-core never depends on vauchi-app")"
    rm -rf "$core"
done

core=$(make_core)
printf '\n[dev-dependencies]\nvauchi-core-testkit = { workspace = true }\nvauchi-app-free = "1"\n' \
    >> "$core/vauchi-core/Cargo.toml"
mkdir -p "$core/vauchi-app"
printf '[package]\nname = "vauchi-app"\n\n[dependencies]\nvauchi-core = { workspace = true }\n' \
    > "$core/vauchi-app/Cargo.toml"
assert_eq "the testkit, a look-alike name, and app depending on core pass" "0" "$(rc "$core")"
rm -rf "$core"

core=$(make_core)
printf 'cpal-free = "1"\nzbus = "4"\n' >> "$core/vauchi-core/Cargo.toml"
assert_eq "a crate whose name only starts like a hardware crate passes" "0" "$(rc "$core")"
rm -rf "$core"

for item in "struct MockCipher;" "pub struct FakeSigner { k: [u8; 32] }" \
    "struct StubRng(u64);" "impl RngCore for CountingRng {" \
    "impl Aead for NullAead {"; do
    core=$(make_core)
    mkdir -p "$core/vauchi-core/tests"
    printf '%s\n' "$item" > "$core/vauchi-core/tests/crypto_tests.rs"
    assert_eq "'$item' in a test fails" "1" "$(rc "$core")"
    assert_eq "it names the no-crypto-mock rule for '$item'" "1" \
        "$(says "$core" "never mock crypto")"
    rm -rf "$core"
done

core=$(make_core)
mkdir -p "$core/vauchi-core/tests"
printf 'pub struct FakeKeychain { items: Vec<u8> }\nstruct MockRelay;\n' \
    > "$core/vauchi-core/tests/support.rs"
assert_eq "a storage or relay double is not a crypto mock" "0" "$(rc "$core")"
rm -rf "$core"

assert_eq "a missing directory fails rather than passing" "1" "$(rc /nonexistent/core)"

make_git_core() {
    core=$(make_core)
    git -C "$core" init --quiet
    printf '.cargo/\nignored-cache/\ntarget/\n' > "$core/.gitignore"
    git -C "$core" add .
    printf '%s' "$core"
}

for mode in checkout export; do
    if [ "$mode" = checkout ]; then core=$(make_git_core); else core=$(make_core); fi
    mkdir -p "$core/.cargo/registry/dependency/src" "$core/target/generated/src"
    printf 'struct MockCipher;\nimpl RngCore for DependencyRng {}\npub trait Platform {}\n' \
        > "$core/.cargo/registry/dependency/src/lib.rs"
    printf '[dependencies]\ncpal = "1"\nvauchi-hardware = "1"\n' \
        > "$core/.cargo/registry/dependency/Cargo.toml"
    printf 'struct FakeSigner;\n' > "$core/target/generated/src/lib.rs"
    assert_eq "$mode ignores dependency and build caches" "0" "$(rc "$core")"
    rm -rf "$core"
done

core=$(make_git_core)
mkdir -p "$core/ignored-cache/crate/src" "$core/vauchi-core/tests"
printf 'struct FakeSigner;\n' > "$core/ignored-cache/crate/src/lib.rs"
assert_eq "checkout follows repository cache ignores" "0" "$(rc "$core")"
printf 'struct MockCipher;\n' > "$core/vauchi-core/tests/local.rs"
assert_eq "untracked project crypto violations still fail" "1" "$(rc "$core")"
assert_eq "untracked project violation names the crypto rule" "1" "$(says "$core" 'never mock crypto')"
rm -rf "$core"

core=$(make_git_core)
mkdir -p "$core/.cargo/authored/src"
printf 'struct MockCipher;\n' > "$core/.cargo/authored/src/lib.rs"
git -C "$core" add -f .cargo/authored/src/lib.rs
assert_eq "tracked code cannot hide behind a cache ignore" "1" "$(rc "$core")"
assert_eq "tracked ignored code names the crypto rule" "1" "$(says "$core" 'never mock crypto')"
rm -rf "$core"

core=$(make_git_core)
mkdir -p "$core/vauchi-core/src/names with spaces"
printf 'pub trait Platform {}\n' > "$core/vauchi-core/src/names with spaces/a|b.rs"
assert_eq "unusual source filenames preserve production checks" "1" "$(rc "$core")"
assert_eq "unusual source filename names the Platform rule" "1" "$(says "$core" 'no Platform trait')"
rm -rf "$core"

# Exchange tests are pure input/output: events in, commands out (ADR-031).
# A test that defines its own double of a trait is no longer that.
for seeded in \
    'struct MockTransport;' \
    'pub(crate) struct FakeBleLink { sent: Vec<u8> }' \
    'enum StubRadio { On, Off }' \
    'trait DummyChannel { fn send(&self); }' \
    'impl Transport for MockTransport {}' \
    'impl<T: Clone> exchange::Channel<T> for FakeBleLink {}'; do
    for file in vauchi-core/tests/it/exchange_session_tests.rs \
        vauchi-app/tests/it/ble_exchange_wiring_tests.rs \
        vauchi-app/tests/steps/exchange.rs; do
        core=$(make_core)
        mkdir -p "$core/$(dirname "$file")"
        printf '%s\n' "$seeded" > "$core/$file"
        assert_eq "an exchange test defining a double fails: $seeded in $file" "1" "$(rc "$core")"
        assert_eq "it names the exchange-test rule" "1" "$(says "$core" 'exchange tests are pure input/output')"
        rm -rf "$core"
    done
done

core=$(make_core)
mkdir -p "$core/vauchi-core/tests/it"
printf 'use vauchi_core::exchange::MockProximityVerifier;\nfn verifier() -> MockProximityVerifier { MockProximityVerifier::success() }\n' \
    > "$core/vauchi-core/tests/it/exchange_session_tests.rs"
assert_eq "an exchange test using the library's proximity seam passes" "0" "$(rc "$core")"
rm -rf "$core"

core=$(make_core)
mkdir -p "$core/vauchi-core/tests/it"
printf 'struct MockRevocationSender;\nimpl RevocationSender for MockRevocationSender {}\n' \
    > "$core/vauchi-core/tests/it/device_revocation_tests.rs"
assert_eq "a double in a test that is not an exchange test passes" "0" "$(rc "$core")"
rm -rf "$core"

core=$(make_core)
mkdir -p "$core/vauchi-core/src/exchange"
printf 'struct MockTransport;\n' > "$core/vauchi-core/src/exchange/session.rs"
assert_eq "production exchange code is the other rules' business" "0" "$(rc "$core")"
rm -rf "$core"

for mode in checkout export; do
    parent=$(mktemp -d)
    mkdir -p "$parent/src"
    if [ "$mode" = checkout ]; then core=$(make_git_core); else core=$(make_core); fi
    mv "$core" "$parent/src/core"
    core="$parent/src/core"
    mkdir -p "$core/vauchi-core/tests"
    printf 'pub trait Platform {}\n' > "$core/vauchi-core/tests/support.rs"
    assert_eq "$mode production scope ignores checkout ancestors named src" "0" "$(rc "$core")"
    rm -rf "$parent"
done

for backend in git grep find; do
    if [ "$backend" = find ]; then core=$(make_core); else core=$(make_git_core); fi
    tools=$(mktemp -d)
    printf '#!/bin/sh\nexit 2\n' > "$tools/$backend"
    chmod +x "$tools/$backend"
    result=0
    output=$(PATH="$tools:$PATH" "$SCRIPT" "$core" 2>&1) || result=$?
    assert_eq "failed $backend backend fails validation" "1" "$result"
    clean=0
    case "$output" in *'check-adr-constraints: clean'*) clean=1 ;; esac
    assert_eq "failed $backend backend never reports clean" "0" "$clean"
    rm -rf "$tools" "$core"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
