#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for check-advisory-exceptions.py: deny.toml is each
repository's one advisory-exception list, every entry is an owned,
expiring decision, and cargo-audit gets its ignores from the same file
(ADR-086 amendment 2026-11-29, vauchi/private#1277)."""

import contextlib
import importlib.util
import io
import tempfile
from datetime import date
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parents[1] / "check-advisory-exceptions.py"
SPEC = importlib.util.spec_from_file_location("check_advisory_exceptions", MODULE_PATH)
assert SPEC and SPEC.loader
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)

TODAY = date(2026, 12, 1)

WARNING_REASON = (
    "issue=vauchi/private#1274; owner=maintainer; class=warning; "
    "introduced=2026-11-20; review-by=2027-02-15; exit=rxing drops chrono; "
    "chrono unmaintained, reached only through rxing's calendar parsing"
)
VULNERABILITY_REASON = (
    "issue=vauchi/private#1300; owner=maintainer; class=vulnerability; "
    "introduced=2026-11-28; review-by=2026-12-20; exit=arti moves to rsa 0.10; "
    "timing side channel, rsa signs nothing in our path"
)


def deny_toml(*entries: str, unused: str | None = "deny") -> str:
    lines = ["[advisories]", "version = 2"]
    if unused is not None:
        lines.append(f'unused-ignored-advisory = "{unused}"')
    lines.append("ignore = [")
    lines += [f"    {entry}," for entry in entries]
    lines.append("]")
    return "\n".join(lines) + "\n"


def entry(advisory_id: str, reason: str) -> str:
    return f'{{ id = "{advisory_id}", reason = "{reason}" }}'


def problems_for(text: str) -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "deny.toml"
        path.write_text(text, encoding="utf-8")
        return CHECK.exception_problems(path, TODAY)


def test_complete_entries_pass():
    text = deny_toml(
        entry("RUSTSEC-2026-0543", WARNING_REASON),
        entry("RUSTSEC-2023-0071", VULNERABILITY_REASON),
    )
    assert problems_for(text) == []


def test_an_empty_list_passes():
    assert problems_for(deny_toml()) == []


def test_stale_ignores_must_fail_cargo_deny():
    # Without it cargo-deny only warns about an ignore it never meets.
    assert problems_for(deny_toml(unused="warn")) == [
        'set unused-ignored-advisory = "deny" (is "warn")'
    ]
    assert problems_for(deny_toml(unused=None)) == [
        'set unused-ignored-advisory = "deny" (is unset)'
    ]


def test_a_bare_id_has_no_metadata():
    assert problems_for(deny_toml('"RUSTSEC-2026-0543"')) == [
        "RUSTSEC-2026-0543: write it as { id, reason } with the exception metadata"
    ]


def test_each_required_field_is_named_when_missing():
    reason = "issue=vauchi/private#1274; owner=maintainer; chrono unmaintained"
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: missing class=",
        "RUSTSEC-2026-0543: missing introduced=",
        "RUSTSEC-2026-0543: missing review-by=",
        "RUSTSEC-2026-0543: missing exit=",
    ]


def test_the_evidence_text_after_the_fields_is_required():
    reason = WARNING_REASON.rsplit(";", 1)[0]
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: missing the affected package and reachability "
        "evidence after the fields"
    ]


def test_malformed_values_fail():
    reason = (
        "issue=#1274; owner=maintainer; class=minor; introduced=2026-13-01; "
        "review-by=soon; exit=rxing drops chrono; evidence"
    )
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: issue= is not vauchi/<project>#<number> (is #1274)",
        "RUSTSEC-2026-0543: class= is not vulnerability or warning (is minor)",
        "RUSTSEC-2026-0543: introduced= is not a YYYY-MM-DD date (is 2026-13-01)",
        "RUSTSEC-2026-0543: review-by= is not a YYYY-MM-DD date (is soon)",
    ]


