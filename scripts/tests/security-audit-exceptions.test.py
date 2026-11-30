#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for .security-audit in ci-templates/security.yml: cargo-audit
takes its ignores from deny.toml alone. A set AUDIT_IGNORES or a non-empty
.cargo/audit.toml, the lists every repository has moved out of, fails before
cargo-audit runs, and the RC-tag audit inherits the same script (ADR-086
amendment 2026-11-29, vauchi/private#1277). A failing audit on the default
branch or a schedule hands its findings to advisory-tracking-issue.py; one
in a merge request or tag pipeline does not (ADR-086 item 3,
vauchi/private#1413).

The template's real script runs under bash with a stub cargo that records its
arguments and answers `--json` with a recorded cargo-audit report; only the
network fetches are replaced, by a copy of the local checker and by a stub
tracker that records how it was called. The pinned hashes are held to the
files by test_each_pinned_hash_is_its_script_in_this_repository."""

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from datetime import date, timedelta
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
SECURITY_TEMPLATE = REPO / "ci-templates" / "security.yml"
RELEASE_TEMPLATE = REPO / "ci-templates" / "release.yml"
CHECKER = REPO / "scripts" / "check-advisory-exceptions.py"
TRACKER = REPO / "scripts" / "advisory-tracking-issue.py"
AUDIT_REPORT = (REPO / "scripts" / "tests" / "fixtures" / "advisory-tracking"
                / "cargo-audit-cli-display.json")
BASH = shutil.which("bash")
PYTHON = shutil.which("python3")

# The script checks expiry against the real date, so review-by moves with it.
REVIEW_BY = (date.today() + timedelta(days=30)).isoformat()


def reason(review_by: str = REVIEW_BY) -> str:
    return (
        "issue=vauchi/private#1274; owner=maintainer; class=warning; "
        f"introduced=2026-11-20; review-by={review_by}; exit=upstream fix; "
        "reached only through a non-shipping feature"
    )


DENY_TOML = f"""\
[advisories]
version = 2
unused-ignored-advisory = "deny"
ignore = [
    {{ id = "RUSTSEC-2026-0543", reason = "{reason()}" }},
    {{ id = "RUSTSEC-2024-0436", reason = "{reason()}" }},
]
"""

STUB_CARGO = """\
#!/bin/sh
case " $* " in
  *" --json "*)
    for arg in "$@"; do printf '%s\\n' "$arg"; done > "$CARGO_JSON_ARGS_FILE"
    cat "$AUDIT_REPORT"
    exit 1 ;;
esac
for arg in "$@"; do printf '%s\\n' "$arg"; done > "$CARGO_ARGS_FILE"
exit "${CARGO_EXIT:-0}"
"""

STUB_TRACKER = """\
import os, shutil, sys
args = sys.argv[1:]
with open(os.environ["TRACKER_ARGS_FILE"], "w") as out:
    out.write("\\n".join(args) + "\\n")
shutil.copy(args[args.index("--audit-json") + 1], os.environ["TRACKER_REPORT_COPY"])
sys.exit(int(os.environ.get("TRACKER_EXIT", "0")))
"""


class Reference(list):
    pass


class GitLabLoader(yaml.SafeLoader):
    pass


GitLabLoader.add_constructor(
    "!reference", lambda loader, node: Reference(loader.construct_sequence(node))
)


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=GitLabLoader)


def fetched_paths(script_items) -> list[tuple[str, str]]:
    """Each verified fetch as (FETCH_SCRIPT_PATH, FETCH_SCRIPT_SHA256)."""
    pairs, path = [], None
    for item in script_items:
        if isinstance(item, Reference):
            continue
        for line in item.splitlines():
            if "FETCH_SCRIPT_PATH=" in line:
                path = line.split('"')[1]
            if "FETCH_SCRIPT_SHA256=" in line:
                pairs.append((path, line.split('"')[1]))
    return pairs


def audit_script(tracker_stub: Path) -> str:
    sources = {"scripts/check-advisory-exceptions.py": CHECKER,
               "scripts/advisory-tracking-issue.py": tracker_stub}
    lines, path = [], None
    for item in load(SECURITY_TEMPLATE)[".security-audit"]["script"]:
        if isinstance(item, Reference):
            assert item == [".verified-fetch-script", "before_script"], item
            lines.append(f'cp "{sources[path]}" "$FETCH_SCRIPT_OUTPUT"')
            continue
        for line in item.splitlines():
            if "FETCH_SCRIPT_PATH=" in line:
                path = line.split('"')[1]
        lines.append(item)
    return "\n".join(lines) + "\n"


def run_template(deny_toml: str | None, audit_ignores: str | None = None,
                 python: str | None = "real", audit_toml: str | None = None,
                 cargo_exit: int = 0, ci_env: dict | None = None,
                 tracker_exit: int = 0) -> dict:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "repo"
        work.mkdir()
        bin_dir = root / "bin"
        bin_dir.mkdir()
        (bin_dir / "cargo").write_text(STUB_CARGO)
        (bin_dir / "cargo").chmod(0o755)
        for tool in ("cp", "mkdir", "cat"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        if python == "real":
            (bin_dir / "python3").symlink_to(PYTHON)
        elif python == "without-tomllib":
            (bin_dir / "python3").write_text("#!/bin/sh\nexit 1\n")
            (bin_dir / "python3").chmod(0o755)
        if deny_toml is not None:
            (work / "deny.toml").write_text(deny_toml, encoding="utf-8")
        if audit_toml is not None:
            (work / ".cargo").mkdir()
            (work / ".cargo" / "audit.toml").write_text(audit_toml, encoding="utf-8")
        tracker_stub = root / "tracker-stub.py"
        tracker_stub.write_text(STUB_TRACKER, encoding="utf-8")
        script = root / "audit.sh"
        script.write_text(audit_script(tracker_stub), encoding="utf-8")
        files = {name: root / name for name in
                 ("cargo-args", "cargo-json-args", "tracker-args", "tracker-report")}
        env = {
            "PATH": str(bin_dir),
            "CARGO_ARGS_FILE": str(files["cargo-args"]),
            "CARGO_JSON_ARGS_FILE": str(files["cargo-json-args"]),
            "CARGO_EXIT": str(cargo_exit),
            "AUDIT_REPORT": str(AUDIT_REPORT),
            "TRACKER_ARGS_FILE": str(files["tracker-args"]),
            "TRACKER_REPORT_COPY": str(files["tracker-report"]),
            "TRACKER_EXIT": str(tracker_exit),
            **(ci_env or {}),
        }
        if audit_ignores is not None:
            env["AUDIT_IGNORES"] = audit_ignores
        result = subprocess.run(
            [BASH, str(script)], cwd=work, env=env, capture_output=True, text=True
        )

        def lines(name):
            path = files[name]
            return path.read_text().split("\n")[:-1] if path.exists() else None

        report = files["tracker-report"]
        return {
            "result": result,
            "cargo_args": lines("cargo-args"),
            "cargo_json_args": lines("cargo-json-args"),
            "tracker_args": lines("tracker-args"),
            "report": report.read_text() if report.exists() else None,
        }


def run_audit(deny_toml: str | None, audit_ignores: str | None,
              python: str | None = "real", audit_toml: str | None = None):
    run = run_template(deny_toml, audit_ignores, python, audit_toml)
    return run["result"], run["cargo_args"]


def test_cargo_audit_gets_the_deny_toml_ignores():
    result, cargo_args = run_audit(DENY_TOML, None)
    assert result.returncode == 0, result.stderr
    assert cargo_args == [
        "audit", "--deny", "warnings",
        "--ignore", "RUSTSEC-2026-0543",
        "--ignore", "RUSTSEC-2024-0436",
    ]


def test_a_set_audit_ignores_fails_before_cargo_audit_runs():
    for audit_ignores in ("--ignore RUSTSEC-2026-0192", " "):
        result, cargo_args = run_audit(DENY_TOML, audit_ignores)
        assert result.returncode != 0
        assert "AUDIT_IGNORES is set; move its IDs into deny.toml" in result.stderr
        assert cargo_args is None
    result, cargo_args = run_audit(DENY_TOML, "")
    assert result.returncode == 0, result.stderr


def test_a_non_empty_cargo_audit_toml_fails_before_cargo_audit_runs():
    result, cargo_args = run_audit(
        DENY_TOML, None, audit_toml='[advisories]\nignore = ["RUSTSEC-2026-0044"]\n'
    )
    assert result.returncode != 0
    assert ".cargo/audit.toml still ignores RUSTSEC-2026-0044" in result.stderr
    assert cargo_args is None
    result, cargo_args = run_audit(DENY_TOML, None, audit_toml="[advisories]\nignore = []\n")
    assert result.returncode == 0, result.stderr


def test_without_deny_toml_nothing_is_ignored():
    result, cargo_args = run_audit(None, None)
    assert result.returncode == 0, result.stderr
    assert cargo_args == ["audit", "--deny", "warnings"]


def test_a_missing_python_fails_before_cargo_audit_runs():
    result, cargo_args = run_audit(DENY_TOML, None, python=None)
    assert result.returncode != 0
    assert "python3 3.11 or newer is required" in result.stderr
    assert cargo_args is None


def test_a_python_without_tomllib_fails_before_cargo_audit_runs():
    result, cargo_args = run_audit(DENY_TOML, None, python="without-tomllib")
    assert result.returncode != 0
    assert "python3 3.11 or newer is required" in result.stderr
    assert cargo_args is None


def test_an_expired_entry_is_reported_again_by_cargo_audit():
    expired = DENY_TOML.replace(f"review-by={REVIEW_BY}", "review-by=2026-01-01", 1)
    result, cargo_args = run_audit(expired, None)
    assert result.returncode == 0, result.stderr
    assert cargo_args == ["audit", "--deny", "warnings", "--ignore", "RUSTSEC-2024-0436"]
    assert "NOT IGNORED: RUSTSEC-2026-0543: expired" in result.stderr


def test_an_unreadable_deny_toml_fails_before_cargo_audit_runs():
    result, cargo_args = run_audit("[advisories]\nignore = [\n", None)
    assert result.returncode != 0
    assert "cannot parse" in result.stderr
    assert cargo_args is None


MAIN = {
    "CI_COMMIT_BRANCH": "main",
    "CI_DEFAULT_BRANCH": "main",
    "CI_PIPELINE_SOURCE": "push",
    "CI_PROJECT_PATH": "vauchi/cli-display",
    "CI_PIPELINE_URL": "https://gitlab.example/vauchi/cli-display/-/pipelines/1",
    "ADVISORY_ESCALATE_TO": "owner-handle",
}
TRACKER_ARGS = [
    "--audit-json", ".advisory-exceptions/audit.json",
    "--repository", "vauchi/cli-display",
    "--pipeline-url", "https://gitlab.example/vauchi/cli-display/-/pipelines/1",
]


def test_a_failing_audit_on_main_hands_its_findings_to_the_tracking_issue():
    run = run_template(DENY_TOML, cargo_exit=1, ci_env=MAIN)
    assert run["result"].returncode == 1, run["result"].stderr
    assert run["cargo_json_args"] == [
        "audit", "--json", "--no-fetch", "--deny", "warnings",
        "--ignore", "RUSTSEC-2026-0543", "--ignore", "RUSTSEC-2024-0436",
    ]
    assert run["tracker_args"] == TRACKER_ARGS + ["--escalate-to", "owner-handle"]
    assert json.loads(run["report"]) == json.loads(AUDIT_REPORT.read_text(encoding="utf-8"))


def test_a_failing_scheduled_audit_reports_on_any_branch():
    schedule = {**MAIN, "CI_COMMIT_BRANCH": "release-2026-12", "CI_PIPELINE_SOURCE": "schedule"}
    run = run_template(DENY_TOML, cargo_exit=1, ci_env=schedule)
    assert run["result"].returncode == 1
    assert run["tracker_args"] == TRACKER_ARGS + ["--escalate-to", "owner-handle"]


def test_merge_request_and_tag_pipelines_do_not_report():
    merge_request = {**MAIN, "CI_PIPELINE_SOURCE": "merge_request_event"}
    del merge_request["CI_COMMIT_BRANCH"]
    tag = {**MAIN, "CI_COMMIT_TAG": "v1.2.3-rc.1"}
    del tag["CI_COMMIT_BRANCH"]
    for ci_env in (merge_request, tag):
        run = run_template(DENY_TOML, cargo_exit=1, ci_env=ci_env)
        assert run["result"].returncode == 1
        assert run["cargo_json_args"] is None
        assert run["tracker_args"] is None


def test_a_passing_audit_on_main_does_not_report():
    run = run_template(DENY_TOML, cargo_exit=0, ci_env=MAIN)
    assert run["result"].returncode == 0, run["result"].stderr
    assert run["tracker_args"] is None


def test_without_an_escalation_handle_the_finding_is_reported_and_the_gap_named():
    unnamed = {key: value for key, value in MAIN.items() if key != "ADVISORY_ESCALATE_TO"}
    run = run_template(DENY_TOML, cargo_exit=1, ci_env=unnamed)
    assert run["tracker_args"] == TRACKER_ARGS
    assert "ADVISORY_ESCALATE_TO is unset" in run["result"].stderr


def test_a_tracker_failure_is_named_and_the_job_stays_red():
    run = run_template(DENY_TOML, cargo_exit=1, ci_env=MAIN, tracker_exit=1)
    assert run["result"].returncode == 1
    assert "the advisory tracking issue was not updated" in run["result"].stderr


def test_each_pinned_hash_is_its_script_in_this_repository():
    pinned = fetched_paths(load(SECURITY_TEMPLATE)[".security-audit"]["script"])
    assert pinned == [
        ("scripts/check-advisory-exceptions.py", hashlib.sha256(CHECKER.read_bytes()).hexdigest()),
        ("scripts/advisory-tracking-issue.py", hashlib.sha256(TRACKER.read_bytes()).hexdigest()),
    ]


def test_the_rc_tag_audit_runs_the_same_script():
    rc_audit = load(RELEASE_TEMPLATE)[".rc-security-audit"]
    assert ".security-audit" in rc_audit["extends"]
    assert "script" not in rc_audit


if __name__ == "__main__":
    assert BASH and PYTHON, "bash and python3 are required"
    for name in ("AUDIT_IGNORES", "CI_COMMIT_BRANCH", "CI_DEFAULT_BRANCH",
                 "CI_PIPELINE_SOURCE", "ADVISORY_ESCALATE_TO"):
        os.environ.pop(name, None)
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("security-audit-exceptions.test: PASS")
