#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — evidence tools use current component checkout names."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]


class ComponentPathTests(unittest.TestCase):
    def test_gallery_collects_renamed_component_baselines(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            installed = root / "scripts/scripts"
            installed.mkdir(parents=True)
            shutil.copy2(SCRIPTS / "vrt-gallery.sh", installed)
            for name in ("gtk-display", "qt-display"):
                path = root / name / "tests/atspi/snapshots/baseline/probe.png"
                path.parent.mkdir(parents=True)
                path.write_bytes(b"fixture image, copied without decoding")
            snap = root / "tui-display/tests/it/snapshots/snapshot_tests__probe.snap"
            snap.parent.mkdir(parents=True)
            snap.write_text("---\nsource: probe\n---\ncomponent snapshot content\n")
            result = subprocess.run(["bash", str(installed / "vrt-gallery.sh"), "--no-open"],
                                    capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            gallery = root / "tmp/vrt-gallery"
            self.assertTrue((gallery / "images/linux-gtk/probe.png").is_file())
            self.assertTrue((gallery / "images/linux-qt/probe.png").is_file())
            self.assertIn("component snapshot content", (gallery / "index.html").read_text())

    def test_linux_gate_runs_the_current_gtk_checkout_and_reports_backend_failure(self):
        for backend_exit in (0, 9):
            with self.subTest(backend_exit=backend_exit), tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                installed = root / "scripts/scripts"
                installed.mkdir(parents=True)
                shutil.copy2(SCRIPTS / "device-gate.sh", installed)
                helpers = root / "just"
                helpers.mkdir()
                (helpers / "device-test-lib.sh").write_text('RED=""; YELLOW=""; GREEN=""; NC=""\n')
                gate = root / "gtk-display/tests/atspi/run-tests.sh"
                gate.parent.mkdir(parents=True)
                gate.write_text(f'#!/bin/sh\necho invoked > "$GATE_CALLED"\nexit {backend_exit}\n')
                called = root / "called"
                result = subprocess.run(["bash", str(installed / "device-gate.sh"), "linux", "--skip-build"],
                                        cwd=root, capture_output=True, text=True, timeout=20,
                                        env={**os.environ, "DISPLAY": ":fixture", "GATE_CALLED": str(called)})
                self.assertTrue(called.is_file(), result.stdout + result.stderr)
                self.assertEqual(result.returncode == 0, backend_exit == 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
