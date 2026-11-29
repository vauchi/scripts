#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — installed metrics collectors must not omit component projects."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import unquote, urlsplit


SCRIPTS = Path(__file__).resolve().parents[1]
COMPONENTS = (
    "android-display", "android-hw", "apple-display", "apple-hw", "cli-display",
    "gtk-display", "linux-app", "linux-hw", "qt-display", "tui-display",
    "windows-app", "windows-display", "windows-hw",
)
HTTP = r'''
import json, os, sys
from urllib.parse import parse_qs, urlsplit
url = next(value for value in sys.argv[1:] if value.startswith("https://"))
with open(os.environ["REQUESTS"], "a") as stream:
    stream.write(url + "\n")
status = "200"
if "/groups/" in url:
    status = os.environ.get("SCOPE_STATUS", "200")
    body = json.load(open(os.environ["PROJECTS"])) if status == "200" else {"message": "forbidden"}
    if status == "200" and os.environ.get("PAGINATE") == "1":
        page = parse_qs(urlsplit(url).query).get("page", ["1"])[0]
        if page == "1":
            body = [{"path": f"private-{i}", "path_with_namespace": f"vauchi/private-{i}",
                     "visibility": "private"} for i in range(100)]
elif any(part in url for part in ("/pipelines", "/jobs", "/merge_requests", "/branches")):
    body = []
else:
    body = {}
print(json.dumps(body), end="")
if "-w" in sys.argv or "--write-out" in sys.argv:
    print("\n" + status, end="")
if status != "200" and any(arg in sys.argv for arg in ("-f", "--fail", "--fail-with-body")):
    sys.exit(22)
'''


class MetricsScopeTests(unittest.TestCase):
    def run_collector(self, name, failed_scope=False, paginate=False, local_registry=False):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            workspace = root / "workspace"
            workspace.mkdir()
            if local_registry:
                (workspace / "repos.toml").write_text("\n".join(
                    f'[[repo]]\nname="{path}"\npath="{path}"\npublic=true\n'
                    for path in ("core", "e2e", *COMPONENTS)
                ))
            bin_dir = root / "bin"
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text(f"#!{sys.executable}\n" + HTTP)
            curl.chmod(0o755)
            projects = root / "projects.json"
            projects.write_text(json.dumps([
                {"path": path, "path_with_namespace": f"vauchi/{path}", "visibility": "public"}
                for path in ("core", "e2e", *COMPONENTS)
            ]))
            requests = root / "requests"
            requests.touch()
            options = ["--ci", "--dry-run"] if name.startswith("ci/") else ["--gitlab", "--json"]
            result = subprocess.run(
                [shutil.which("bash"), str(SCRIPTS / name), *options],
                cwd=workspace, text=True, capture_output=True, timeout=90,
                env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                     "VAUCHI_ROOT": str(workspace), "PRIVATE_DIR": str(workspace / "_private"),
                     "GITLAB_TOKEN": "fixture", "CI_JOB_TOKEN": "fixture",
                     "PROJECTS": str(projects), "REQUESTS": str(requests),
                     "PAGINATE": "1" if paginate else "0",
                     "SCOPE_STATUS": "403" if failed_scope else "200"},
            )
            return result, requests.read_text().splitlines()

    def test_standalone_collectors_visit_every_component_without_a_workspace_registry(self):
        for name in ("engineering-metrics.sh", "ci/metrics-push.sh"):
            with self.subTest(collector=name):
                result, requests = self.run_collector(name)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                queried = {
                    unquote(urlsplit(url).path.split("/projects/", 1)[1].split("/", 1)[0])
                    for url in requests if "/projects/" in urlsplit(url).path
                }
                self.assertEqual(sorted(f"vauchi/{name}" for name in COMPONENTS if f"vauchi/{name}" not in queried), [])

    def test_scope_failure_cannot_be_replaced_by_a_partial_hardcoded_project_list(self):
        for name in ("engineering-metrics.sh", "ci/metrics-push.sh"):
            with self.subTest(collector=name):
                result, requests = self.run_collector(name, failed_scope=True)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([url for url in requests if "/projects/" in urlsplit(url).path], [])

    def test_pagination_does_not_lose_components_or_query_private_projects(self):
        for name in ("engineering-metrics.sh", "ci/metrics-push.sh"):
            with self.subTest(collector=name):
                result, requests = self.run_collector(name, paginate=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(any("page=2" in url for url in requests))
                self.assertTrue(any("android-display" in unquote(url) for url in requests))
                self.assertFalse(any("/projects/vauchi%2Fprivate-" in url for url in requests))

    def test_local_registry_supplies_scope_when_group_api_is_denied(self):
        for name in ("engineering-metrics.sh", "ci/metrics-push.sh"):
            with self.subTest(collector=name):
                result, requests = self.run_collector(name, failed_scope=True, local_registry=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(any("/groups/" in url for url in requests))
                self.assertTrue(any("windows-display" in unquote(url) for url in requests))


if __name__ == "__main__":
    unittest.main()
