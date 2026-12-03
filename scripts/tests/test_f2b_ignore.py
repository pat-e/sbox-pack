"""Unit tests for scripts/sbox-f2b-ignore (stdlib only, no fail2ban needed)."""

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


class IgnoreListTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.file = Path(self.tmp.name) / "00-ignoreip.local"
        patches = [mock.patch.object(ignore, "FILE", self.file), mock.patch.object(ignore, "fail2ban", lambda *a: None)]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_main(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            try:
                code = ignore.main(["sbox-f2b-ignore", *args])
            except SystemExit as exc:
                code = 1 if exc.code not in (0, None) else 0
        return code, out.getvalue()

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
        code, out = self.run_main("list")
        self.assertEqual(code, 0)
        self.assertIn("198.51.100.0/28", out)
        self.assertEqual(self.run_main("remove", "192.0.2.10/32")[0], 0)
        self.assertNotIn("192.0.2.10", self.ignoreip())
        self.assertEqual(self.run_main("remove", "192.0.2.10")[0], 1)

    def test_duplicates_and_canonical_forms(self) -> None:
        self.run_main("add", "2001:db8::1/128")
        code, out = self.run_main("add", "2001:db8::1")
        self.assertEqual(code, 0)
        self.assertIn("already ignored", out)
        self.assertIn("2001:db8::1", self.ignoreip())

    def test_refuses_bad_and_wide(self) -> None:
        for bad in ("0.0.0.0/0", "10.0.0.0/8", "2001:db8::/32", "not-an-ip", "300.1.1.1"):
            self.assertEqual(self.run_main("add", bad)[0], 1, bad)
        self.assertFalse(self.file.exists())
        self.assertEqual(self.run_main("add", "10.1.0.0/16")[0], 0)

    def test_usage(self) -> None:
        self.assertEqual(self.run_main()[0], 2)
        self.assertEqual(self.run_main("frobnicate")[0], 2)


if __name__ == "__main__":
    unittest.main()