def test_an_unknown_field_is_a_typo_not_evidence():
    reason = WARNING_REASON.replace("owner=", "ownr=")
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: unknown field ownr=",
        "RUSTSEC-2026-0543: missing owner=",
    ]


def test_an_expired_entry_fails():
    reason = WARNING_REASON.replace("review-by=2027-02-15", "review-by=2026-11-30")
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: expired: review-by 2026-11-30 is before 2026-12-01"
    ]


def test_review_intervals_follow_the_class():
    # A warning may be renewed for up to 90 days, a vulnerability for 30.
    warning = WARNING_REASON.replace("review-by=2027-02-15", "review-by=2027-03-02")
    vulnerability = VULNERABILITY_REASON.replace(
        "review-by=2026-12-20", "review-by=2027-01-01"
    )
    assert problems_for(
        deny_toml(
            entry("RUSTSEC-2026-0543", warning),
            entry("RUSTSEC-2023-0071", vulnerability),
        )
    ) == [
        "RUSTSEC-2026-0543: review-by 2027-03-02 is more than 90 days after "
        "2026-12-01 (class=warning)",
        "RUSTSEC-2023-0071: review-by 2027-01-01 is more than 30 days after "
        "2026-12-01 (class=vulnerability)",
    ]


def test_an_entry_introduced_in_the_future_fails():
    reason = WARNING_REASON.replace("introduced=2026-11-20", "introduced=2026-12-05")
    assert problems_for(deny_toml(entry("RUSTSEC-2026-0543", reason))) == [
        "RUSTSEC-2026-0543: introduced 2026-12-05 is after 2026-12-01"
    ]


def test_a_duplicate_id_fails():
    text = deny_toml(
        entry("RUSTSEC-2026-0543", WARNING_REASON),
        entry("RUSTSEC-2026-0543", WARNING_REASON),
    )
    assert problems_for(text) == ["RUSTSEC-2026-0543: listed twice"]


def test_an_id_that_is_not_an_advisory_fails():
    assert problems_for(deny_toml(entry("CVE-2026-1234", WARNING_REASON))) == [
        "CVE-2026-1234: not a RUSTSEC- or GHSA- advisory id"
    ]


def test_an_unreadable_file_fails_instead_of_reporting_no_exceptions():
    problems = problems_for('[advisories]\nignore = [ "RUSTSEC-2026-0543"\n')
    assert len(problems) == 1
    assert problems[0].startswith("cannot parse: ")


def flags_for(text: str):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "deny.toml"
        path.write_text(text, encoding="utf-8")
        return CHECK.audit_flags(path, TODAY)


def test_cargo_audit_flags_come_from_the_same_list():
    text = deny_toml(
        entry("RUSTSEC-2026-0543", WARNING_REASON),
        entry("RUSTSEC-2023-0071", VULNERABILITY_REASON),
    )
    assert flags_for(text) == (
        ["--ignore", "RUSTSEC-2026-0543", "--ignore", "RUSTSEC-2023-0071"],
        [],
    )


def test_an_expired_or_incomplete_entry_stops_suppressing_cargo_audit():
    # Fails closed without the lint job: cargo-audit reports the advisory again.
    expired = WARNING_REASON.replace("review-by=2027-02-15", "review-by=2026-11-30")
    text = deny_toml(
        entry("RUSTSEC-2026-0543", expired),
        entry("RUSTSEC-2026-0555", "chrono-tz, see the record"),
        entry("RUSTSEC-2023-0071", VULNERABILITY_REASON),
    )
    flags, notices = flags_for(text)
    assert flags == ["--ignore", "RUSTSEC-2023-0071"]
    assert notices == [
        "NOT IGNORED: RUSTSEC-2026-0543: expired: review-by 2026-11-30 is before 2026-12-01",
        "NOT IGNORED: RUSTSEC-2026-0555: missing issue=; missing owner=; "
        "missing class=; missing introduced=; missing review-by=; missing exit=",
    ]


