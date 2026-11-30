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


def recipe_body() -> str:
    """The recipe's one command line, read from the file: the CI image has no just."""
    lines = RECIPE.read_text(encoding="utf-8").splitlines()
    start = lines.index("cucumber-worklist:")
    body = [line.strip() for line in lines[start + 1:] if line.startswith("    ")]
    assert len(body) == 1, body
    return body[0]


class WorklistRecipeTests(unittest.TestCase):
    def test_recipe_passes_real_step_path_and_forwards_backend_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "scripts" / "scripts" / "cucumber-step-map.py"
            script.parent.mkdir(parents=True)
            script.write_text("import json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            command = ["sh", "-c", recipe_body()]
            run = subprocess.run(command, cwd=root, text=True, capture_output=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertEqual(json.loads(run.stdout), [
                "worklist", "--steps", "core/vauchi-app/tests/steps",
                "--features", "features", "--tests", "core",
            ])
            script.write_text("raise SystemExit(7)\n")
            run = subprocess.run(command, cwd=root, text=True, capture_output=True)
            self.assertEqual(run.returncode, 7)


if __name__ == "__main__":
    unittest.main()
