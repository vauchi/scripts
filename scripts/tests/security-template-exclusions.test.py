#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""Contract tests for the scanners' excluded paths in
ci-templates/security.yml.

Rust jobs keep Cargo's home inside the project directory: rust-base.yml
sets CARGO_HOME to ${CI_PROJECT_DIR}/.cargo, core gives some jobs
.cargo-architecture and .cargo-i386, and GIT_CLEAN_FLAGS keeps .cargo/
between jobs. The scanners then read third-party crate sources unless
these directories are excluded; on 2026-11-29 core main's
security:sast-severity failed on dbg! findings inside
.cargo/registry/src (vauchi/private#1427)."""

import unittest
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
TEMPLATE = REPO / "ci-templates" / "security.yml"
CARGO_HOMES = (".cargo/", ".cargo-*/")


class GitLabLoader(yaml.SafeLoader):
    pass


GitLabLoader.add_constructor("!reference", lambda loader, node: loader.construct_sequence(node))


def excluded(variable):
    raw = yaml.load(TEMPLATE.read_text(), Loader=GitLabLoader)["variables"][variable]
    return {entry.strip() for entry in raw.split(",") if entry.strip()}


class ScannerExclusionsTest(unittest.TestCase):
    def test_sast_skips_every_in_project_cargo_home(self):
        for path in CARGO_HOMES:
            with self.subTest(path=path):
                self.assertIn(path, excluded("SAST_EXCLUDED_PATHS"))

    def test_secret_detection_skips_every_in_project_cargo_home(self):
        for path in CARGO_HOMES:
            with self.subTest(path=path):
                self.assertIn(path, excluded("SECRET_DETECTION_EXCLUDED_PATHS"))

    def test_the_secret_list_has_no_space_an_untrimmed_reader_would_keep(self):
        """Theory under test (vauchi/private#1427): the secrets analyzer
        splits on commas without trimming, so " .cargo/" never matched."""
        raw = yaml.load(TEMPLATE.read_text(), Loader=GitLabLoader)["variables"][
            "SECRET_DETECTION_EXCLUDED_PATHS"
        ]
        self.assertEqual([entry for entry in raw.split(",") if entry != entry.strip()], [])

    def test_the_build_output_stays_excluded(self):
        for variable in ("SAST_EXCLUDED_PATHS", "SECRET_DETECTION_EXCLUDED_PATHS"):
            with self.subTest(variable=variable):
                self.assertIn("target/", excluded(variable))

    def test_source_directories_are_still_scanned(self):
        for variable in ("SAST_EXCLUDED_PATHS", "SECRET_DETECTION_EXCLUDED_PATHS"):
            with self.subTest(variable=variable):
                self.assertTrue(excluded(variable).isdisjoint({"src/", "scripts/", "ci/", "*", "**"}))


if __name__ == "__main__":
    unittest.main()
