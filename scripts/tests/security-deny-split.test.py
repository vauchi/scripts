#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for .security-deny in ci-templates/security.yml: advisories
are checked with every feature enabled, so cargo-deny sees the crates
cargo-audit reads from the lockfile, while bans, licenses and sources keep
default features (ADR-086 amendment 2026-11-29 item 3, vauchi/private#1277).

The template's real script runs under bash with a stub cargo that logs each
call and can be told to fail one check."""

import shutil
import subprocess
import tempfile
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
SECURITY_TEMPLATE = REPO / "ci-templates" / "security.yml"
BASH = shutil.which("bash")

ADVISORIES = "deny --all-features check advisories"
OTHER_CHECKS = "deny check bans licenses sources"


class GitLabLoader(yaml.SafeLoader):
    pass


GitLabLoader.add_constructor(
    "!reference", lambda loader, node: loader.construct_sequence(node)
)


def template() -> dict:
    return yaml.load(SECURITY_TEMPLATE.read_text(encoding="utf-8"), Loader=GitLabLoader)


def run_deny(failing_call: str | None = None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        log = root / "cargo-calls"
        (bin_dir / "cargo").write_text(
            "#!/bin/sh\n"
            'printf \'%s\\n\' "$*" >> "$CARGO_LOG"\n'
            '[ "$*" != "$CARGO_FAIL" ]\n'
        )
        (bin_dir / "cargo").chmod(0o755)
        script = root / "deny.sh"
        script.write_text("\n".join(template()[".security-deny"]["script"]) + "\n")
        env = {"PATH": str(bin_dir), "CARGO_LOG": str(log), "CARGO_FAIL": failing_call or ""}
        result = subprocess.run([BASH, str(script)], cwd=root, env=env,
                                capture_output=True, text=True)
        calls = log.read_text().splitlines() if log.exists() else []
        return result, calls


def test_advisories_use_all_features_and_the_rest_default_features():
    result, calls = run_deny()
    assert result.returncode == 0, result.stderr
    assert calls == [ADVISORIES, OTHER_CHECKS]


def test_an_advisory_failure_fails_the_job_and_still_runs_the_other_checks():
    result, calls = run_deny(failing_call=ADVISORIES)
    assert result.returncode == 1
    assert calls == [ADVISORIES, OTHER_CHECKS]


def test_a_ban_failure_fails_the_job():
    result, calls = run_deny(failing_call=OTHER_CHECKS)
    assert result.returncode == 1
    assert calls == [ADVISORIES, OTHER_CHECKS]


def test_the_ready_made_job_runs_the_same_script():
    job = template()[".security-deny-job"]
    assert ".security-deny" in job["extends"]
    assert "script" not in job


if __name__ == "__main__":
    assert BASH, "bash is required"
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
    print("security-deny-split.test: PASS")
