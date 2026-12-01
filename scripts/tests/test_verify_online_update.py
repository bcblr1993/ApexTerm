from pathlib import Path
import importlib.util
import json
import plistlib
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch, MagicMock


class OnlineUpdateVerificationTests(unittest.TestCase):
    def _load_module(self):
        script = Path(__file__).parents[1] / 'verify_online_update.py'
        spec = importlib.util.spec_from_file_location("verify_online_update", script)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def _run_mock_release(self, mod, version_arg, codesign_result):
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "AetherTerm.app"
            contents = app_dir / "Contents"
            macos = contents / "MacOS"
            macos.mkdir(parents=True)
            executable = macos / "ApexTerm"
            executable.write_bytes(b"synthetic binary")
            executable.chmod(0o755)

            with open(contents / "Info.plist", "wb") as f:
                plistlib.dump({
                    "CFBundleIdentifier": "com.apexterm.app",
                    "CFBundleShortVersionString": "1.7.0"
                }, f)

            archive = Path(tmp) / "archive.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(app_dir, arcname="AetherTerm.app")

            mock_resp_data = {
                "tag_name": "v1.7.0",
                "assets": [
                    {"name": "AetherTerm-v1.7.0-macos-arm64.dmg", "size": 3000000, "browser_download_url": "https://example.com/dmg"},
                    {"name": "AetherTerm-v1.7.0-macos-arm64.tar.gz", "size": 2500000, "browser_download_url": "https://example.com/tar"},
                    {"name": "SHA256SUMS.txt", "size": 200, "browser_download_url": "https://example.com/sums"}
                ]
            }

            def fake_urlopen(req, *args, **kwargs):
                mock_cm = MagicMock()
                mock_cm.status = 200
                mock_cm.read.return_value = json.dumps(mock_resp_data).encode("utf-8")
                mock_cm.__enter__.return_value = mock_cm
                return mock_cm

            def fake_urlretrieve(url, filename, *args, **kwargs):
                with open(archive, "rb") as src, open(filename, "wb") as dst:
                    dst.write(src.read())

            with patch("urllib.request.urlopen", side_effect=fake_urlopen), \
                 patch("urllib.request.urlretrieve", side_effect=fake_urlretrieve), \
                 patch("subprocess.run", return_value=codesign_result) as mock_run:
                mod.verify_release(version_arg, local_build_dir="/nonexistent")
                return mock_run

    def test_script_requires_version_argument(self):
        script = Path(__file__).parents[1] / 'verify_online_update.py'
        res = subprocess.run([sys.executable, str(script)], capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("usage", res.stderr.lower())

    def test_script_accepts_clean_or_prefixed_version(self):
        mod = self._load_module()
        fake_codesign = MagicMock(returncode=0, stdout="", stderr="")
        for version_arg in ("1.7.0", "v1.7.0"):
            mock_run = self._run_mock_release(mod, version_arg, fake_codesign)
            self.assertEqual(mock_run.call_count, 1)
            cmd = mock_run.call_args.args[0]
            self.assertEqual(cmd[:6], ["codesign", "--verify", "--deep", "--strict", "--verbose=2", "-R"])
            self.assertTrue(cmd[6].startswith("="))
            self.assertEqual(cmd[6], mod.EXPECTED_CODE_REQUIREMENT)

    def test_invalid_code_signature_aborts(self):
        mod = self._load_module()
        failed_codesign = MagicMock(returncode=1, stdout="", stderr="code object is not signed at all")
        with self.assertRaises(SystemExit) as cm:
            self._run_mock_release(mod, "1.7.0", failed_codesign)
        self.assertEqual(cm.exception.code, 1)

    def test_code_requirement_compiles_with_csreq(self):
        mod = self._load_module()
        self.assertTrue(mod.EXPECTED_CODE_REQUIREMENT.startswith("="))
        res = subprocess.run(
            ["/usr/bin/csreq", "-r", mod.EXPECTED_CODE_REQUIREMENT, "-t"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_mismatched_tag_aborts(self):
        mod = self._load_module()
        mock_resp_data = {"tag_name": "v1.6.3", "assets": []}
        with patch("urllib.request.urlopen") as mock_url:
            mock_cm = MagicMock()
            mock_cm.status = 200
            mock_cm.read.return_value = json.dumps(mock_resp_data).encode("utf-8")
            mock_cm.__enter__.return_value = mock_cm
            mock_url.return_value = mock_cm

            with self.assertRaises(SystemExit) as cm:
                mod.verify_release("1.7.0")
            self.assertEqual(cm.exception.code, 1)


if __name__ == '__main__':
    unittest.main()
