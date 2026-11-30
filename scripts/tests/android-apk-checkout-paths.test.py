# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
DEBUG_APK = 'app/build/outputs/apk/debug/app-debug.apk'


class AndroidApkCheckoutTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.env = os.environ.copy()
        for name in ('ANDROID_APK_PATH', 'ANDROID_DIR', '_E2E_DEFAULT_ANDROID_APK_PATH'):
            self.env.pop(name, None)
        for name in ('dev/_common.sh', 'e2e/config.env', 'e2e/lib/common.sh', 'e2e/lib/android.sh'):
            target = self.root / 'scripts/scripts' / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(SCRIPTS / name, target)
        self.e2e = self.root / 'scripts/scripts/e2e'

    def apk(self, relative):
        target = self.root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text('apk fixture')
        return target

    def find_apk(self, *args, env=None):
        return subprocess.run([
            'bash', '-c',
            'source "$1/lib/common.sh"; source "$1/lib/android.sh"; shift; android_find_apk "$@"',
            '_', str(self.e2e), *args,
        ], env=env or self.env, capture_output=True, text=True, timeout=30)

    def dev_directory(self, env=None, cwd=None):
        return subprocess.run([
            'bash', '-c', 'source "$1"; printf "%s\\n" "$ANDROID_DIR" "$ANDROID_CACHE_DIR"',
            '_', str(self.root / 'scripts/scripts/dev/_common.sh'),
        ], env=env or self.env, cwd=cwd, capture_output=True, text=True, timeout=30)

    def test_dev_directory_prefers_canonical_checkout_and_preserves_cache_namespace(self):
        (self.root / 'android-app').mkdir()
        (self.root / 'android').mkdir()
        result = self.dev_directory()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(),
                         [str(self.root / 'android-app'), str(self.root / 'cache/android')])

    def test_dev_directory_keeps_legacy_checkout_and_explicit_override(self):
        (self.root / 'android').mkdir()
        legacy = self.dev_directory()
        self.assertEqual(legacy.returncode, 0, legacy.stderr)
        self.assertEqual(legacy.stdout.splitlines()[0], str(self.root / 'android'))
        custom = self.dev_directory(env={**self.env, 'ANDROID_DIR': '/custom/application checkout'})
        self.assertEqual(custom.returncode, 0, custom.stderr)
        self.assertEqual(custom.stdout.splitlines()[0], '/custom/application checkout')

    def test_config_uses_canonical_relative_default_and_keeps_explicit_override(self):
        for value in (None, 'custom/debug.apk', '/custom/artifact.apk'):
            with self.subTest(override=value):
                env = self.env if value is None else {**self.env, 'ANDROID_APK_PATH': value}
                result = subprocess.run([
                    'bash', '-c', 'source "$1"; printf "%s\\n" "$ANDROID_APK_PATH"',
                    '_', str(self.e2e / 'config.env'),
                ], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), value or f'android-app/{DEBUG_APK}')

    def test_finder_uses_each_checkout_when_it_is_the_only_one_present(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                target = self.apk(f'{name}/{DEBUG_APK}')
                result = self.find_apk()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), str(target))
                shutil.rmtree(self.root / name)

    def test_finder_prefers_canonical_checkout_when_both_have_apks(self):
        target = self.apk(f'android-app/{DEBUG_APK}')
        self.apk(f'android/{DEBUG_APK}')
        result = self.find_apk()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), str(target))

    def test_finder_rejects_old_apk_when_canonical_checkout_is_unbuilt(self):
        (self.root / 'android-app').mkdir()
        self.apk(f'android/{DEBUG_APK}')
        result = self.find_apk()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout, '')

    def test_finder_searches_only_the_selected_checkout_for_other_debug_apks(self):
        target = self.apk('android-app/app/build/outputs/apk/demo/debug/app-demo-debug.apk')
        self.apk(f'android/{DEBUG_APK}')
        result = self.find_apk()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), str(target))

    def test_explicit_environment_apk_can_select_relative_or_absolute_artifacts(self):
        self.apk(f'android-app/{DEBUG_APK}')
        target = self.apk('artifacts/custom debug.apk')
        for value in ('artifacts/custom debug.apk', str(target)):
            with self.subTest(override=value):
                result = self.find_apk(env={**self.env, 'ANDROID_APK_PATH': value})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), str(target))

    def test_missing_explicit_environment_apk_does_not_fall_back(self):
        self.apk(f'android-app/{DEBUG_APK}')
        self.apk(f'android/{DEBUG_APK}')
        result = self.find_apk(env={**self.env, 'ANDROID_APK_PATH': 'missing/custom.apk'})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout, '')

    def test_explicit_argument_is_authoritative_even_if_missing_or_empty(self):
        self.apk(f'android-app/{DEBUG_APK}')
        self.apk(f'android/{DEBUG_APK}')
        target = self.apk('artifacts/argument.apk')
        present = self.find_apk(str(target))
        self.assertEqual(present.returncode, 0, present.stderr)
        self.assertEqual(present.stdout.strip(), str(target))
        for value in ('missing/argument.apk', ''):
            with self.subTest(argument=value):
                result = self.find_apk(value)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(result.stdout, '')

    def test_unbuilt_selected_checkout_reports_no_apk(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                (self.root / name).mkdir()
                result = self.find_apk()
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(result.stdout, '')
                (self.root / name).rmdir()


    def test_dev_directory_rejects_an_explicit_empty_override(self):
        result = self.dev_directory(env={**self.env, 'ANDROID_DIR': ''})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('ANDROID_DIR', result.stderr)

    def test_dev_relative_override_is_rooted_at_the_project(self):
        unrelated = self.root / 'elsewhere'
        unrelated.mkdir()
        result = self.dev_directory(env={**self.env, 'ANDROID_DIR': 'custom application'}, cwd=unrelated)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[0], str(self.root / 'custom application'))

    def test_finder_rejects_multiple_fallback_debug_apks(self):
        self.apk('android-app/app/build/outputs/apk/one/debug/one.apk')
        self.apk('android-app/app/build/outputs/apk/two/debug/two.apk')
        result = self.find_apk()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout, '')
        self.assertIn('multiple', result.stderr.lower())

    def test_exact_default_apk_wins_over_multiple_other_debug_apks(self):
        target = self.apk(f'android-app/{DEBUG_APK}')
        self.apk('android-app/app/build/outputs/apk/one/debug/one.apk')
        self.apk('android-app/app/build/outputs/apk/two/debug/two.apk')
        result = self.find_apk()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), str(target))


if __name__ == '__main__':
    unittest.main()
