#!/bin/sh
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# check-step-vocabulary.sh: a Gherkin step states what a person does or
# sees in domain words and names no presentation term (ADR-078 item 14,
# vauchi/private#1470). Each case seeds one violation, or one line the
# check has to leave alone. RUN_SH picks the shell that runs the check
# (sh by default; dash and busybox sh are the other targets).
set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/check-step-vocabulary.sh"
RUN_SH="${RUN_SH:-sh}"
pass=0
fail=0
cases=0
work="$(mktemp -d)"
trap 'chmod -R u+rwx "$work" 2>/dev/null; rm -rf "$work"' EXIT

assert_eq() {
    name="$1"; want="$2"; got="$3"
    if [ "$want" = "$got" ]; then
        pass=$((pass + 1)); printf '  PASS %s\n' "$name"
    else
        fail=$((fail + 1))
        printf '  FAIL %s\n    want: %s\n    got:  %s\n' "$name" "$want" "$got" >&2
    fi
}

count() { # $1=fixed string $2=text → number of lines holding it
    printf '%s\n' "$2" | grep -cF -- "$1"
}

new_case() { # sets $dir to a fresh directory
    cases=$((cases + 1))
    dir="$work/case$cases"
    mkdir -p "$dir"
}

run() { # $1=directory to run in, then the check's arguments → rc, out
    in_dir="$1"; shift
    out="$(cd "$in_dir" && $RUN_SH "$SCRIPT" "$@" 2>&1)"; rc=$?
}

TERMS="$work/terms.txt"
printf '# terms for the test\ntap\nscreen\n\n' > "$TERMS"

# ── a feature in domain words passes ──────────────────────────────────
new_case
cat > "$dir/contacts.feature" <<'EOF'
Feature: Contacts
  Scenario: Alice adds Bob
    Given Alice has met Bob
    When Alice scans Bob's QR
    Then Alice has Bob as a contact
EOF
run "$dir" --terms "$TERMS" .
assert_eq "clean feature: exit 0" "0" "$rc"
assert_eq "clean feature: no hit printed" "0" "$(count '.feature:' "$out")"

# ── a step naming a listed term fails and is named ────────────────────
new_case
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Alice opens the exchange
    Given Alice has met Bob
    When Alice opens the exchange screen
    Then Alice sees Bob's QR
EOF
run "$dir" --terms "$TERMS" .
assert_eq "term in a When step: exit 1" "1" "$rc"
assert_eq "term in a When step: names file, line and term" "1" \
    "$(count 'exchange.feature:4: screen' "$out")"
assert_eq "term in a When step: names the reason and the fix" "1" \
    "$(count 'presentation term' "$out")"

# ── whole word, case-insensitive, on every step keyword ───────────────
new_case
cat > "$dir/words.feature" <<'EOF'
Feature: Words
  Scenario: Matching
    Given the Screen lists Bob
    And Alice can TAP to accept
    But the tap-to-share hint stays
    Then Alice keeps a screenshot
    When Alice taps twice
EOF
run "$dir" --terms "$TERMS" .
assert_eq "word forms: exit 1" "1" "$rc"
assert_eq "word forms: Given, capitalised term is a hit" "1" \
    "$(count 'words.feature:3: screen' "$out")"
assert_eq "word forms: And, upper-case term is a hit" "1" \
    "$(count 'words.feature:4: tap' "$out")"
assert_eq "word forms: But, a term inside a hyphenated word is a hit" "1" \
    "$(count 'words.feature:5: tap' "$out")"
assert_eq "word forms: a longer word holding the term is no hit" "0" \
    "$(count 'words.feature:6:' "$out")"
assert_eq "word forms: an unlisted form is no hit" "0" \
    "$(count 'words.feature:7:' "$out")"

# ── comments, tags, titles and tables are not steps ───────────────────
new_case
cat > "$dir/titles.feature" <<'EOF'
@screen @tap
Feature: The tap screen
  The screen description is prose, not a step.

  # When Alice opens the screen, she sees the tap target
  Background: The screen is ready
    Given Alice has met Bob

  @tap
  Scenario Outline: Alice taps nothing on the screen
    Given Alice has met <name>
    Examples: tap and screen
      | name   | view   |
      | Bob    | screen |
EOF
run "$dir" --terms "$TERMS" .
assert_eq "comment, tag, title, description, table: exit 0" "0" "$rc"

# ── a baselined hit passes, and keeps passing when the step moves ─────
new_case
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Alice opens the exchange
    Given Alice has met Bob
    When Alice opens the exchange screen
EOF
cat > "$dir/vocab.baseline" <<'EOF'
# Steps that named a presentation term when the lint arrived.

