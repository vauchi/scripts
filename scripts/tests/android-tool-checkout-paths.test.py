# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


class AndroidToolCheckoutTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.base = Path(self.scratch.name)

    def write(self, path, text, executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
        if executable:
            path.chmod(0o755)
        return path

    def copy_script(self, root, name):
        destination = root / 'scripts/scripts' / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPTS / name, destination)
        return destination

    def test_stamps_accept_both_checkout_names(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                result = subprocess.run(
                    ['bash', '-c', 'source "$1"; stamp_file "$2"; stamp_repo_from_dir "$2"',
                     '_', str(SCRIPTS / 'stamp.sh'), name],
                    env={**os.environ, '_STAMP_WS_ROOT': str(self.base)},
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines(),
                                 [str(self.base / name / '.gradle/.checks-passed'), name])

    def test_stamps_follow_the_resolved_checkout_and_never_create_a_second_directory(self):
        for registry in ('android', 'android-app'):
            for checkout in ('android', 'android-app'):
                with self.subTest(registry=registry, checkout=checkout), tempfile.TemporaryDirectory() as scratch:
                    root = Path(scratch)
                    self.write(root / 'CLAUDE.md', '')
                    for name in ('resolve-repo.sh', 'lib/repo-registry.py'):
                        target = root / 'scripts/scripts' / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(SCRIPTS / name, target)
                    self.write(root / 'repos.toml',
                               f'[[repo]]\nname = "{registry}"\npath = "{registry}"\ntoolchain = "gradle"\n')
                    app = root / checkout
                    app.mkdir()
                    subprocess.run(['git', 'init', '-q', str(app)], check=True)
                    subprocess.run(['git', '-C', str(app), '-c', 'user.name=Fixture',
                                    '-c', 'user.email=fixture@example.invalid', 'commit', '-q',
                                    '--allow-empty', '-m', 'fixture'], check=True)
                    result = subprocess.run(
                        ['bash', '-c', 'source "$1"; stamp_write android-app; '
                         'stamp_file android-app; stamp_valid android-app', '_', str(SCRIPTS / 'stamp.sh')],
                        cwd=root, env={**os.environ, '_STAMP_WS_ROOT': str(root)},
                        capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    stamp = app / '.gradle/.checks-passed'
                    self.assertEqual(result.stdout.strip(), str(stamp))
                    head = subprocess.check_output(['git', '-C', str(app), 'rev-parse', 'HEAD'], text=True)
                    self.assertEqual(stamp.read_text(), head)
                    alternate = root / ('android' if checkout == 'android-app' else 'android-app')
                    self.assertFalse(alternate.exists())

    def test_gallery_collects_both_checkout_names_without_renaming_output(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                root = self.base / name
                script = self.copy_script(root, 'vrt-gallery.sh')
                self.write(root / name / 'app/src/screenshotTestDebug/reference/app/vauchi/CoreUIComponentScreenshotTestsKt/fixture.png',
                           'image fixture')
                result = subprocess.run(['bash', str(script), '--no-open'], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                output = root / 'tmp/vrt-gallery/images/android/fixture.png'
                self.assertEqual(output.is_file(), True)
                self.assertEqual(output.read_text(), 'image fixture')
                self.assertIn('Android: 1', result.stdout)

    def test_ide_setup_verifies_the_selected_checkout_with_only_fixture_tools(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                root = self.base / name
                script = self.copy_script(root, 'ide/android-studio-ide-setup.sh')
                self.write(root / 'core/scripts/build-android.sh', '#!/bin/sh\nexit 0\n', True)
                self.write(root / 'bin/rustc', '#!/bin/sh\necho fixture-rustc\n', True)
                self.write(root / 'bin/cargo', '#!/bin/sh\nexit 0\n', True)
                self.write(root / 'bin/rustup', '#!/bin/sh\nprintf "aarch64-linux-android\\nx86_64-linux-android\\n"\n', True)
                ndk = root / 'ndk'
                (ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin').mkdir(parents=True)
                for arch in ('arm64-v8a', 'x86_64'):
                    self.write(root / name / f'app/src/main/jniLibs/{arch}/libvauchi_platform.so', 'fixture')
                self.write(root / name / 'app/src/main/kotlin/uniffi/vauchi_platform/vauchi_platform.kt', 'fixture')
                result = subprocess.run(['bash', str(script)], capture_output=True, text=True,
                                        env={**os.environ, 'ANDROID_NDK_HOME': str(ndk),
                                             'PATH': f"{root / 'bin'}:{os.environ['PATH']}"})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn('not found', result.stdout)
                self.assertIn(f"navigate to: {root / name}", result.stdout)

    def test_device_gate_checks_selected_artifacts_before_any_device_action(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name):
                root = self.base / name
                script = self.copy_script(root, 'device-gate.sh')
                self.write(root / 'just/device-test-lib.sh',
                           'RED=""\nGREEN=""\nYELLOW=""\nNC=""\n'
                           'dt_detect_android_device() { echo fixture-device; }\n')
                self.write(root / 'bin/just', '#!/bin/sh\necho forbidden-build >&2\nexit 99\n', True)
                artifact = f'{name}/app/src/main/jniLibs/arm64-v8a/libvauchi_platform.so'
                bindings = f'{name}/app/src/local-bindings/kotlin/uniffi/vauchi_platform/vauchi_platform.kt'
                self.write(root / artifact, 'native fixture')
                self.write(root / bindings, 'bindings fixture')
                args_file = root / 'abi-args'
                backend = self.write(root / 'scripts/scripts/check-binding-abi.sh',
                                     '#!/bin/sh\nprintf "%s\\n" "$@" > "$ABI_ARGS"\nexit 7\n', True)
                env = {**os.environ, 'ABI_ARGS': str(args_file), 'ANDROID_SERIAL': 'fixture-device',
                       'PATH': f"{root / 'bin'}:{os.environ['PATH']}"}
                result = subprocess.run(['bash', str(script), 'android'], env=env,
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(args_file.is_file(), True)
                self.assertEqual(args_file.read_text().splitlines(),
                                 ['--platform', 'android', '--artifact', artifact, '--bindings', bindings])
                self.assertNotIn('forbidden-build', result.stdout + result.stderr)
                backend.unlink()
                missing = subprocess.run(['bash', str(script), 'android'], env=env,
                                         capture_output=True, text=True, timeout=30)
                self.assertEqual(missing.returncode, 1, missing.stdout + missing.stderr)
                self.assertIn('ABI parity check failed', missing.stdout + missing.stderr)


if __name__ == '__main__':
    unittest.main()
