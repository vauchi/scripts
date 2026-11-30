# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""Catalog and validator changes must both reach strict locale validation."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


class LocalePushTests(unittest.TestCase):
    # @internal — exercise the shared hook with the refs Git supplies on push
    def test_push_rejects_invalid_catalog(self):
        for with_test in (False, True):
            with self.subTest(with_test=with_test), tempfile.TemporaryDirectory() as temp:
                repo = Path(temp) / "locales"
                tests = repo / "scripts/tests"
                tests.mkdir(parents=True)
                shutil.copytree(ROOT / "LICENSES", repo / "LICENSES")
                (repo / "REUSE.toml").write_text(
                    'version = 1\n[[annotations]]\npath = ["**"]\n'
                    'SPDX-FileCopyrightText = "2026 Mattia Egloff"\n'
                    'SPDX-License-Identifier = "GPL-3.0-or-later"\n'
                )
                (repo / "scripts/validate.py").write_text(
                    "import json, sys\n"
                    "from pathlib import Path\n"
                    "if '--strict' in sys.argv and not json.loads(Path('en.json').read_text()):\n"
                    "    sys.exit('strict validation rejected the empty catalog')\n"
                )

                def git(*args):
                    return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()

                git("init", "-q", "-b", "main")
                git("config", "user.name", "Locale gate test")
                git("config", "user.email", "test@example.org")
                catalog = repo / "en.json"
                catalog.write_text('{"hello": "Hello"}\n')
                git("add", ".")
                git("commit", "-qm", "Fixture base")
                git("update-ref", "refs/remotes/origin/main", "HEAD")
                git("switch", "-qc", "issue/728")
                catalog.write_text("{}\n")
                if with_test:
                    (tests / "test_catalog.py").write_text("import unittest\n")
                git("add", ".")
                git("commit", "-qm", "Change catalog")

                ref = git("symbolic-ref", "HEAD")
                result = subprocess.run(
                    [ROOT / "hooks/pre-push", "origin", str(repo)],
                    cwd=repo, input=f"{ref} {git('rev-parse', 'HEAD')} {ref} {'0' * 40}\n",
                    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=45,
                )
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("strict validation rejected the empty catalog", result.stdout)


if __name__ == "__main__":
    unittest.main()