exchange.feature: screen: When Alice opens the exchange screen
EOF
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "baselined hit: exit 0" "0" "$rc"
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Alice opens the exchange
    Given Alice has met Bob
    And Bob has met Alice
    When Alice opens the exchange screen
EOF
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "baselined hit two lines lower: exit 0" "0" "$rc"

# ── a new hit beside a baselined one fails, naming only the new one ───
printf '    Then Alice can tap the result\n' >> "$dir/exchange.feature"
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "new hit beside a baselined one: exit 1" "1" "$rc"
assert_eq "new hit beside a baselined one: names the new one" "1" \
    "$(count 'exchange.feature:6: tap' "$out")"
assert_eq "new hit beside a baselined one: not the baselined one" "0" \
    "$(count 'exchange.feature:5: screen' "$out")"

# ── a second copy of a baselined step is a new hit ────────────────────
new_case
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Once
    When Alice opens the exchange screen
  Scenario: Twice
    When Alice opens the exchange screen
EOF
printf 'exchange.feature: screen: When Alice opens the exchange screen\n' > "$dir/vocab.baseline"
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "baseline holds one copy, the feature two: exit 1" "1" "$rc"
assert_eq "baseline holds one copy, the feature two: names the second" "1" \
    "$(count 'exchange.feature:5: screen' "$out")"

# ── a baseline entry that no longer matches fails: it may only shrink ─
new_case
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Alice opens the exchange
    When Alice opens the exchange
EOF
printf 'exchange.feature: screen: When Alice opens the exchange screen\n' > "$dir/vocab.baseline"
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "stale baseline entry: exit 1" "1" "$rc"
assert_eq "stale baseline entry: names the entry" "1" \
    "$(count 'exchange.feature: screen: When Alice opens the exchange screen' "$out")"
assert_eq "stale baseline entry: says the baseline may only shrink" "1" \
    "$(count 'only shrink' "$out")"

# ── --print-baseline writes a baseline the check accepts ──────────────
new_case
cat > "$dir/exchange.feature" <<'EOF'
Feature: Exchange
  Scenario: Alice opens the exchange
    When Alice opens the exchange screen
    Then Alice can tap Bob's QR
EOF
run "$dir" --terms "$TERMS" --print-baseline .
assert_eq "--print-baseline: exit 0" "0" "$rc"
printf '%s\n' "$out" > "$dir/vocab.baseline"
run "$dir" --terms "$TERMS" --baseline vocab.baseline .
assert_eq "--print-baseline output as the baseline: exit 0" "0" "$rc"

# ── the shipped term list: the owner's terms, without press/page/tab ──
new_case
cat > "$dir/shipped.feature" <<'EOF'
Feature: Shipped terms
  Scenario: Shipped
    When Alice presses the button on the next page tab
    Then a toast confirms it
EOF
run "$dir" .
assert_eq "shipped terms: exit 1" "1" "$rc"
assert_eq "shipped terms: button is a hit" "1" "$(count 'shipped.feature:3: button' "$out")"
assert_eq "shipped terms: toast is a hit" "1" "$(count 'shipped.feature:4: toast' "$out")"
assert_eq "shipped terms: press, page and tab are not" "2" "$(count 'shipped.feature:' "$out")"

# ── input the check cannot read does not pass ─────────────────────────
new_case
cat > "$dir/contacts.feature" <<'EOF'
Feature: Contacts
  Scenario: Alice adds Bob
    Given Alice has met Bob
EOF
run "$dir" --terms "$TERMS" missing-dir
assert_eq "missing input path: exit 2" "2" "$rc"
run "$dir" --terms "$TERMS" --baseline missing.baseline .
assert_eq "missing baseline file: exit 2" "2" "$rc"
run "$dir" --terms "$work/missing-terms.txt" .
assert_eq "missing term list: exit 2" "2" "$rc"
printf '# only a comment\n\n' > "$dir/empty-terms.txt"
run "$dir" --terms empty-terms.txt .
assert_eq "term list without a term: exit 2" "2" "$rc"
printf 'tap the\n' > "$dir/bad-terms.txt"
run "$dir" --terms bad-terms.txt .
assert_eq "term list entry that is not one word: exit 2" "2" "$rc"
mkdir -p "$dir/empty"
run "$dir" --terms "$TERMS" empty
assert_eq "directory without a .feature file: exit 2" "2" "$rc"
run "$dir" --terms "$TERMS"
assert_eq "no input path: exit 2" "2" "$rc"
run "$dir" --terms "$TERMS" --bogus .
assert_eq "unknown option: exit 2" "2" "$rc"
if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$dir/contacts.feature"
    run "$dir" --terms "$TERMS" .
    assert_eq "unreadable .feature file: exit 2" "2" "$rc"
    chmod 644 "$dir/contacts.feature"
fi

echo ""
echo "check-step-vocabulary: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
