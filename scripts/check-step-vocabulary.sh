#!/bin/sh
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# check-step-vocabulary.sh — a Gherkin step states what a person does or
# sees in domain words and names no presentation term (ADR-078 item 14,
# vauchi/private#1470). The terms live in check-step-vocabulary.terms.txt.
#
# Usage:
#   check-step-vocabulary.sh [--terms <file>] [--baseline <file>] <path>...
#   check-step-vocabulary.sh [--terms <file>] --print-baseline <path>...
#
# <path> is a .feature file or a directory searched for them. Run it from
# the features root with "." so the paths match the baseline's.
#
# Each hit prints as "<file>:<line>: <term>". A baseline entry is
# "<file>: <term>: <step text>", keyed on the text so that it survives the
# step moving; a step held twice needs two entries. The baseline may only
# shrink: an entry no step matches any more fails until it is deleted.
#
# Exit: 0 clean, 1 a new hit or a stale baseline entry, 2 the check cannot
#       decide (bad usage, unreadable input, no term, no .feature file).

set -u
LC_ALL=C
export LC_ALL

die() { echo "step-vocabulary: $*" >&2; exit 2; }

usage="usage: check-step-vocabulary.sh [--terms <file>] [--baseline <file> | --print-baseline] <path>..."
terms_file="$(cd "$(dirname "$0")" && pwd)/check-step-vocabulary.terms.txt"
baseline=""
print_baseline=0
while [ $# -gt 0 ]; do
    case "$1" in
        --terms)
            [ $# -ge 2 ] || die "$usage"
            terms_file="$2"; shift 2 ;;
        --baseline)
            [ $# -ge 2 ] || die "$usage"
            baseline="$2"; shift 2 ;;
        --print-baseline)
            print_baseline=1; shift ;;
        --) shift; break ;;
        -*) die "unknown option $1; $usage" ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || die "$usage"

[ -f "$terms_file" ] && [ -r "$terms_file" ] || die "cannot read the term list $terms_file"
terms=""
while IFS= read -r term || [ -n "$term" ]; do
    case "$term" in ''|'#'*) continue ;; esac
    case "$term" in
        *[!a-zA-Z]*) die "term list entry '$term' is not one word ($terms_file)" ;;
    esac
    terms="$terms $term"
done < "$terms_file"
[ -n "$terms" ] || die "the term list $terms_file holds no term"

work="$(mktemp -d)" || die "cannot create a scratch directory"
trap 'rm -rf "$work"' EXIT

: > "$work/files"
for path in "$@"; do
    if [ -d "$path" ]; then
        find "$path" -type f -name '*.feature' > "$work/found" || die "cannot search $path"
        [ -s "$work/found" ] || die "no .feature file under $path"
        cat "$work/found" >> "$work/files"
    elif [ -f "$path" ]; then
        printf '%s\n' "$path" >> "$work/files"
    else
        die "no such file or directory: $path"
    fi
done
sort -o "$work/files" "$work/files"

# One record per hit: file, line, term and step text, tab-separated.
: > "$work/hits"
while IFS= read -r file; do
    [ -r "$file" ] || die "cannot read $file"
    awk -v name="${file#./}" -v terms="$terms" '
        BEGIN { n = split(tolower(terms), t, " "); for (i = 1; i <= n; i++) listed[t[i]] = 1 }
        { sub(/\r$/, "") }
        /^[ \t]*(Given|When|Then|And|But)[ \t]/ {
            text = $0
            sub(/^[ \t]+/, "", text); sub(/[ \t]+$/, "", text)
            words = tolower(text)
            gsub(/[^a-z0-9_]+/, " ", words)
            m = split(words, w, " ")
            split("", seen)
            for (j = 1; j <= m; j++) {
                if ((w[j] in listed) && !(w[j] in seen)) {
                    seen[w[j]] = 1
                    printf "%s\t%d\t%s\t%s\n", name, FNR, w[j], text
                }
            }
        }
    ' "$file" >> "$work/hits" || die "cannot scan $file"
done < "$work/files"

if [ "$print_baseline" -eq 1 ]; then
    awk -F '\t' '{ printf "%s: %s: %s\n", $1, $3, $4 }' "$work/hits"
    exit 0
fi

: > "$work/base"
if [ -n "$baseline" ]; then
    [ -f "$baseline" ] && [ -r "$baseline" ] || die "cannot read the baseline $baseline"
    awk '{ sub(/\r$/, ""); sub(/[ \t]+$/, "") } !/^(#|$)/' "$baseline" > "$work/base" \
        || die "cannot read the baseline $baseline"
fi

# Each baseline entry covers one hit with its key; hits beyond the entries
# are new, entries beyond the hits are stale.
awk -F '\t' -v base="$work/base" -v new="$work/new" -v stale="$work/stale" '
    FILENAME == base { held[$0]++; next }
    {
        key = $1 ": " $3 ": " $4
        if (used[key] < held[key]) used[key]++
        else printf "%s:%d: %s\n", $1, $2, $3 > new
    }
    END {
        printf "" > new; printf "" > stale
        for (key in held)
            for (k = used[key]; k < held[key]; k++) print key > stale
    }
' "$work/base" "$work/hits" || die "cannot compare the hits with the baseline"

status=0
if [ -s "$work/new" ]; then
    cat "$work/new"
    echo ""
    echo "step-vocabulary: $(wc -l < "$work/new" | tr -d ' ') presentation term(s) named in step lines (ADR-078 item 14) — fix: say what the person does or sees in domain words (\"Alice scans Bob's QR\", not \"Alice taps the scan button\"). Terms: scripts/check-step-vocabulary.terms.txt in vauchi/scripts."
    status=1
fi
if [ -s "$work/stale" ]; then
    [ "$status" -eq 0 ] || echo ""
    echo "step-vocabulary: baseline entries no step matches any more — fix: delete them from ${baseline}; the baseline may only shrink:"
    sort "$work/stale" | sed 's/^/  /'
    status=1
fi
if [ "$status" -eq 0 ]; then
    echo "step-vocabulary: clean ($(wc -l < "$work/base" | tr -d ' ') baselined)"
fi
exit "$status"
