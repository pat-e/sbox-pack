"""Unit tests for scripts/sbox-f2b-ignore, the compatibility wrapper around `sbox f2b whitelist`.

The behaviour itself is tested in test_f2b.py; here only that the old command
line keeps working (stdlib only, no fail2ban needed).
"""

from __future__ import annotations

import contextlib
import importlib.machinery
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "sbox-f2b-ignore"
loader = importlib.machinery.SourceFileLoader("sbox_f2b_ignore", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
assert spec is not None
ignore = importlib.util.module_from_spec(spec)
loader.exec_module(ignore)


class IgnoreWrapperTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.file = Path(self.tmp.name) / "00-ignoreip.local"
        self.load_f2b = ignore.load_f2b
        self.f2b = self.load_f2b()
        patches = [
            mock.patch.object(ignore, "load_f2b", lambda: self.f2b),
            mock.patch.object(self.f2b, "WHITELIST_FILE", self.file),
            mock.patch.object(self.f2b, "BLACKLIST_FILE", Path(self.tmp.name) / "sbox-blacklist.list"),
            mock.patch.object(self.f2b, "client", lambda *a: None),
            mock.patch.object(self.f2b, "require_root", lambda action: None),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def run_main(self, *args: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = ignore.main(["sbox-f2b-ignore", *args])
        return code, out.getvalue(), err.getvalue()

    def ignoreip(self) -> str:
        return next(line for line in self.file.read_text().splitlines() if line.startswith("ignoreip"))

    def test_init_add_remove(self) -> None:
        self.assertEqual(self.run_main("init")[0], 0)
        self.assertEqual(self.ignoreip(), "ignoreip = 127.0.0.1/8 ::1 10.100.0.0/24")
        self.assertEqual(self.run_main("add", "192.0.2.10", "home", "  router")[0], 0)
        self.assertEqual(self.run_main("add", "198.51.100.5/28")[0], 0)
        self.assertEqual(self.ignoreip(), "ignoreip = 127.0.0.1/8 ::1 10.100.0.0/24 192.0.2.10 198.51.100.0/28")
        self.assertIn("# entry: 192.0.2.10 home router", self.file.read_text())
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o644)
        code, out, _ = self.run_main("list")
        self.assertEqual(code, 0)
        self.assertIn("always: 127.0.0.1/8 ::1 10.100.0.0/24", out)
        self.assertIn("198.51.100.0/28", out)
        self.assertEqual(self.run_main("remove", "192.0.2.10/32")[0], 0)
        self.assertNotIn("192.0.2.10", self.ignoreip())
        self.assertEqual(self.run_main("remove", "192.0.2.10")[0], 1)

    def test_duplicates_and_canonical_forms(self) -> None:
        self.run_main("add", "2001:db8::1/128")
        code, out, _ = self.run_main("add", "2001:db8::1")
        self.assertEqual(code, 0)
        self.assertIn("already ignored", out)
        self.assertIn("2001:db8::1", self.ignoreip())

    def test_refuses_bad_and_wide(self) -> None:
        for bad in ("0.0.0.0/0", "10.0.0.0/8", "2001:db8::/32", "not-an-ip", "300.1.1.1"):
            self.assertEqual(self.run_main("add", bad)[0], 1, bad)
        self.assertFalse(self.file.exists())
        self.assertEqual(self.run_main("add", "10.1.0.0/16")[0], 0)

    def test_usage_and_help(self) -> None:
        self.assertEqual(self.run_main()[0], 2)
        self.assertEqual(self.run_main("frobnicate")[0], 2)
        self.assertEqual(self.run_main("add")[0], 2)
        for flag in ("-h", "--help"):
            code, out, _ = self.run_main(flag)
            self.assertEqual(code, 0)
            self.assertIn("compatibility wrapper for `sudo sbox f2b whitelist", out)

    def test_old_file_override_variable(self) -> None:
        # SBOX_F2B_IGNORE_FILE is read when sbox-f2b is loaded.
        other = Path(self.tmp.name) / "other.local"
        with mock.patch.dict("os.environ", {"SBOX_F2B_IGNORE_FILE": str(other)}):
            self.assertEqual(self.load_f2b().WHITELIST_FILE, other)


if __name__ == "__main__":
    unittest.main()