def test_a_bare_id_no_longer_suppresses_cargo_audit():
    assert flags_for(deny_toml('"RUSTSEC-2026-0543"')) == (
        [],
        ["NOT IGNORED: RUSTSEC-2026-0543: write it as { id, reason } with the exception metadata"],
    )


def test_no_flags_while_cargo_audit_toml_ignores_anything():
    # cargo-audit reads .cargo/audit.toml by itself, so a non-empty one is a
    # second list even where no check job runs.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root / "deny.toml"
        path.write_text(deny_toml(entry("RUSTSEC-2026-0543", WARNING_REASON)), "utf-8")
        (root / ".cargo").mkdir()
        legacy = root / ".cargo" / "audit.toml"
        legacy.write_text('[advisories]\nignore = ["RUSTSEC-2026-0044"]\n', "utf-8")
        try:
            CHECK.audit_flags(path, TODAY)
        except ValueError as error:
            assert str(error) == (
                ".cargo/audit.toml still ignores RUSTSEC-2026-0044; move it into deny.toml"
            )
        else:
            raise AssertionError("flags were printed beside a non-empty .cargo/audit.toml")
        legacy.write_text("[advisories]\nignore = []\n", "utf-8")
        assert CHECK.audit_flags(path, TODAY) == (["--ignore", "RUSTSEC-2026-0543"], [])


def test_an_id_that_could_become_a_cargo_audit_option_is_refused():
    for hostile in ('"--db=/tmp/fake"', '"RUSTSEC-2026-0543 --no-fetch"', '"RUSTSEC-*"'):
        try:
            flags_for(deny_toml(hostile))
        except ValueError as error:
            assert "not a RUSTSEC- or GHSA- advisory id" in str(error)
        else:
            raise AssertionError(f"{hostile} was passed to cargo-audit")


def test_legacy_cargo_audit_ignores_beside_deny_toml_fail_the_check():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root / "deny.toml"
        path.write_text(deny_toml(entry("RUSTSEC-2026-0543", WARNING_REASON)), "utf-8")
        (root / ".cargo").mkdir()
        legacy = root / ".cargo" / "audit.toml"
        legacy.write_text('[advisories]\nignore = ["RUSTSEC-2026-0044"]\n', "utf-8")
        assert CHECK.exception_problems(path, TODAY) == [
            ".cargo/audit.toml still ignores RUSTSEC-2026-0044; move it into deny.toml"
        ]
        legacy.write_text("[advisories]\nignore = []\n", "utf-8")
        assert CHECK.exception_problems(path, TODAY) == []


def test_the_command_line_checks_and_prints_flags():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        clean = root / "clean.toml"
        clean.write_text(deny_toml(entry("RUSTSEC-2026-0543", WARNING_REASON)), "utf-8")
        stale = root / "stale.toml"
        stale.write_text(deny_toml(unused="warn"), "utf-8")
        quiet = io.StringIO()
        with contextlib.redirect_stdout(quiet), contextlib.redirect_stderr(quiet):
            assert CHECK.main(["check", "--today", "2026-12-01", str(clean)]) == 0
            assert CHECK.main(["check", "--today", "2026-12-01", str(clean), str(stale)]) == 1
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            assert CHECK.main(["audit-flags", "--today", "2026-12-01", str(clean)]) == 0
        assert printed.getvalue() == "--ignore RUSTSEC-2026-0543\n"
        hostile = root / "hostile.toml"
        hostile.write_text(deny_toml('"--db=/tmp/fake"'), "utf-8")
        refused = io.StringIO()
        with contextlib.redirect_stdout(refused), contextlib.redirect_stderr(quiet):
            assert CHECK.main(["audit-flags", str(hostile)]) == 1
        assert refused.getvalue() == ""


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("check-advisory-exceptions.test: PASS")
