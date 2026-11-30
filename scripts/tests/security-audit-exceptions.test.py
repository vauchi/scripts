#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for .security-audit in ci-templates/security.yml: cargo-audit
takes its ignores from deny.toml alone. A set AUDIT_IGNORES or a non-empty
.cargo/audit.toml, the lists every repository has moved out of, fails before
cargo-audit runs, and the RC-tag audit inherits the same script (ADR-086
amendment 2026-11-29, vauchi/private#1277).

The template's real script runs under bash with a stub cargo that records its
arguments; only the network fetch is replaced, by a copy of the local checker
whose pinned hash test_the_pinned_hash_is_the_checker_in_this_repository
holds to the file."""

import hashlib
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


class Reference(list):
    pass


class GitLabLoader(yaml.SafeLoader):
    pass


GitLabLoader.add_constructor(
    "!reference", lambda loader, node: Reference(loader.construct_sequence(node))
)


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=GitLabLoader)


def audit_script() -> str:
    lines = []
    for item in load(SECURITY_TEMPLATE)[".security-audit"]["script"]:
        if isinstance(item, Reference):
            assert item == [".verified-fetch-script", "before_script"], item
            lines.append(f'cp "{CHECKER}" "$FETCH_SCRIPT_OUTPUT"')
        else:
            lines.append(item)
    return "\n".join(lines) + "\n"


def run_audit(deny_toml: str | None, audit_ignores: str | None,
              python: str | None = "real", audit_toml: str | None = None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "repo"
        work.mkdir()
        bin_dir = root / "bin"
        bin_dir.mkdir()
        args_file = root / "cargo-args"
        (bin_dir / "cargo").write_text(
            '#!/bin/sh\nfor arg in "$@"; do printf \'%s\\n\' "$arg"; done > "$CARGO_ARGS_FILE"\n'
        )
        (bin_dir / "cargo").chmod(0o755)
        for tool in ("cp", "mkdir"):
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
        script = root / "audit.sh"
        script.write_text(audit_script(), encoding="utf-8")
        env = {"PATH": str(bin_dir), "CARGO_ARGS_FILE": str(args_file)}
        if audit_ignores is not None:
            env["AUDIT_IGNORES"] = audit_ignores
        result = subprocess.run(
            [BASH, str(script)], cwd=work, env=env, capture_output=True, text=True
        )
        cargo_args = args_file.read_text().split("\n")[:-1] if args_file.exists() else None
        return result, cargo_args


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


def test_the_pinned_hash_is_the_checker_in_this_repository():
    script = "\n".join(
        item for item in load(SECURITY_TEMPLATE)[".security-audit"]["script"]
        if isinstance(item, str)
    )
    pinned = [
        line.split('"')[1] for line in script.splitlines()
        if "FETCH_SCRIPT_SHA256=" in line
    ]
    assert pinned == [hashlib.sha256(CHECKER.read_bytes()).hexdigest()]


def test_the_rc_tag_audit_runs_the_same_script():
    rc_audit = load(RELEASE_TEMPLATE)[".rc-security-audit"]
    assert ".security-audit" in rc_audit["extends"]
    assert "script" not in rc_audit


if __name__ == "__main__":
    assert BASH and PYTHON, "bash and python3 are required"
    os.environ.pop("AUDIT_IGNORES", None)
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("security-audit-exceptions.test: PASS")
