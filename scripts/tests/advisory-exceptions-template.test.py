#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for .advisory-exceptions-job in
ci-templates/advisory-exceptions.yml: every deny.toml in a repository is
checked for owned, expiring exceptions on MRs, main and schedules, so an
entry expires into a red pipeline instead of lingering (ADR-086 amendment
2026-11-29, vauchi/private#1277).

The job's real before_script and script run under bash; only the network
fetch is replaced by a copy of the local checker, whose pinned hash
test_the_pinned_hash_is_the_checker_in_this_repository holds to the file."""

import hashlib
import os
import shutil
import subprocess
import tempfile
from datetime import date, timedelta
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
TEMPLATE = REPO / "ci-templates" / "advisory-exceptions.yml"
CHECKER = REPO / "scripts" / "check-advisory-exceptions.py"
BASH = shutil.which("bash")
PYTHON = shutil.which("python3")

# The job checks against the real date, so the fixture's review-by moves with it.
REVIEW_BY = (date.today() + timedelta(days=30)).isoformat()
VALID_REASON = (
    "issue=vauchi/private#1274; owner=maintainer; class=warning; "
    f"introduced=2026-11-20; review-by={REVIEW_BY}; exit=rxing drops chrono; "
    "chrono unmaintained, reached only through rxing"
)


class Reference(list):
    pass


class GitLabLoader(yaml.SafeLoader):
    pass


GitLabLoader.add_constructor(
    "!reference", lambda loader, node: Reference(loader.construct_sequence(node))
)


def job() -> dict:
    return yaml.load(TEMPLATE.read_text(encoding="utf-8"), Loader=GitLabLoader)[
        ".advisory-exceptions-job"
    ]


def job_script() -> str:
    lines = []
    steps = job()
    for item in steps["before_script"] + steps["script"]:
        if isinstance(item, Reference):
            assert item == [".verified-fetch-script", "before_script"], item
            lines.append(f'cp "{CHECKER}" "$FETCH_SCRIPT_OUTPUT"')
        elif item.startswith("apt-get"):
            continue
        else:
            lines.append(item)
    return "\n".join(lines) + "\n"


def run_job(files: dict[str, str], audit_ignores: str | None = None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "repo"
        for relative, text in files.items():
            path = work / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
        work.mkdir(exist_ok=True)
        script = root / "job.sh"
        script.write_text(job_script(), encoding="utf-8")
        env = {key: value for key, value in os.environ.items() if key != "AUDIT_IGNORES"}
        if audit_ignores is not None:
            env["AUDIT_IGNORES"] = audit_ignores
        return subprocess.run(
            [BASH, str(script)], cwd=work, env=env, capture_output=True, text=True
        )


def deny_toml(reason: str) -> str:
    return (
        '[advisories]\nunused-ignored-advisory = "deny"\n'
        f'ignore = [{{ id = "RUSTSEC-2026-0543", reason = "{reason}" }}]\n'
    )


def test_valid_exceptions_in_every_deny_toml_pass():
    result = run_job({"deny.toml": deny_toml(VALID_REASON),
                      "wasm/deny.toml": deny_toml(VALID_REASON)})
    assert result.returncode == 0, result.stderr
    assert result.stdout.count("OK: ") == 2


def test_one_bad_deny_toml_fails_the_job():
    result = run_job({"deny.toml": deny_toml(VALID_REASON),
                      "wasm/deny.toml": '[advisories]\nignore = ["RUSTSEC-2026-0543"]\n'})
    assert result.returncode == 1
    assert "FAIL: wasm/deny.toml: RUSTSEC-2026-0543: write it as" in result.stderr


def test_an_expired_entry_fails_the_job():
    expired = VALID_REASON.replace(f"review-by={REVIEW_BY}", "review-by=2026-01-01")
    result = run_job({"deny.toml": deny_toml(expired)})
    assert result.returncode == 1
    assert "expired: review-by 2026-01-01" in result.stderr


def test_a_deny_toml_under_a_path_with_spaces_is_checked_once():
    result = run_job({"web demo/deny.toml": deny_toml(VALID_REASON)})
    assert result.returncode == 0, result.stderr
    assert result.stdout.count("OK: ") == 1
    assert "web demo/deny.toml" in result.stdout


def test_deny_tomls_of_crates_in_the_in_project_cargo_homes_are_not_checked():
    unowned = '[advisories]\nignore = ["RUSTSEC-2021-0127"]\n'
    result = run_job({"deny.toml": deny_toml(VALID_REASON),
                      ".cargo/registry/src/index/orion-0.17.14/deny.toml": unowned,
                      ".cargo-ci/registry/src/index/cargo-0.96.0/deny.toml": unowned})
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["OK: deny.toml"]


def test_a_legacy_audit_ignores_variable_fails_the_job():
    result = run_job({"deny.toml": deny_toml(VALID_REASON)},
                     audit_ignores="--ignore RUSTSEC-2026-0543")
    assert result.returncode == 1
    assert "AUDIT_IGNORES is set" in result.stderr


def test_legacy_cargo_audit_ignores_fail_the_job():
    result = run_job({"deny.toml": deny_toml(VALID_REASON),
                      ".cargo/audit.toml": '[advisories]\nignore = ["RUSTSEC-2026-0044"]\n'})
    assert result.returncode == 1
    assert ".cargo/audit.toml still ignores RUSTSEC-2026-0044" in result.stderr


def test_a_repository_without_deny_toml_fails():
    result = run_job({"Cargo.toml": "[package]\n"})
    assert result.returncode == 1
    assert "no deny.toml" in result.stdout + result.stderr


def test_the_job_runs_on_merge_requests_main_and_schedules():
    conditions = [rule["if"] for rule in job()["rules"]]
    assert conditions == [
        '$CI_PIPELINE_SOURCE == "merge_request_event"',
        "$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH",
        '$CI_PIPELINE_SOURCE == "schedule"',
    ]


def test_the_pinned_hash_is_the_checker_in_this_repository():
    pinned = [
        line.split('"')[1]
        for item in job()["before_script"] if isinstance(item, str)
        for line in item.splitlines() if "FETCH_SCRIPT_SHA256=" in line
    ]
    assert pinned == [hashlib.sha256(CHECKER.read_bytes()).hexdigest()]


if __name__ == "__main__":
    assert BASH and PYTHON, "bash and python3 are required"
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("advisory-exceptions-template.test: PASS")
