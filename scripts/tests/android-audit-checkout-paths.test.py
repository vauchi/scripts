# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
UI = 'app/src/main/kotlin/app/vauchi/ui'
VIEWS = {
    'check-no-domain-imports-in-views.sh': ('import uniffi.vauchi_platform.MobileTheme', ['--strict']),
    'check-no-domain-conditionals-in-views.sh': ('if (contact.isVerified) render()', []),
    'check-no-isimported-in-views.sh': ('if (contact.isImported) render()', []),
    'check-no-direct-clipboard-writes.sh': ('clipboard.setPrimaryClip(value)', []),
}


class AndroidAuditCheckoutTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.base = Path(self.scratch.name)
        self.env = os.environ.copy()
        self.env.pop('VAUCHI_ANDROID_DISPLAY_ROOT', None)
        self.env['PYTHONDONTWRITEBYTECODE'] = '1'

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
        return path

    def run_script(self, script, root, *args, env=None):
        return subprocess.run(['bash', str(SCRIPTS / script), str(root), *args],
                              env=env or self.env, capture_output=True, text=True, timeout=30)

    def test_metrics_count_the_same_violations_under_both_checkout_names(self):
        metrics = {
            'audit-app-preferences.sh': ('app_pref_callers_android', 1),
            'audit-shell-surface.sh': ('android_mobile_refs', 1),
            'audit-mobile-surface.sh': ('android_mobile_refs', 1),
            'audit-dispatch-purity.sh': ('impure_dispatch_lines_android', 1),
        }
        for name in ('android-app', 'android'):
            root = self.base / name
            self.write(root / name / UI / 'Screen.kt', 'val theme: MobileTheme\n')
            self.write(root / name / 'app/src/main/kotlin/app/vauchi/data/Prefs.kt', 'v.appPreferences()\n')
            self.write(root / name / 'app/src/main/kotlin/app/vauchi/data/PlatformAppEngineDomainDispatch.kt',
                       'rows.filter { it.visible }\n')
            for script, (counter, expected) in metrics.items():
                with self.subTest(checkout=name, script=script):
                    result = self.run_script(script, root)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(json.loads(result.stdout)['totals'][counter], expected)

    def test_view_guards_reject_the_same_violation_under_both_checkout_names(self):
        for name in ('android-app', 'android'):
            for script, (violation, args) in VIEWS.items():
                with self.subTest(checkout=name, script=script):
                    root = self.base / name / script
                    source = self.write(root / name / UI / 'Screen.kt', 'fun render() = Unit\n')
                    clean = self.run_script(script, root, *args)
                    self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
                    source.write_text(violation + '\n')
                    result = self.run_script(script, root, *args)
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(violation, result.stdout)

    def test_view_guards_reject_missing_declared_display_sources(self):
        for name in ('android-app', 'android'):
            for script, (_, args) in VIEWS.items():
                with self.subTest(checkout=name, script=script):
                    root = self.base / name / script
                    self.write(root / name / 'settings.gradle.kts', 'include(":app", ":display")\n')
                    self.write(root / name / UI / 'Screen.kt', 'fun render() = Unit\n')
                    result = self.run_script(script, root, *args)
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertIn('declared display module', result.stderr)

    def test_view_guards_reject_a_failed_scanner(self):
        backend = self.write(self.base / 'bin/rg', '#!/bin/sh\necho fixture-scanner-error >&2\nexit 2\n')
        backend.chmod(0o755)
        env = {**self.env, 'PATH': f"{backend.parent}:{self.env['PATH']}"}
        for name in ('android-app', 'android'):
            for script, (_, args) in VIEWS.items():
                with self.subTest(checkout=name, script=script):
                    root = self.base / name / script
                    self.write(root / name / UI / 'Screen.kt', 'fun render() = Unit\n')
                    result = self.run_script(script, root, *args, env=env)
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertIn('fixture-scanner-error', result.stderr)

    def test_strict_contract_guards_reject_missing_required_android_files(self):
        for name in ('android-app', 'android'):
            root = self.base / name
            (root / name).mkdir(parents=True)
            for script in ('check-core-owned-toast-actions.sh', 'check-core-owned-generic-components.sh'):
                with self.subTest(checkout=name, script=script):
                    result = self.run_script(script, root)
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn('required', result.stderr)
                    self.assertIn(name + '/app/', result.stderr)

    def test_row_coverage_resolves_app_and_declared_display_under_both_names(self):
        for fixture in ('android-app', 'android', 'stub-legacy'):
            name = 'android' if fixture == 'stub-legacy' else fixture
            root = self.base / fixture
            if fixture == 'stub-legacy':
                (root / 'android-app/.gradle').mkdir(parents=True)
            schema = self.write(root / 'row.rs', 'pub struct PresentationRow {\n    pub title: String,\n    pub subtitle: String,\n}\n')
            exemptions = self.write(root / 'exemptions.json', '{}')
            app = self.write(root / name / UI / 'presentation/PresentationNodeRenderer.kt',
                             'row.title\nrow.subtitle\n')
            command = [sys.executable, str(SCRIPTS / 'check-presentation-row-field-coverage.py'),
                       '--workspace', str(root), '--frontend', 'android', '--struct-file', str(schema),
                       '--exemptions', str(exemptions)]
            for layout in ('app', 'display'):
                with self.subTest(checkout=name, layout=layout):
                    source = app
                    if layout == 'display':
                        self.write(root / name / 'settings.gradle.kts', 'include(":app", ":display")\n')
                        source = self.write(root / name / 'display/src/main/kotlin/app/vauchi/ui/presentation/PresentationNodeRenderer.kt',
                                            'row.title\nrow.subtitle\n')
                    clean = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
                    source.write_text('row.title\n')
                    bad = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
                    self.assertIn('never reads `subtitle`', bad.stderr)
                    source.unlink()
                    missing = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(missing.returncode, 2, missing.stdout + missing.stderr)
                    app = self.write(app, 'row.title\nrow.subtitle\n')

    def test_parser_parity_resolves_app_and_declared_display_under_both_names(self):
        for fixture in ('android-app', 'android', 'stub-legacy'):
            name = 'android' if fixture == 'stub-legacy' else fixture
            root = self.base / fixture
            if fixture == 'stub-legacy':
                (root / 'android-app/.gradle').mkdir(parents=True)
            schema = self.write(root / 'enum.rs', 'pub enum PresentationNode {\n    Text,\n    Divider,\n}\n')
            app = self.write(root / name / UI / 'presentation/PresentationParser.kt',
                             '"Text" => render(),\n"Divider" => render(),\n')
            command = [sys.executable, str(SCRIPTS / 'check-component-parser-parity.py'),
                       '--workspace', str(root), '--frontend', 'android', '--protocol', 'presentation',
                       '--enum-file', str(schema)]
            for layout in ('app', 'display'):
                with self.subTest(checkout=name, layout=layout):
                    source = app
                    if layout == 'display':
                        self.write(root / name / 'settings.gradle.kts', 'include(":app", ":display")\n')
                        source = self.write(root / name / 'display/src/main/kotlin/app/vauchi/ui/presentation/PresentationParser.kt',
                                            '"Text" => render(),\n"Divider" => render(),\n')
                    clean = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
                    source.write_text('"Text" => render(),\n')
                    bad = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
                    self.assertIn('Divider', bad.stdout)
                    source.unlink()
                    missing = subprocess.run(command, env=self.env, capture_output=True, text=True)
                    self.assertEqual(missing.returncode, 1, missing.stdout + missing.stderr)
                    app = self.write(app, '"Text" => render(),\n"Divider" => render(),\n')


    def test_stub_canonical_directory_cannot_hide_legacy_sources(self):
        root = self.base / 'stub-legacy'
        (root / 'android-app/.gradle').mkdir(parents=True)
        self.write(root / 'android' / UI / 'Screen.kt', 'val theme: MobileTheme\n')
        self.write(root / 'android/app/src/main/kotlin/app/vauchi/data/Prefs.kt', 'v.appPreferences()\n')
        self.write(root / 'android/app/src/main/kotlin/app/vauchi/data/PlatformAppEngineDomainDispatch.kt',
                   'rows.filter { it.visible }\n')
        for script, counter in (
            ('audit-app-preferences.sh', 'app_pref_callers_android'),
            ('audit-shell-surface.sh', 'android_mobile_refs'),
            ('audit-mobile-surface.sh', 'android_mobile_refs'),
            ('audit-dispatch-purity.sh', 'impure_dispatch_lines_android'),
        ):
            with self.subTest(script=script):
                result = self.run_script(script, root)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(json.loads(result.stdout)['totals'][counter], 1)
        for script, (violation, args) in VIEWS.items():
            with self.subTest(script=script):
                self.write(root / 'android' / UI / 'Screen.kt', violation + '\n')
                result = self.run_script(script, root, *args)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(violation, result.stdout)
        for script in ('check-core-owned-toast-actions.sh', 'check-core-owned-generic-components.sh'):
            with self.subTest(script=script):
                result = self.run_script(script, root)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('android/app/', result.stderr)
        (root / 'android-app/app').mkdir()
        self.write(root / 'android-app/settings.gradle.kts', 'include(":app", ":display")\n')
        for script, (_, args) in VIEWS.items():
            with self.subTest(required_canonical=script):
                result = self.run_script(script, root, *args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn('declared display module', result.stderr)

    def test_real_vocabulary_audit_counts_and_rejects_canonical_sources(self):
        for fixture in ('android-app', 'stub-legacy'):
            with self.subTest(fixture=fixture):
                root = self.base / fixture
                name = 'android' if fixture == 'stub-legacy' else 'android-app'
                if fixture == 'stub-legacy':
                    (root / 'android-app/.gradle').mkdir(parents=True)
                self.write(root / name / UI / 'Screen.kt', 'navigateTo("Contacts")\n')
                snapshot = self.run_script('audit-frontend-vocab.sh', root)
                self.assertEqual(snapshot.returncode, 0, snapshot.stdout + snapshot.stderr)
                self.assertEqual(json.loads(snapshot.stdout)['totals'], {
                    'nav_domain_literals_android': 1, 'nav_domain_literals_ios': 0,
                    'nav_domain_literals_total': 1,
                })
                baseline = self.write(root / 'zero.json', json.dumps({'totals': {
                    'nav_domain_literals_android': 0, 'nav_domain_literals_ios': 0,
                    'nav_domain_literals_total': 0,
                }}, indent=2))
                result = subprocess.run(['bash', str(SCRIPTS / 'audit-frontend-vocab.sh'),
                                         '--check', str(baseline), str(root)], env=self.env,
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('nav_domain_literals_android', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
