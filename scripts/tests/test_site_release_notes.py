"""Regression checks for the Aether Native bilingual release metadata."""
import pathlib
import subprocess
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "check_site_release_notes.rb"

VALID = """<!-- aethernative
summary:
  zh: "修复加载闪烁"
  en: "Fixes loading flicker"
notes:
  - title: { zh: "修复", en: "Fixes" }
    items:
      - { zh: "改进终端", en: "Improves terminal" }
-->
"""

class SiteReleaseNotesTests(unittest.TestCase):
    def check(self, text, valid, reason=None):
        result = subprocess.run(
            ["ruby", str(SCRIPT)], input=text, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0 if valid else 1, result.stderr)
        if reason:
            self.assertIn(reason, result.stdout)

    def test_complete(self):
        self.check("Release body\n" + VALID, True)

    def test_crlf_and_block_style(self):
        self.check(VALID.replace("\n", "\r\n"), True)

    def test_missing_block(self):
        self.check("AetherTerm v2.0.0", False, "aethernative")

    def test_empty_summary_language(self):
        self.check(VALID.replace('"Fixes loading flicker"', '"  "'), False, "summary.en")

    def test_missing_notes(self):
        self.check(VALID.split("notes:")[0] + "-->", False, "notes")

    def test_missing_note_title(self):
        self.check(VALID.replace('en: "Fixes"', 'en: null'), False, "notes[0].title.en")

    def test_missing_item_translation(self):
        self.check(VALID.replace(', en: "Improves terminal"', ''), False, "notes[0].items[0].en")

    def test_malformed_yaml(self):
        self.check("<!-- aethernative\nsummary: [\n-->", False, "YAML")

    def test_wrong_metadata_type(self):
        self.check("<!-- aethernative\n- text\n-->", False, "YAML")

    def test_unsafe_tag_is_rejected(self):
        self.check("<!-- aethernative\nsummary: !ruby/object:Object {}\n-->", False, "YAML")

if __name__ == "__main__":
    unittest.main()
