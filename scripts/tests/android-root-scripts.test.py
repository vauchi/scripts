# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]


class AndroidRootScriptsTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.env = os.environ.copy()
        self.env.pop('ANDROID_DIR', None)
        self.write('CLAUDE.md', '')
        for name in ('clean.sh', 'wire-bindings-local.sh', 'wire-bindings-remote.sh', 'scripts/resolve-repo.sh'):
            destination = self.root / 'scripts' / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / name, destination)

    def write(self, relative, value):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value)
        return path

    def checkout(self, name):
        self.write(f'{name}/.git', 'fixture checkout marker')
        self.write(f'{name}/app/build.gradle.kts', 'val useLocalBindings = true\n')
        self.write(f'{name}/app/src/main/jniLibs/arm64-v8a/fixture.so', 'native fixture')
        self.write(f'{name}/app/src/local-bindings/kotlin/uniffi/fixture.kt', 'bindings fixture')

    def run_script(self, name, *args, env=None, cwd=None):
        return subprocess.run(['bash', str(self.root / 'scripts' / name), *args],
                              cwd=cwd or self.root.parent, env=env or self.env,
                              capture_output=True, text=True, timeout=30)

    def test_local_wiring_checks_both_checkout_layouts(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                self.checkout(name)
                result = self.run_script('wire-bindings-local.sh', '--android')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('Android ready for local bindings', result.stdout)
                self.assertIn(str(self.root / name), result.stdout)
                self.assertEqual((self.root / name / 'app/build.gradle.kts').read_text(),
                                 'val useLocalBindings = true\n')
                shutil.rmtree(self.root / name)

    def test_local_wiring_rejects_unbuilt_canonical_even_with_valid_legacy(self):
        self.checkout('android')
        self.write('android-app/.git', 'canonical checkout marker')
        result = self.run_script('wire-bindings-local.sh', '--android')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('local bindings not found', result.stdout)

    def test_local_wiring_preserves_required_gradle_flag_check(self):
        self.checkout('android-app')
        self.write('android-app/app/build.gradle.kts', 'dependencies {}\n')
        result = self.run_script('wire-bindings-local.sh', '--android')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing useLocalBindings flag', result.stdout)

    def test_wiring_scripts_honor_explicit_checkout_paths(self):
        self.checkout('custom application')
        for script in ('wire-bindings-local.sh', 'wire-bindings-remote.sh'):
            with self.subTest(script=script):
                result = self.run_script(script, '--android',
                                         env={**self.env, 'ANDROID_DIR': str(self.root / 'custom application')})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(self.root / 'custom application'), result.stdout)

    def test_remote_wiring_hints_name_the_actual_checkout_without_deleting_bindings(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                self.checkout(name)
                result = self.run_script('wire-bindings-remote.sh', '--android')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(self.root / name), result.stdout)
                self.assertEqual((self.root / name / 'app/src/main/jniLibs/arm64-v8a/fixture.so').read_text(),
                                 'native fixture')
                shutil.rmtree(self.root / name)

    def test_clean_removes_only_selected_android_build_artifacts(self):
        artifacts = ('.gradle/cache', 'build/output', 'app/build/output', '.idea/workspace.xml', 'local.properties')
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                self.checkout(name)
                for relative in artifacts:
                    self.write(f'{name}/{relative}', 'build artifact')
                result = self.run_script('clean.sh')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([p for p in artifacts if (self.root / name / p).exists()], [])
                self.assertEqual((self.root / name / 'app/build.gradle.kts').read_text(),
                                 'val useLocalBindings = true\n')
                shutil.rmtree(self.root / name)

    def test_clean_preserves_legacy_artifacts_when_canonical_checkout_exists(self):
        self.checkout('android-app')
        self.checkout('android')
        self.write('android-app/.gradle/cache', 'new artifact')
        old = self.write('android/.gradle/cache', 'legacy artifact')
        result = self.run_script('clean.sh')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / 'android-app/.gradle/cache').exists(), False)
        self.assertEqual(old.read_text(), 'legacy artifact')

    def test_clean_honors_explicit_checkout_and_rejects_empty_override(self):
        self.checkout('custom application')
        cache = self.write('custom application/.gradle/cache', 'artifact')
        result = self.run_script('clean.sh', env={**self.env, 'ANDROID_DIR': str(self.root / 'custom application')})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(cache.exists(), False)
        self.write('custom application/.gradle/cache', 'retained')
        bad = self.run_script('clean.sh', env={**self.env, 'ANDROID_DIR': ''})
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.assertEqual(cache.read_text(), 'retained')


    def test_relative_overrides_are_rooted_at_workspace_from_unrelated_cwd(self):
        self.checkout('custom application')
        unrelated = self.root / 'elsewhere'
        self.checkout('elsewhere/custom application')
        sentinel = self.write('elsewhere/custom application/.gradle/keep', 'unrelated artifact')
        selected = self.write('custom application/.gradle/cache', 'selected artifact')
        for script, args in (('clean.sh', ()), ('wire-bindings-local.sh', ('--android',)),
                             ('wire-bindings-remote.sh', ('--android',))):
            with self.subTest(script=script):
                result = self.run_script(script, *args, cwd=unrelated,
                                         env={**self.env, 'ANDROID_DIR': 'custom application'})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(self.root / 'custom application'), result.stdout)
                self.assertEqual(sentinel.read_text(), 'unrelated artifact')
        self.assertEqual(selected.exists(), False)

    def test_invalid_override_identity_is_rejected_before_any_mutation(self):
        unrelated = self.root / 'elsewhere'
        unrelated.mkdir()
        for identity in ('missing-git', 'missing-gradle', 'missing-both'):
            target = self.root / identity
            cache = self.write(f'{identity}/.gradle/cache', 'invalid target retained')
            if identity == 'missing-git':
                self.write(f'{identity}/app/build.gradle.kts', 'val useLocalBindings = true\n')
            if identity == 'missing-gradle':
                self.write(f'{identity}/.git', 'fixture identity')
            for script in ('clean.sh', 'wire-bindings-local.sh', 'wire-bindings-remote.sh'):
                with self.subTest(identity=identity, script=script):
                    ios = self.write('ios/Vauchi.xcworkspace/keep', 'ios retained')
                    rust = self.write('code/target/keep', 'rust retained')
                    result = self.run_script(script, cwd=unrelated,
                                             env={**self.env, 'ANDROID_DIR': str(target)})
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn('ANDROID_DIR', result.stdout + result.stderr)
                    self.assertEqual(cache.read_text(), 'invalid target retained')
                    self.assertEqual(ios.read_text(), 'ios retained')
                    self.assertEqual(rust.read_text(), 'rust retained')


if __name__ == '__main__':
    unittest.main()
