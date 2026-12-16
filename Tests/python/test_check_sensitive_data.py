"""scripts/check-sensitive-data.py keeps no personal names (AUDIT-07).

Names come only from PATHCHANGER_PERSONAL_NAMES or a local file outside git;
a hit names the file, never the name; with neither set the rule is off and
the scanner says so in one line.
Run: python3 Tests/python/test_check_sensitive_data.py
"""
import importlib.util
import io
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "check-sensitive-data.py"
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("check_sensitive_data", SCRIPT)
csd = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(csd)

# Synthetic stand-ins, never a real person.
NAME = "zqxwvname"
OTHER = "kjvbother"
# Built from pieces so this file never holds a contiguous masked identifier.
MASKED_UDID = "0000" + "8130-" + "\u2026" + "9A001C"
MASKED_UDID_DOTS = "0000" + "8130-0011" + "..." + "4455"
MASKED_ZERO_UDID = "0000" + "0000-" + "\u2026" + "0001"


class ScannerTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.no_file = self.root / "absent-personal-names.txt"

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return rel

    def scan(self, paths, environ=None, config_path=None):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = csd.run(paths, self.root, environ or {}, config_path or self.no_file)
        return rc, out.getvalue(), err.getvalue()

    def test_the_scanner_holds_no_personal_name_constant(self):
        self.assertFalse(hasattr(csd, "_PERSONAL_NAMES"))
        self.assertFalse(hasattr(csd, "PERSONAL_NAME_RE"))
        self.assertEqual(csd.load_personal_names({}, self.no_file), [])

    def test_names_come_from_the_environment_variable(self):
        names = csd.load_personal_names({"PATHCHANGER_PERSONAL_NAMES": f" {NAME} , {OTHER} ,, "}, self.no_file)
        self.assertEqual(names, [NAME, OTHER])

    def test_names_come_from_the_local_file_skipping_blanks_and_comments(self):
        config = self.root / "names.txt"
        config.write_text(f"# local only\n\n{NAME}\n  {OTHER}  \n", encoding="utf-8")
        self.assertEqual(csd.load_personal_names({}, config), [NAME, OTHER])

    def test_both_sources_are_combined_without_duplicates(self):
        config = self.root / "names.txt"
        config.write_text(f"{OTHER}\n{NAME.upper()}\n", encoding="utf-8")
        names = csd.load_personal_names({"PATHCHANGER_PERSONAL_NAMES": NAME}, config)
        self.assertEqual(names, [NAME, OTHER])

    def test_a_hit_names_the_file_but_never_the_name(self):
        rel = self.write("docs/notes.md", f"line one\nwritten by {NAME.capitalize()} today\n")
        rc, out, err = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 1)
        self.assertIn("docs/notes.md", out)
        self.assertNotIn(NAME, (out + err).lower())

    def test_another_rule_matching_a_listed_name_does_not_print_it_either(self):
        rel = self.write("docs/home.md", f"see /Users/{NAME}/Library\n")
        rc, out, err = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 1)
        self.assertIn("docs/home.md", out)
        self.assertNotIn(NAME, (out + err).lower())

    def test_a_name_inside_a_longer_word_is_not_a_hit(self):
        rel = self.write("docs/word.md", f"pre{NAME}post\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 0, out)

    def test_with_neither_source_the_rule_is_off_and_says_so_in_one_line(self):
        rel = self.write("docs/notes.md", f"written by {NAME}\n")
        rc, out, _ = self.scan([rel])
        self.assertEqual(rc, 0, out)
        off = [line for line in out.splitlines() if "personal-name rule is off" in line]
        self.assertEqual(len(off), 1, out)
        self.assertIn("PATHCHANGER_PERSONAL_NAMES", off[0])

    def test_with_a_source_set_no_off_line_is_printed(self):
        rel = self.write("docs/clean.md", "nothing here\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 0, out)
        self.assertNotIn("personal-name rule is off", out)

    def test_a_partly_masked_udid_is_still_a_hit(self):
        for text in (MASKED_UDID, MASKED_UDID_DOTS):
            rel = self.write("docs/spec.md", f"phone UDID `{text}` seen\n")
            rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
            self.assertEqual(rc, 1, text)
            self.assertIn("masked-udid", out)

    def test_a_masked_all_zero_placeholder_is_allowed(self):
        rel = self.write("docs/spec.md", f"placeholder `{MASKED_ZERO_UDID}`\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 0, out)


if __name__ == "__main__":
    unittest.main()
