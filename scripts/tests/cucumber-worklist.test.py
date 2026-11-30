#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""The importable worklist recipe selects the real step tree (private#1448)."""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

RECIPE = Path(__file__).resolve().parents[2] / "just" / "cucumber.just"


class WorklistRecipeTests(unittest.TestCase):
    def test_recipe_passes_real_step_path_and_forwards_backend_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "scripts" / "scripts" / "cucumber-step-map.py"
            script.parent.mkdir(parents=True)
            script.write_text("import json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            command = ["just", "--justfile", str(RECIPE), "cucumber-worklist"]
            run = subprocess.run(command, cwd=root, text=True, capture_output=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertEqual(json.loads(run.stdout), [
                "worklist", "--steps", "core/vauchi-app/tests/steps",
                "--features", "features", "--tests", "core",
            ])
            script.write_text("raise SystemExit(7)\n")
            run = subprocess.run(command, cwd=root, text=True, capture_output=True)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("exit code 7", run.stderr)


if __name__ == "__main__":
    unittest.main()
