#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later
"""Keep each repository's advisory exceptions in deny.toml, owned and expiring.

Exceptions used to live in deny.toml, .cargo/audit.toml, CI's AUDIT_IGNORES
and inline --ignore flags; on 2026-11-29 none of the four agreed in any
repository, 33 entries matched nothing, and `just audit` failed where CI
passed (vauchi/private#1413 investigation). The ADR-086 amendment of that
day makes deny.toml the one list: cargo-deny reads it natively and can fail
stale entries itself, while cargo-audit only accepts bare IDs, so it gets
its --ignore flags generated from deny.toml.

cargo-deny allows only `id` and `reason` in an ignore entry, so the
metadata ADR-086 item 2 requires rides at the start of `reason`:

    issue=vauchi/private#N; owner=…; class=vulnerability|warning;
    introduced=YYYY-MM-DD; review-by=YYYY-MM-DD; exit=…; <evidence>

The trailing evidence names the affected package and why it is reachable
or not. Neither tool knows expiry, so this check enforces it: review-by may
not have passed, nor lie more than 30 days (vulnerability) or 90 days
(warning) ahead.

`audit-flags` fails closed: an entry whose metadata fails the check, a bare
ID included, is not passed to cargo-audit, so an expired exception turns the
audit red even in a repository that does not run `check`. It prints nothing
while .cargo/audit.toml ignores anything, because cargo-audit reads that
file by itself, and it refuses an ID that is not an advisory ID because the
flags are word-split by the shell into cargo-audit's arguments.

Usage:
    check-advisory-exceptions.py check [--today YYYY-MM-DD] DENY_TOML...
    check-advisory-exceptions.py audit-flags [--today YYYY-MM-DD] DENY_TOML
"""
from __future__ import annotations

import argparse
import re
import sys
import tomllib
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

REQUIRED_FIELDS = ("issue", "owner", "class", "introduced", "review-by", "exit")
REVIEW_LIMIT_DAYS = {"vulnerability": 30, "warning": 90}
ADVISORY_ID = re.compile(
    r"^(RUSTSEC-\d{4}-\d{4}|GHSA(-[23456789cfghjmpqrvwx]{4}){3})$"
)
ISSUE_REF = re.compile(r"^vauchi/[a-z0-9-]+#\d+$")
ISO_DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
FIELD = re.compile(r"^([a-z-]+)=(.*)$")


def load_advisories(path: Path) -> dict:
    with path.open("rb") as handle:
        return tomllib.load(handle).get("advisories", {})


def parse_reason(reason: str) -> tuple[dict[str, str], list[str], str]:
    fields: dict[str, str] = {}
    unknown: list[str] = []
    segments = [segment.strip() for segment in reason.split(";")]
    for index, segment in enumerate(segments):
        match = FIELD.match(segment)
        if not match:
            return fields, unknown, "; ".join(segments[index:]).strip()
        key, value = match.group(1), match.group(2).strip()
        if key in REQUIRED_FIELDS:
            fields[key] = value
        else:
            unknown.append(key)
    return fields, unknown, ""


def parse_date(value: str) -> date | None:
    if not ISO_DATE.match(value):
        return None
    try:
        return date.fromisoformat(value)
    except ValueError:
        return None


def field_problems(fields: dict[str, str], unknown: list[str], evidence: str,
                   today: date) -> list[str]:
    problems = [f"unknown field {key}=" for key in unknown]
    problems += [f"missing {key}=" for key in REQUIRED_FIELDS if not fields.get(key)]
    if not evidence:
        problems.append(
            "missing the affected package and reachability evidence after the fields"
        )

    issue = fields.get("issue")
    if issue and not ISSUE_REF.match(issue):
        problems.append(f"issue= is not vauchi/<project>#<number> (is {issue})")
    advisory_class = fields.get("class")
    if advisory_class and advisory_class not in REVIEW_LIMIT_DAYS:
        problems.append(f"class= is not vulnerability or warning (is {advisory_class})")
        advisory_class = None

    dates: dict[str, date] = {}
    for key in ("introduced", "review-by"):
        value = fields.get(key)
        if not value:
            continue
        parsed = parse_date(value)
        if parsed is None:
            problems.append(f"{key}= is not a YYYY-MM-DD date (is {value})")
        else:
            dates[key] = parsed

    introduced = dates.get("introduced")
    if introduced and introduced > today:
        problems.append(f"introduced {introduced} is after {today}")
    review_by = dates.get("review-by")
    if review_by and review_by < today:
        problems.append(f"expired: review-by {review_by} is before {today}")
    elif review_by and advisory_class:
        limit = REVIEW_LIMIT_DAYS[advisory_class]
        if review_by > today + timedelta(days=limit):
            problems.append(
                f"review-by {review_by} is more than {limit} days after {today} "
                f"(class={advisory_class})"
            )
    return problems


