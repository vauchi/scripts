#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — native package runners report the actual compatible work."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


class DotnetPackageRunnerTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.root = Path(self.scratch.name) / "package with spaces"
        self.root.mkdir()
        self.bin = self.root.parent / "bin"
        self.bin.mkdir()
        self.log = self.root.parent / "commands"
        for name, text in {
            "dotnet": '#!/bin/sh\nprintf "%s\\0" "$@" >> "$DOTNET_LOG"\nprintf "\\n" >> "$DOTNET_LOG"\nexit "${DOTNET_EXIT:-0}"\n',
            "uname": '#!/bin/sh\nprintf "%s\\n" "$HOST_KIND"\n',
        }.items():
            program = self.bin / name
            program.write_text(text)
            program.chmod(0o755)

    def tearDown(self):
        self.scratch.cleanup()

    def project(self, name, framework="net8.0", winui=False):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"<Project><PropertyGroup><TargetFramework>{framework}</TargetFramework>"
                        f"<UseWinUI>{str(winui).lower()}</UseWinUI></PropertyGroup></Project>")
        return path

    def run_script(self, script="dotnet-build.sh", host="Linux", failure=0, *options):
        result = subprocess.run(
            [BASH, str(SCRIPTS / script), str(self.root), *options], capture_output=True,
            text=True, timeout=15,
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}",
                 "DOTNET_LOG": str(self.log), "DOTNET_EXIT": str(failure), "HOST_KIND": host},
        )
        commands = [line.split("\0")[:-1] for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return result, commands

    def test_builds_the_portable_library_and_excludes_tests_and_windows_projects(self):
        portable = self.project("src/Hw/Hw.csproj")
        self.project("tests/Hw.Tests/Hw.Tests.csproj")
        self.project("src/Hw.Native/Hw.Native.csproj", "net8.0-windows10.0.22621.0")
        result, commands = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(commands, [["build", str(portable), "--nologo"]])
        self.assertIn("SKIP src/Hw.Native/Hw.Native.csproj", result.stdout)

    def test_windows_builds_winui_with_the_required_platform(self):
        project = self.project("src/Display/Display.csproj", "net8.0-windows10.0.22621.0", True)
        result, commands = self.run_script(host="MINGW64_NT-10.0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(commands, [["build", str(project), "--nologo", "-p:Platform=x64", "-p:EnableMsixTooling=true"]])

    def test_a_failing_build_is_reported_with_its_project(self):
        project = self.project("src/Hw/Hw.csproj")
        result, commands = self.run_script(failure=9)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(commands, [["build", str(project), "--nologo"]])
        self.assertIn("FAILED: dotnet build src/Hw/Hw.csproj", result.stderr)

    def test_empty_or_windows_only_inputs_cannot_claim_a_build(self):
        for windows_only in (False, True):
            with self.subTest(windows_only=windows_only):
                if windows_only:
                    self.project("src/Display/Display.csproj", "net8.0-windows10.0.22621.0")
                result, commands = self.run_script()
                self.assertEqual(result.returncode, 1)
                self.assertEqual(commands, [])
                self.assertIn("no compatible .NET production project", result.stderr)

    def test_daily_checks_require_execution_while_the_pre_push_mode_can_defer_to_ci(self):
        self.project("tests/Display.Tests/Display.Tests.csproj", "net8.0-windows10.0.22621.0")
        result, commands = self.run_script("dotnet-check.sh")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(commands, [])
        result, commands = self.run_script("dotnet-check.sh", "Linux", 0, "--require-compatible")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(commands, [])
        self.assertIn("no compatible .NET test project", result.stderr)


if __name__ == "__main__":
    unittest.main()
