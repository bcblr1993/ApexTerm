import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class ReleaseBuildGateTests(unittest.TestCase):
    def test_preflight_only_cannot_start_or_modify_release_build(self):
        for bash in ['bash', '/bin/bash']:
            with self.subTest(bash=bash), tempfile.TemporaryDirectory() as directory:
                workspace = Path(directory)
                artifact = workspace / '.build' / 'ApexTerm.app' / 'user-file'
                artifact.parent.mkdir(parents=True)
                artifact.write_text('preserve existing artifact')
                marker = workspace / 'command-started'
                for name in ['git', 'swift', 'codesign']:
                    tool = workspace / name
                    tool.write_text(f'#!/bin/sh\ntouch "{marker}"\nexit 0\n')
                    tool.chmod(0o755)
                environment = os.environ.copy()
                environment['PATH'] = str(workspace) + os.pathsep + environment.get('PATH', '')
                environment['APEX_UI_ACCEPTANCE_PREFLIGHT_ONLY'] = '1'
                result = subprocess.run([bash, str(ROOT / 'scripts/build_app.sh'), '1.6.0', '2026100201'],
                                        cwd=workspace, env=environment, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('full UI acceptance', result.stderr)
                self.assertFalse(marker.exists())
                self.assertEqual(artifact.read_text(), 'preserve existing artifact')

    def test_local_install_skipped_by_default_and_requires_explicit_opt_in(self):
        script_text = (ROOT / 'scripts/build_app.sh').read_text(encoding='utf-8')
        guard = 'if [ "${APEX_INSTALL_LOCAL:-0}" = "1" ] && [ "${APEX_SKIP_LOCAL_INSTALL:-0}" != "1" ] && [ -d "/Applications" ]; then'
        self.assertIn(guard, script_text)
        self.assertIn('Skipped local /Applications/AetherTerm.app install (set APEX_INSTALL_LOCAL=1 to install locally).', script_text)
        self.assertNotIn('📍 Application: ${APP_DIR} (and /Applications/AetherTerm.app)', script_text)

        start_idx = script_text.index(guard)
        end_idx = script_text.index('echo "📍 Checksums:', start_idx)
        install_snippet = script_text[start_idx:end_idx]

        agents_bytes = (ROOT / 'AGENTS.md').read_bytes()
        self.assertLess(len(agents_bytes), 24000)
        self.assertIn(b'APEX_SKIP_LOCAL_INSTALL=1 ./scripts/build_app.sh', agents_bytes)

        cases = [
            ('default', {}, False),
            ('skip_wins_over_install', {'APEX_INSTALL_LOCAL': '1', 'APEX_SKIP_LOCAL_INSTALL': '1'}, False),
            ('explicit_install', {'APEX_INSTALL_LOCAL': '1'}, True),
        ]

        for label, extra_env, expect_installed in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                workspace = Path(directory)
                build_dir = workspace / '.build'
                app_dir = build_dir / 'AetherTerm.app'
                app_dir.mkdir(parents=True)
                (app_dir / 'marker.txt').write_text('new-built')

                dist_archive = build_dir / 'AetherTerm-v1.32.1-macos-arm64.tar.gz'
                dist_dmg = build_dir / 'AetherTerm-v1.32.1-macos-arm64.dmg'
                sha_file = build_dir / 'SHA256SUMS.txt'
                dist_archive.write_text('tar')
                dist_dmg.write_text('dmg')
                sha_file.write_text('sha')

                mock_apps = workspace / 'Applications'
                installed_app = mock_apps / 'AetherTerm.app'
                installed_app.mkdir(parents=True)
                (installed_app / 'marker.txt').write_text('existing-installed')

                stub_python = workspace / 'python3'
                stub_python.write_text('#!/bin/sh\nexit 0\n')
                stub_python.chmod(0o755)

                patched_snippet = install_snippet.replace('/Applications', str(mock_apps))
                test_script = workspace / 'run_install_gate.sh'
                test_script.write_text(
                    '#!/usr/bin/env bash\n'
                    'set -euo pipefail\n'
                    'BUILD_DIR=".build"\n'
                    'APP_DIR=".build/AetherTerm.app"\n'
                    'DIST_ARCHIVE=".build/AetherTerm-v1.32.1-macos-arm64.tar.gz"\n'
                    'DIST_DMG=".build/AetherTerm-v1.32.1-macos-arm64.dmg"\n'
                    'SHA_FILE=".build/SHA256SUMS.txt"\n'
                    + patched_snippet
                )
                test_script.chmod(0o755)

                env = os.environ.copy()
                env.pop('APEX_INSTALL_LOCAL', None)
                env.pop('APEX_SKIP_LOCAL_INSTALL', None)
                env.update(extra_env)
                env['PATH'] = str(workspace) + os.pathsep + env.get('PATH', '')

                result = subprocess.run(['bash', str(test_script)], cwd=workspace, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('📍 Application: .build/AetherTerm.app', result.stdout)

                if expect_installed:
                    self.assertIn('Updating local', result.stdout)
                    self.assertEqual((installed_app / 'marker.txt').read_text(), 'new-built')
                    backups = list(build_dir.glob('installed-backup-*'))
                    self.assertEqual(len(backups), 1)
                    self.assertEqual((backups[0] / 'ApexTerm.app' / 'marker.txt').read_text(), 'existing-installed')
                else:
                    self.assertIn('Skipped local', result.stdout)
                    self.assertIn('APEX_INSTALL_LOCAL=1', result.stdout)
                    self.assertEqual((installed_app / 'marker.txt').read_text(), 'existing-installed')
                    self.assertEqual(list(build_dir.glob('installed-backup-*')), [])


if __name__ == '__main__':
    unittest.main()