def entry_problems(item: object, position: int, today: date) -> tuple[str | None, list[str]]:
    """The entry's advisory ID, or None when it has no usable one, and its problems."""
    if isinstance(item, str):
        if not ADVISORY_ID.match(item):
            return None, [f"{item}: not a RUSTSEC- or GHSA- advisory id"]
        return item, [f"{item}: write it as {{ id, reason }} with the exception metadata"]
    advisory_id = item.get("id") if isinstance(item, dict) else None
    if not isinstance(advisory_id, str):
        return None, [f"ignore entry {position}: no id"]
    if not ADVISORY_ID.match(advisory_id):
        return None, [f"{advisory_id}: not a RUSTSEC- or GHSA- advisory id"]
    reason = item.get("reason")
    fields, unknown, evidence = parse_reason(reason if isinstance(reason, str) else "")
    return advisory_id, [
        f"{advisory_id}: {problem}"
        for problem in field_problems(fields, unknown, evidence, today)
    ]


def legacy_audit_problems(deny_path: Path) -> list[str]:
    legacy = deny_path.parent / ".cargo" / "audit.toml"
    if not legacy.exists():
        return []
    try:
        ignored = load_advisories(legacy).get("ignore", [])
    except (OSError, tomllib.TOMLDecodeError) as error:
        return [f"cannot parse .cargo/audit.toml: {error}"]
    if not ignored:
        return []
    noun = "it" if len(ignored) == 1 else "them"
    return [
        f".cargo/audit.toml still ignores {', '.join(map(str, ignored))}; "
        f"move {noun} into deny.toml"
    ]


def exception_problems(path: Path, today: date) -> list[str]:
    try:
        advisories = load_advisories(path)
    except (OSError, tomllib.TOMLDecodeError) as error:
        return [f"cannot parse: {error}"]

    problems = []
    unused = advisories.get("unused-ignored-advisory")
    if unused != "deny":
        shown = "unset" if unused is None else f'"{unused}"'
        problems.append(f'set unused-ignored-advisory = "deny" (is {shown})')

    seen: set[str] = set()
    for position, item in enumerate(advisories.get("ignore", []), start=1):
        advisory_id, item_problems = entry_problems(item, position, today)
        if advisory_id in seen:
            problems.append(f"{advisory_id}: listed twice")
            continue
        if advisory_id:
            seen.add(advisory_id)
        problems += item_problems
    return problems + legacy_audit_problems(path)


def audit_flags(path: Path, today: date) -> tuple[list[str], list[str]]:
    """cargo-audit's --ignore flags, and a notice for each entry left out."""
    legacy = legacy_audit_problems(path)
    if legacy:
        raise ValueError(legacy[0])
    flags: list[str] = []
    notices: list[str] = []
    seen: set[str] = set()
    for position, item in enumerate(load_advisories(path).get("ignore", []), start=1):
        advisory_id, problems = entry_problems(item, position, today)
        if advisory_id is None:
            raise ValueError(problems[0])
        if advisory_id in seen:
            continue
        seen.add(advisory_id)
        if problems:
            detail = "; ".join(problem.split(": ", 1)[1] for problem in problems)
            notices.append(f"NOT IGNORED: {advisory_id}: {detail}")
            continue
        flags += ["--ignore", advisory_id]
    return flags, notices


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("check", help="validate exception entries")
    check.add_argument("--today", type=date.fromisoformat, default=None)
    check.add_argument("deny_files", nargs="+", type=Path)
    flags = commands.add_parser("audit-flags", help="print cargo-audit --ignore flags")
    flags.add_argument("--today", type=date.fromisoformat, default=None)
    flags.add_argument("deny_file", type=Path)
    args = parser.parse_args(argv)
    today = args.today or datetime.now(timezone.utc).date()

    if args.command == "audit-flags":
        try:
            ignore_flags, notices = audit_flags(args.deny_file, today)
        except (OSError, tomllib.TOMLDecodeError) as error:
            print(f"FAIL: {args.deny_file}: cannot parse: {error}", file=sys.stderr)
            return 1
        except ValueError as error:
            print(f"FAIL: {args.deny_file}: {error}", file=sys.stderr)
            return 1
        for notice in notices:
            print(notice, file=sys.stderr)
        print(" ".join(ignore_flags))
        return 0

    failed = False
    for path in args.deny_files:
        problems = exception_problems(path, today)
        for problem in problems:
            print(f"FAIL: {path}: {problem}", file=sys.stderr)
        if not problems:
            print(f"OK: {path}")
        failed = failed or bool(problems)
    if failed:
        print(
            "Fix: deny.toml is the only exception list (ADR-086 amendment "
            "2026-11-29); see this script's docstring for the reason format.",
            file=sys.stderr,
        )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
