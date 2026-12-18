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


    # --- PR 14 review (BL-008, BL-026, BL-027) ---------------------------------

    def scan_exit(self, paths, environ=None, config_path=None):
        err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            with self.assertRaises(SystemExit) as raised:
                csd.run(paths, self.root, environ or {}, config_path or self.no_file)
        return raised.exception.code, err.getvalue()

    def test_in_ci_with_no_names_source_the_scan_fails_closed(self):
        rel = self.write("docs/clean.md", "nothing here\n")
        code, err = self.scan_exit([rel], {"CI": "true"})
        self.assertEqual(code, 2)
        self.assertIn("PATHCHANGER_PERSONAL_NAMES", err)

    def test_no_hit_prints_the_matched_identifier(self):
        rel = self.write("docs/spec.md", f"phone UDID `{MASKED_UDID}` seen\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 1)
        self.assertIn("docs/spec.md:1: masked-udid", out)
        self.assertNotIn("9A001C", out)

    def test_another_hit_in_a_file_with_a_name_is_still_reported(self):
        rel = self.write("docs/spec.md", f"{NAME} wrote this\nUDID `{MASKED_UDID}`\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 1)
        self.assertIn("docs/spec.md:2: masked-udid", out)
        self.assertIn("docs/spec.md: personal-name (file only", out)
        self.assertNotIn(NAME, out)

    def test_a_name_in_a_tracked_path_is_a_hit_and_the_printed_path_hides_it(self):
        rel = self.write(f"docs/{NAME}-notes.md", "nothing here\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(rc, 1)
        self.assertIn("personal-name", out)
        self.assertNotIn(NAME, out)

    def test_an_unreadable_names_file_never_prints_its_path(self):
        unreadable = self.root / f"home-{OTHER}" / "personal-names.txt"
        unreadable.mkdir(parents=True)  # a directory: read_text fails with OSError
        code, err = self.scan_exit([], config_path=unreadable)
        self.assertEqual(code, 2)
        self.assertNotIn(OTHER, err)

    def test_a_names_file_that_is_not_utf8_fails_closed(self):
        bad = self.root / "personal-names.txt"
        bad.write_bytes(b"\xff\xfe\xfa\n")
        code, err = self.scan_exit([], config_path=bad)
        self.assertEqual(code, 2)
        self.assertNotIn("Traceback", err)

    def test_an_accented_name_matches_in_either_unicode_form(self):
        composed, decomposed = NAME + "\u00e9", NAME + "e\u0301"
        for listed, written in ((composed, decomposed), (decomposed, composed)):
            rel = self.write("docs/spec.md", f"by {written} today\n")
            rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": listed})
            self.assertEqual(rc, 1, (listed, written))
            self.assertNotIn(NAME, out)

    def test_a_masked_udid_with_one_visible_digit_or_a_trailing_mask_is_a_hit(self):
        for text in ("0000" + "8130-" + "\u2026" + "A", "0000" + "8130-0011" + "\u2026", "0000" + "8130-0011" + "..."):
            rel = self.write("docs/spec.md", f"UDID {text} seen\n")
            rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
            self.assertEqual(rc, 1, text)
            self.assertIn("masked-udid", out)


    def test_a_name_ending_in_a_mark_with_no_composed_form_is_still_a_hit(self):
        # q + U+0301 has no precomposed form, so NFC leaves the mark; it must still end the name.
        listed = NAME + "q\u0301"
        rel = self.write("docs/spec.md", f"by {listed} today\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": listed})
        self.assertEqual(rc, 1, out)

    # PR 14 review round 2 (cubic 4977111933): the names file deduplicates by casefold,
    # so matching does too; straße and STRASSE are one name.
    def test_a_casefold_equivalent_spelling_in_a_file_is_a_hit(self):
        for listed, written in ((NAME + "stra\u00dfe", NAME.upper() + "STRASSE"),
                                (NAME.upper() + "STRASSE", NAME + "stra\u00dfe")):
            rel = self.write("docs/spec.md", f"by {written} today\n")
            rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": listed})
            self.assertEqual(rc, 1, (listed, written))
            self.assertNotIn(NAME, out.casefold())

    def test_a_casefold_equivalent_spelling_in_a_path_is_a_hit_and_is_hidden(self):
        listed = NAME + "stra\u00dfe"
        rel = self.write(f"docs/{NAME.upper()}STRASSE-notes.md", "nothing here\n")
        rc, out, _ = self.scan([rel], {"PATHCHANGER_PERSONAL_NAMES": listed})
        self.assertEqual(rc, 1, out)
        self.assertNotIn(NAME, out.casefold())
        self.assertIn("docs/<listed name>-notes.md", out)

    # PR 14 review round 2 (cubic 4977111949): a tracked path that cannot be read fails
    # closed without printing a listed name or the absolute path (it holds the account).
    def test_an_unreadable_tracked_path_fails_closed_without_the_name_or_absolute_path(self):
        rel = f"docs/{NAME}-folder"
        (self.root / rel).mkdir(parents=True)  # a directory: read_bytes fails with OSError
        code, err = self.scan_exit([rel], {"PATHCHANGER_PERSONAL_NAMES": NAME})
        self.assertEqual(code, 2)
        self.assertNotIn(NAME, err)
        self.assertNotIn(str(self.root), err)
        self.assertIn("docs/<listed name>-folder", err)
        self.assertIn("Error", err)


if __name__ == "__main__":
    unittest.main()
