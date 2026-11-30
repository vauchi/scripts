#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""Seed empty steps and orphan annotations through the lint CLI (private#1448)."""

import runpy
import tempfile
import unittest
from pathlib import Path

FIXTURE = runpy.run_path(str(Path(__file__).with_name("check-implemented-scenarios.test.py")))
LIVE = "// @scenario: duress_pin :: Enable duress mode\n#[test]\nfn enable() {}\n"
EMPTY = '#[then("enabled")]\nasync fn enabled(_w: &mut World) {}\n'


class ScenarioGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        FIXTURE["_tree"](self.root, {"test.rs": LIVE},
                         baseline="duress_pin :: Unlock with <pin>\n")
        self.steps = self.root / "repo" / "steps"
        self.steps.mkdir()
        self.step = self.steps / "identity.rs"
        self.step.write_text(EMPTY, encoding="utf-8")
        self.empty_baseline = self.root / "empty-baseline"
        self.empty_baseline.write_text("identity.rs::enabled\n", encoding="utf-8")

    def run_gate(self, *args):
        return FIXTURE["_run"](self.root, *map(str, args))

    def empty_gate(self, *args):
        return self.run_gate("--fail-on-empty-steps", "--steps", self.steps, *args)

    def test_empty_step_fails_and_names_function(self):
        run = self.empty_gate()
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("identity.rs::enabled", run.stdout)

    def test_nonempty_step_passes(self):
        self.step.write_text(EMPTY.replace("{}", "{ assert_eq!(w.mode(), Mode::Enabled); }"))
        run = self.empty_gate()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("0 empty step", run.stdout)

    def test_existing_empty_step_is_grandfathered(self):
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("1 empty step", run.stdout)

    def test_replacing_an_empty_step_cannot_hide_behind_the_same_count(self):
        self.step.write_text(EMPTY.replace("enabled(_w", "another(_w"))
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("identity.rs::another", run.stdout)

    def test_strict_reports_fixed_baseline_entry(self):
        self.step.write_text(EMPTY.replace("{}", "{ assert_eq!(w.mode(), Mode::Enabled); }"))
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline, "--strict")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("remove from the empty-step baseline", run.stdout)

    def test_write_baseline_then_check_passes(self):
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline, "--write-baseline")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        entries = [line for line in self.empty_baseline.read_text().splitlines()
                   if line and not line.startswith("#")]
        self.assertEqual(entries, ["identity.rs::enabled"])
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline, "--strict")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_writing_an_existing_baseline_cannot_admit_a_new_empty_step(self):
        self.step.write_text(EMPTY.replace("enabled(_w", "another(_w"))
        run = self.empty_gate("--empty-steps-baseline", self.empty_baseline, "--write-baseline")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("identity.rs::another", run.stdout)
        self.assertEqual(self.empty_baseline.read_text(), "identity.rs::enabled\n")

    def test_missing_steps_directory_is_an_error(self):
        run = self.run_gate("--fail-on-empty-steps", "--steps", self.root / "missing")
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)

    def test_empty_directory_is_an_error(self):
        self.step.unlink()
        run = self.empty_gate()
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)

    def test_comments_do_not_turn_empty_steps_into_real_steps(self):
        self.step.write_text(EMPTY.replace("{}", "{ /* TODO: private#1448 */\n // later\n }"))
        run = self.empty_gate()
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("identity.rs::enabled", run.stdout)

    def test_commented_out_steps_and_step_text_in_strings_are_not_definitions(self):
        self.step.write_text(
            '// #[then("old")]\n// fn old() {}\n'
            'const OLD: &str = r##"#[then("old")] fn old() {}"##;\n'
            '#[then("real")]\nfn real(w: &mut World) { assert_eq!(w.count(), 1); }\n')
        run = self.empty_gate()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_nested_multiline_attributes_and_invalid_regex_still_count(self):
        nested = self.steps / "nested"
        nested.mkdir()
        self.step.write_text("")
        (nested / "more.rs").write_text(
            '#[then(\nregex = r##"[invalid"##\n)]\n'
            'pub async fn pending(_w: &mut World) {\n}\n')
        run = self.empty_gate()
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("nested/more.rs::pending", run.stdout)

    def test_missing_or_malformed_empty_baseline_is_an_error(self):
        for body in (None, "311\n"):
            with self.subTest(body=body):
                if body is None:
                    self.empty_baseline.unlink()
                else:
                    self.empty_baseline.write_text(body)
                run = self.empty_gate("--empty-steps-baseline", self.empty_baseline)
                self.assertEqual(run.returncode, 2, run.stdout + run.stderr)

    def test_orphan_annotation_fails_even_with_another_live_proof(self):
        (self.root / "repo" / "deleted.rs").write_text(
            "// @scenario: duress_pin :: Enable duress mode\n")
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("deleted.rs:1", run.stdout)
        self.assertIn("Enable duress mode", run.stdout)

    def test_annotation_on_a_live_test_passes(self):
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_an_orphan_is_not_reported_as_a_test(self):
        (self.root / "repo" / "test.rs").write_text(LIVE.split("#[test]")[0])
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("0 of 2 @implemented scenarios have a test", run.stdout)

    def test_comments_cannot_supply_test_attributes_or_declarations(self):
        for body in ("// #[test]\nfn helper() {}\n",
                     "/*\n#[test]\nfn deleted() {}\n*/\n",
                     "#[test]\nconst DELETED: &str = \"fn deleted() {}\";\n"):
            with self.subTest(body=body):
                (self.root / "repo" / "test.rs").write_text(LIVE.split("#[test]")[0] + body)
                run = self.run_gate("--require-live-tests")
                self.assertEqual(run.returncode, 1, run.stdout + run.stderr)

    def test_annotation_before_helper_or_deleted_test_cannot_claim_next_test(self):
        for body in ("fn helper() {}\n#[test]\nfn other() {}\n",
                     "}\n#[test]\nfn other() {}\n",
                     "#[test]\n// fn deleted() {}\n",
                     "#[test]\nfn deleted();\n"):
            with self.subTest(body=body):
                (self.root / "repo" / "test.rs").write_text(LIVE.split("#[test]")[0] + body)
                run = self.run_gate("--require-live-tests")
                self.assertEqual(run.returncode, 1, run.stdout + run.stderr)

    def test_live_test_syntax_in_supported_languages(self):
        examples = {
            "rs": "#[tokio::test]\nasync fn enabled() {}",
            "swift": "func testEnabled() throws {}",
            "kt": "@Test\nfun `enabled mode`() {}",
            "cs": "[Fact]\npublic void Enabled() {}",
            "py": "def test_enabled():\n    assert mode == 'enabled'",
            "ts": "test('enabled', async () => { expect(mode).toBe('enabled'); });",
            "cpp": "TEST(Mode, Enabled) { EXPECT_EQ(mode, Enabled); }",
            "sh": "test_enabled() { [ \"$mode\" = enabled ]; }",
        }
        for suffix, body in examples.items():
            with self.subTest(suffix=suffix):
                (self.root / "repo" / "test.rs").write_text("")
                path = self.root / "repo" / ("test." + suffix)
                prefix = "#" if suffix in {"py", "sh"} else "//"
                path.write_text(f"{prefix} @scenario: duress_pin :: Enable duress mode\n{body}\n")
                run = self.run_gate("--require-live-tests")
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                path.unlink()

    def test_namespaced_rstest_is_a_live_test(self):
        (self.root / "repo" / "test.rs").write_text(
            LIVE.split("#[test]")[0]
            + '#[rstest::rstest]\n#[case("enabled")]\nfn enabled(#[case] mode: &str) {}\n')
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_planned_orphan_annotations_are_outside_the_live_test_gate(self):
        (self.root / "repo" / "planned.rs").write_text("// @scenario: duress_pin :: Plan only\n")
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_unreadable_source_is_an_error_not_clean_validation(self):
        (self.root / "repo" / "broken.rs").write_bytes(b"\xff")
        run = self.run_gate("--require-live-tests")
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
