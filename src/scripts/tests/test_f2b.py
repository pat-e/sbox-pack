"""Unit tests for scripts/sbox-f2b (stdlib only, no fail2ban daemon needed).

fail2ban-client and systemctl are replaced by FakeServer, which keeps jails and
their banned addresses in memory and answers the way fail2ban-client does.
"""

from __future__ import annotations

import contextlib
import importlib.machinery
import importlib.util
import io
import subprocess
import tempfile
import unittest
from collections.abc import Sequence
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "sbox-f2b"
loader = importlib.machinery.SourceFileLoader("sbox_f2b", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
assert spec is not None
f2b = importlib.util.module_from_spec(spec)
loader.exec_module(f2b)


def done(out: str = "", err: str = "", code: int = 0) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], code, out, err)


class FakeServer:
    """The parts of fail2ban-client that sbox-f2b talks to."""

    def __init__(self) -> None:
        self.running = True
        self.config_ok = True
        self.jails: dict[str, list[str]] = {}
        self.totals: dict[str, int] = {}
        self.calls: list[tuple[str, ...]] = []
        self.systemctl_calls: list[tuple[str, ...]] = []

    def add_jail(self, name: str, banned: Sequence[str] = (), total: int | None = None) -> None:
        self.jails[name] = list(banned)
        self.totals[name] = len(banned) if total is None else total

    def jail_text(self, name: str) -> str:
        ips = self.jails[name]
        return (
            f"Status for the jail: {name}\n"
            "|- Filter\n|  |- Currently failed:\t0\n|  |- Total failed:\t4\n|  `- File list:\t/var/log/x\n"
            f"`- Actions\n   |- Currently banned:\t{len(ips)}\n   |- Total banned:\t{self.totals[name]}\n"
            f"   `- Banned IP list:\t{' '.join(ips)}\n"
        )

    def client(self, *args: str) -> subprocess.CompletedProcess[str] | None:
        self.calls.append(args)
        if args[0] == "-t":
            return done("OK: configuration test is successful\n") if self.config_ok else done("ERROR: bad\n", "", 255)
        if not self.running:
            return done("", "ERROR Failed to access socket path\n", 255)
        if args == ("ping",):
            return done("Server replied: pong\n")
        if args == ("status",):
            return done(f"Status\n|- Number of jail:\t{len(self.jails)}\n`- Jail list:\t{', '.join(self.jails)}\n")
        if args[0] == "status":
            return done(self.jail_text(args[1])) if args[1] in self.jails else done("", "UnknownJailException\n", 255)
        if args[0] == "set" and args[2] == "banip":
            if args[1] not in self.jails:
                return done("", "unknown jail", 255)
            if args[3] not in self.jails[args[1]]:
                self.jails[args[1]].append(args[3])
                self.totals[args[1]] += 1
            return done("1\n")
        if args[0] == "set" and args[2] == "unbanip":
            if args[3] not in self.jails.get(args[1], []):
                return done("", f"NOK: {args[3]} is not banned", 255)
            self.jails[args[1]].remove(args[3])
            return done(args[3] + "\n")
        if args[0] == "unban":
            for ips in self.jails.values():
                if args[1] in ips:
                    ips.remove(args[1])
            return done("1\n")
        if args[0] == "reload":
            return done("OK\n")
        raise AssertionError(f"unexpected fail2ban-client call: {args}")

    def run_cmd(self, argv: Sequence[str], timeout: int = 60) -> subprocess.CompletedProcess[str] | None:
        if argv[0] == "fail2ban-client":
            return self.client(*argv[1:])
        if argv[0] == "systemctl":
            self.systemctl_calls.append(tuple(argv[1:]))
            if argv[1] == "is-active":
                return done("active\n" if self.running else "inactive\n", "", 0 if self.running else 3)
            return done()
        raise AssertionError(f"unexpected command: {argv}")


class F2bCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.white = Path(self.tmp.name) / "00-ignoreip.local"
        self.black = Path(self.tmp.name) / "sbox-blacklist.list"
        self.server = FakeServer()
        for name in ("sshd", "recidive", "sbox-blacklist"):
            self.server.add_jail(name)
        patches = [
            mock.patch.object(f2b, "WHITELIST_FILE", self.white),
            mock.patch.object(f2b, "BLACKLIST_FILE", self.black),
            mock.patch.object(f2b, "run_cmd", self.server.run_cmd),
            mock.patch.object(f2b, "client", self.server.client),
            mock.patch.object(f2b, "require_root", lambda action: None),
            mock.patch.object(f2b, "systemd_running", lambda: True),
            mock.patch.object(f2b.time, "sleep", lambda s: None),
            mock.patch.dict("os.environ", {}, clear=False),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        for var in ("SSH_CONNECTION", "SSH_CLIENT"):
            f2b.os.environ.pop(var, None)

    def run_main(self, *args: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = f2b.main(["sbox-f2b", *args])
        return code, out.getvalue(), err.getvalue()

    def ignoreip(self) -> str:
        return next(line for line in self.white.read_text().splitlines() if line.startswith("ignoreip"))

    def sets(self, jail: str, kind: str) -> list[tuple[str, ...]]:
        return [c for c in self.server.calls if c[:3] == ("set", jail, kind)]


class StatusTest(F2bCase):
    def test_overview(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"], total=7)
        self.white.write_text(f2b.render_whitelist([("192.0.2.10", "home")]))
        self.black.write_text(f2b.render_blacklist([("198.51.100.0/24", ""), ("203.0.113.5", "x")]))
        code, out, _ = self.run_main("status")
        self.assertEqual(code, 0)
        self.assertIn("fail2ban is running (systemd: active)", out)
        self.assertIn("JAIL", out)
        self.assertIn("BANNED NOW", out)
        self.assertIn("TOTAL BANNED", out)
        row = next(line for line in out.splitlines() if line.startswith("sshd"))
        self.assertEqual(row.split(), ["sshd", "1", "7"])
        self.assertIn("Whitelist: 1 entries", out)
        self.assertIn("Blacklist: 2 entries", out)

    def test_not_running(self) -> None:
        self.server.running = False
        code, _, err = self.run_main("status")
        self.assertEqual(code, 1)
        self.assertIn("not running", err)
        self.assertIn("inactive", err)

    def test_single_jail(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"])
        code, out, _ = self.run_main("status", "sshd")
        self.assertEqual(code, 0)
        self.assertIn("Status for the jail: sshd", out)
        self.assertIn("192.0.2.1", out)

    def test_unknown_jail_lists_active_ones(self) -> None:
        code, _, err = self.run_main("status", "nope")
        self.assertEqual(code, 1)
        self.assertIn("nope is not an active jail", err)
        self.assertIn("sshd, recidive, sbox-blacklist", err)


class BannedTest(F2bCase):
    def test_all_jails_name_the_jail(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1", "2001:db8::1"])
        self.server.add_jail("recidive", ["198.51.100.4"])
        code, out, _ = self.run_main("banned")
        self.assertEqual(code, 0)
        rows = [line.split() for line in out.splitlines()[1:]]
        self.assertEqual(rows, [["sshd", "192.0.2.1"], ["sshd", "2001:db8::1"], ["recidive", "198.51.100.4"]])

    def test_nothing_banned(self) -> None:
        code, out, _ = self.run_main("banned")
        self.assertEqual((code, out.strip()), (0, "No IPs are currently banned."))

    def test_single_jail(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"])
        code, out, _ = self.run_main("banned", "sshd")
        self.assertEqual(code, 0)
        self.assertIn("192.0.2.1", out)
        code, out, _ = self.run_main("banned", "recidive")
        self.assertEqual((code, out.strip()), (0, "No IPs are currently banned in recidive."))
        self.assertEqual(self.run_main("banned", "nope")[0], 1)


class BanTest(F2bCase):
    def test_default_jail_is_recidive(self) -> None:
        code, out, _ = self.run_main("ban", "192.0.2.50")
        self.assertEqual(code, 0)
        self.assertEqual(self.server.jails["recidive"], ["192.0.2.50"])
        self.assertIn("Banned 192.0.2.50 in jail recidive", out)

    def test_explicit_jail_and_ipv6(self) -> None:
        self.assertEqual(self.run_main("ban", "2001:db8::5", "sshd")[0], 0)
        self.assertEqual(self.server.jails["sshd"], ["2001:db8::5"])

    def test_cidr_rejected_with_blacklist_hint(self) -> None:
        code, _, err = self.run_main("ban", "198.51.100.0/24")
        self.assertEqual(code, 1)
        self.assertIn("single IP address", err)
        self.assertIn("sudo sbox f2b blacklist add 198.51.100.0/24", err)
        self.assertEqual(self.sets("recidive", "banip"), [])

    def test_bad_address(self) -> None:
        self.assertEqual(self.run_main("ban", "not-an-ip")[0], 1)

    def test_blacklist_jail_rejected(self) -> None:
        code, _, err = self.run_main("ban", "192.0.2.50", "sbox-blacklist")
        self.assertEqual(code, 1)
        self.assertIn("sudo sbox f2b blacklist add 192.0.2.50", err)

    def test_unknown_jail(self) -> None:
        code, _, err = self.run_main("ban", "192.0.2.50", "nope")
        self.assertEqual(code, 1)
        self.assertIn("Active jails: sshd, recidive, sbox-blacklist", err)

    def test_loopback_wireguard_and_whitelist_refused(self) -> None:
        self.white.write_text(f2b.render_whitelist([("192.0.2.10", "home"), ("198.51.100.0/28", "")]))
        for addr in ("127.0.0.1", "127.5.5.5", "::1", "10.100.0.7", "192.0.2.10", "198.51.100.9"):
            code, _, err = self.run_main("ban", addr)
            self.assertEqual(code, 1, addr)
            self.assertIn("Refusing", err)
        self.assertEqual(self.sets("recidive", "banip"), [])
        self.assertEqual(self.run_main("ban", "198.51.100.99")[0], 0)

    def test_own_ssh_ip_needs_force(self) -> None:
        with mock.patch.dict("os.environ", {"SSH_CONNECTION": "192.0.2.77 51000 192.0.2.1 22"}):
            code, _, err = self.run_main("ban", "192.0.2.77")
            self.assertEqual(code, 1)
            self.assertIn("connected from", err)
            self.assertEqual(self.sets("recidive", "banip"), [])
            self.assertEqual(self.run_main("--force", "ban", "192.0.2.77")[0], 2)  # flag before the command: usage
            self.assertEqual(self.run_main("ban", "--force", "192.0.2.77")[0], 0)
        self.assertEqual(self.server.jails["recidive"], ["192.0.2.77"])

    def test_own_ssh_ip_from_ssh_client(self) -> None:
        with mock.patch.dict("os.environ", {"SSH_CLIENT": "2001:db8::9 51000 22"}):
            self.assertEqual(self.run_main("ban", "2001:db8::9")[0], 1)
            self.assertEqual(self.run_main("ban", "2001:db8::9", "--force")[0], 0)

    def test_dry_run(self) -> None:
        code, out, _ = self.run_main("ban", "192.0.2.50", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would ban 192.0.2.50 in jail recidive", out)
        self.assertEqual(self.sets("recidive", "banip"), [])
        code, out, _ = self.run_main("ban", "--dry-run", "192.0.2.50", "sshd")
        self.assertEqual(code, 0)
        self.assertIn("jail sshd", out)

    def test_usage(self) -> None:
        self.assertEqual(self.run_main("ban")[0], 2)
        self.assertEqual(self.run_main("ban", "1.2.3.4", "sshd", "x")[0], 2)
        self.assertEqual(self.run_main("ban", "--nope", "1.2.3.4")[0], 2)


class UnbanTest(F2bCase):
    def test_all_temporary_jails_but_not_the_blacklist(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"])
        self.server.add_jail("recidive", ["192.0.2.1", "192.0.2.2"])
        self.server.add_jail("sbox-blacklist", ["192.0.2.1"])
        self.black.write_text(f2b.render_blacklist([("192.0.2.1", "")]))
        code, out, _ = self.run_main("unban", "192.0.2.1")
        self.assertEqual(code, 0)
        self.assertEqual(self.server.jails["sshd"], [])
        self.assertEqual(self.server.jails["recidive"], ["192.0.2.2"])
        self.assertEqual(self.server.jails["sbox-blacklist"], ["192.0.2.1"])
        self.assertEqual(self.sets("sbox-blacklist", "unbanip"), [])
        self.assertIn("Unbanned 192.0.2.1 in: sshd, recidive", out)
        self.assertIn("Note: 192.0.2.1 is on the persistent blacklist; remove it with: "
                      "sudo sbox f2b blacklist remove 192.0.2.1", out)

    def test_note_for_blacklisted_network_and_live_jail(self) -> None:
        self.black.write_text(f2b.render_blacklist([("198.51.100.0/24", "")]))
        _, out, _ = self.run_main("unban", "198.51.100.5")
        self.assertIn("not banned in any temporary jail", out)
        self.assertIn("persistent blacklist", out)
        self.black.unlink()
        self.server.add_jail("sbox-blacklist", ["203.0.113.0/24"])
        _, out, _ = self.run_main("unban", "203.0.113.9")
        self.assertIn("persistent blacklist", out)

    def test_not_banned(self) -> None:
        code, out, _ = self.run_main("unban", "192.0.2.9")
        self.assertEqual(code, 0)
        self.assertIn("is not banned in any temporary jail", out)
        self.assertNotIn("Note:", out)

    def test_explicit_jail(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"])
        self.server.add_jail("recidive", ["192.0.2.1"])
        code, out, _ = self.run_main("unban", "192.0.2.1", "sshd")
        self.assertEqual(code, 0)
        self.assertEqual(self.server.jails["sshd"], [])
        self.assertEqual(self.server.jails["recidive"], ["192.0.2.1"])
        self.assertIn("Unbanned 192.0.2.1 in jail sshd", out)

    def test_explicit_jail_not_banned_is_an_error(self) -> None:
        code, _, err = self.run_main("unban", "192.0.2.1", "sshd")
        self.assertEqual(code, 1)
        self.assertIn("not banned", err)

    def test_explicit_blacklist_jail_rejected(self) -> None:
        code, _, err = self.run_main("unban", "192.0.2.1", "sbox-blacklist")
        self.assertEqual(code, 1)
        self.assertIn("sudo sbox f2b blacklist remove 192.0.2.1", err)

    def test_dry_run_and_never_whitelists(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.1"])
        code, out, _ = self.run_main("unban", "192.0.2.1", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would unban 192.0.2.1 in jail sshd", out)
        self.assertEqual(self.server.jails["sshd"], ["192.0.2.1"])
        self.assertEqual(self.run_main("unban", "192.0.2.1")[0], 0)
        self.assertFalse(self.white.exists())

    def test_cidr_rejected(self) -> None:
        self.assertEqual(self.run_main("unban", "192.0.2.0/24")[0], 1)


class WhitelistTest(F2bCase):
    def check_alias(self, name: str) -> None:
        self.assertEqual(self.run_main(name, "init")[0], 0)
        self.assertEqual(self.ignoreip(), "ignoreip = 127.0.0.1/8 ::1 10.100.0.0/24")
        self.assertEqual(self.run_main(name, "add", "192.0.2.10", "home", "  router")[0], 0)
        self.assertEqual(self.run_main(name, "add", "198.51.100.5/28")[0], 0)
        self.assertEqual(self.ignoreip(), "ignoreip = 127.0.0.1/8 ::1 10.100.0.0/24 192.0.2.10 198.51.100.0/28")
        text = self.white.read_text()
        self.assertIn("# entry: 192.0.2.10 home router", text)
        self.assertIn("# Change it with: sudo sbox f2b whitelist add|remove ...", text)
        self.assertEqual(self.white.stat().st_mode & 0o777, 0o644)
        code, out, _ = self.run_main(name, "list")
        self.assertEqual(code, 0)
        self.assertTrue(out.startswith("always: 127.0.0.1/8 ::1 10.100.0.0/24\n"))
        self.assertIn("198.51.100.0/28", out)
        self.assertEqual(self.run_main(name, "remove", "192.0.2.10/32")[0], 0)
        self.assertNotIn("192.0.2.10", self.ignoreip())
        self.assertEqual(self.run_main(name, "remove", "192.0.2.10")[0], 1)
        self.assertEqual(self.run_main(name, "remove", "198.51.100.0/28")[0], 0)

    def test_whitelist(self) -> None:
        self.check_alias("whitelist")

    def test_ignore_alias(self) -> None:
        self.check_alias("ignore")

    def test_init_keeps_an_existing_file(self) -> None:
        self.run_main("whitelist", "add", "192.0.2.10")
        before = self.white.read_text()
        self.assertEqual(self.run_main("whitelist", "init")[0], 0)
        self.assertEqual(self.white.read_text(), before)

    def test_add_reloads_and_unbans_single_ips_only(self) -> None:
        self.server.add_jail("sshd", ["192.0.2.10"])
        self.run_main("whitelist", "add", "192.0.2.10")
        self.assertIn(("reload",), self.server.calls)
        self.assertIn(("unban", "192.0.2.10"), self.server.calls)
        self.assertEqual(self.server.jails["sshd"], [])
        self.server.calls.clear()
        self.run_main("whitelist", "add", "198.51.100.0/28")
        self.assertNotIn(("unban", "198.51.100.0"), self.server.calls)
        self.assertFalse([c for c in self.server.calls if c[0] == "unban"])

    def test_duplicates_and_canonical_forms(self) -> None:
        self.run_main("whitelist", "add", "2001:db8::1/128")
        code, out, _ = self.run_main("whitelist", "add", "2001:db8::1")
        self.assertEqual(code, 0)
        self.assertIn("2001:db8::1 is already ignored.", out)
        self.assertEqual(self.run_main("whitelist", "add", "10.100.0.0/24")[0], 0)
        self.assertEqual(self.white.read_text().count("# entry:"), 1)

    def test_refuses_bad_and_wide(self) -> None:
        for bad in ("0.0.0.0/0", "10.0.0.0/8", "2001:db8::/32", "not-an-ip", "300.1.1.1"):
            self.assertEqual(self.run_main("whitelist", "add", bad)[0], 1, bad)
        self.assertFalse(self.white.exists())
        self.assertEqual(self.run_main("whitelist", "add", "10.1.0.0/16")[0], 0)

    def test_conflict_with_blacklist_refused(self) -> None:
        self.black.write_text(f2b.render_blacklist([("198.51.100.0/24", "bots")]))
        for addr in ("198.51.100.5", "198.51.100.0/28", "198.51.0.0/16"):
            code, _, err = self.run_main("whitelist", "add", addr)
            self.assertEqual(code, 1, addr)
            self.assertIn("sudo sbox f2b blacklist remove 198.51.100.0/24", err)
        self.assertFalse(self.white.exists())
        self.assertEqual(self.run_main("whitelist", "add", "203.0.113.5")[0], 0)

    def test_rollback_when_config_test_fails(self) -> None:
        self.run_main("whitelist", "add", "192.0.2.10")
        before = self.white.read_text()
        self.server.config_ok = False
        code, _, err = self.run_main("whitelist", "add", "192.0.2.11")
        self.assertEqual(code, 1)
        self.assertIn("old file is back", err)
        self.assertEqual(self.white.read_text(), before)
        self.white.unlink()
        self.assertEqual(self.run_main("whitelist", "add", "192.0.2.11")[0], 1)
        self.assertFalse(self.white.exists())

    def test_dry_run(self) -> None:
        code, out, _ = self.run_main("whitelist", "add", "--dry-run", "192.0.2.10", "home")
        self.assertEqual(code, 0)
        self.assertIn("Would add 192.0.2.10", out)
        self.assertFalse(self.white.exists())
        self.run_main("whitelist", "add", "192.0.2.10")
        code, out, _ = self.run_main("whitelist", "remove", "192.0.2.10", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would remove", out)
        self.assertIn("192.0.2.10", self.ignoreip())

    def test_usage(self) -> None:
        self.assertEqual(self.run_main("whitelist")[0], 2)
        self.assertEqual(self.run_main("whitelist", "frobnicate")[0], 2)
        self.assertEqual(self.run_main("whitelist", "add")[0], 2)
        self.assertEqual(self.run_main("whitelist", "remove")[0], 2)
        self.assertEqual(self.run_main("whitelist", "list", "x")[0], 2)

    def test_without_fail2ban_installed(self) -> None:
        with mock.patch.object(f2b, "client", lambda *a: None):
            self.assertEqual(self.run_main("whitelist", "add", "192.0.2.10")[0], 0)
        self.assertIn("192.0.2.10", self.ignoreip())


class BlacklistTest(F2bCase):
    def entries(self) -> list[str]:
        return [addr for addr, _ in f2b.read_entries(self.black)]

    def test_add_list_remove(self) -> None:
        code, out, _ = self.run_main("blacklist", "add", "198.51.100.7", "scanner", "  farm")
        self.assertEqual(code, 0)
        self.assertIn("banned permanently in sbox-blacklist", out)
        self.assertEqual(self.run_main("blacklist", "add", "203.0.113.0/24")[0], 0)
        self.assertEqual(self.run_main("blacklist", "add", "2001:db8:1::/48", "v6")[0], 0)
        self.assertEqual(self.run_main("blacklist", "add", "2001:db8:2::5")[0], 0)
        self.assertEqual(self.entries(), ["198.51.100.7", "203.0.113.0/24", "2001:db8:1::/48", "2001:db8:2::5"])
        self.assertEqual(
            self.server.jails["sbox-blacklist"], ["198.51.100.7", "203.0.113.0/24", "2001:db8:1::/48", "2001:db8:2::5"]
        )
        text = self.black.read_text()
        self.assertIn("# entry: 198.51.100.7 scanner farm", text)
        self.assertIn("sudo sbox f2b blacklist add|remove", text)
        self.assertEqual(self.black.stat().st_mode & 0o777, 0o644)
        code, out, _ = self.run_main("blacklist", "list")
        self.assertEqual(code, 0)
        self.assertIn("203.0.113.0/24", out)
        self.assertIn("scanner farm", out)
        self.assertEqual(self.run_main("blacklist", "remove", "203.0.113.0/24")[0], 0)
        self.assertEqual(self.run_main("blacklist", "remove", "198.51.100.7/32")[0], 0)
        self.assertEqual(self.entries(), ["2001:db8:1::/48", "2001:db8:2::5"])
        self.assertEqual(self.server.jails["sbox-blacklist"], ["2001:db8:1::/48", "2001:db8:2::5"])
        code, _, err = self.run_main("blacklist", "remove", "198.51.100.7")
        self.assertEqual(code, 1)
        self.assertIn("not on the blacklist", err)

    def test_list_empty(self) -> None:
        code, out, _ = self.run_main("blacklist", "list")
        self.assertEqual((code, out.strip()), (0, "No addresses are permanently blacklisted."))

    def test_canonical_network(self) -> None:
        self.run_main("blacklist", "add", "198.51.100.77/24")
        self.assertEqual(self.entries(), ["198.51.100.0/24"])

    def test_wide_and_bad_refused(self) -> None:
        for bad in ("0.0.0.0/0", "198.0.0.0/8", "2001:db8::/32", "nonsense", "1.2.3"):
            self.assertEqual(self.run_main("blacklist", "add", bad)[0], 1, bad)
        self.assertFalse(self.black.exists())
        self.assertEqual(self.run_main("blacklist", "add", "198.51.0.0/16")[0], 0)

    def test_loopback_wireguard_whitelist_refused(self) -> None:
        self.white.write_text(f2b.render_whitelist([("192.0.2.10", "home"), ("198.51.100.0/28", "")]))
        refused = ("127.0.0.1", "127.1.0.0/16", "::1", "10.100.0.5", "10.100.0.0/24", "192.0.2.10", "198.51.100.0/24")
        for addr in refused:
            code, _, err = self.run_main("blacklist", "add", addr)
            self.assertEqual(code, 1, addr)
            self.assertIn("Refusing", err, addr)
        self.assertIn("sudo sbox f2b whitelist remove 192.0.2.10", self.run_main("blacklist", "add", "192.0.2.10")[2])
        self.assertFalse(self.black.exists())

    def test_overlap_with_existing_entry_refused(self) -> None:
        self.run_main("blacklist", "add", "198.51.100.0/24")
        code, _, err = self.run_main("blacklist", "add", "198.51.100.5")
        self.assertEqual(code, 1)
        self.assertIn("overlaps 198.51.100.0/24", err)
        self.run_main("blacklist", "add", "203.0.113.5")
        code, _, err = self.run_main("blacklist", "add", "203.0.113.0/24")
        self.assertEqual(code, 1)
        self.assertIn("overlaps 203.0.113.5", err)
        self.assertEqual(self.entries(), ["198.51.100.0/24", "203.0.113.5"])
        self.assertEqual(self.run_main("blacklist", "add", "2001:db8::/48")[0], 0)  # other family: no overlap

    def test_exact_duplicate_is_idempotent_and_rebans(self) -> None:
        self.run_main("blacklist", "add", "198.51.100.7")
        self.server.jails["sbox-blacklist"].clear()  # the jail lost it (database gone)
        code, out, _ = self.run_main("blacklist", "add", "198.51.100.7/32", "again")
        self.assertEqual(code, 0)
        self.assertIn("198.51.100.7 is already blacklisted.", out)
        self.assertEqual(self.entries(), ["198.51.100.7"])
        self.assertEqual(self.server.jails["sbox-blacklist"], ["198.51.100.7"])

    def test_own_ssh_ip_needs_force(self) -> None:
        with mock.patch.dict("os.environ", {"SSH_CONNECTION": "198.51.100.77 51000 192.0.2.1 22"}):
            for addr in ("198.51.100.77", "198.51.100.0/24"):
                code, _, err = self.run_main("blacklist", "add", addr)
                self.assertEqual(code, 1, addr)
                self.assertIn("connected from", err)
            self.assertFalse(self.black.exists())
            self.assertEqual(self.run_main("blacklist", "add", "198.51.100.0/24", "--force")[0], 0)
        self.assertEqual(self.entries(), ["198.51.100.0/24"])

    def test_dry_run(self) -> None:
        code, out, _ = self.run_main("blacklist", "add", "--dry-run", "198.51.100.7")
        self.assertEqual(code, 0)
        self.assertIn("Would blacklist 198.51.100.7", out)
        self.assertFalse(self.black.exists())
        self.run_main("blacklist", "add", "198.51.100.7")
        code, out, _ = self.run_main("blacklist", "remove", "198.51.100.7", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would remove", out)
        self.assertEqual(self.entries(), ["198.51.100.7"])
        self.assertEqual(self.server.jails["sbox-blacklist"], ["198.51.100.7"])

    def test_without_running_fail2ban_only_the_file_changes(self) -> None:
        self.server.running = False
        code, out, _ = self.run_main("blacklist", "add", "198.51.100.7")
        self.assertEqual(code, 0)
        self.assertIn("blacklist sync", out)
        self.assertEqual(self.entries(), ["198.51.100.7"])
        self.assertEqual(self.run_main("blacklist", "remove", "198.51.100.7")[0], 0)
        self.assertEqual(self.entries(), [])

    def test_without_blacklist_jail_only_the_file_changes(self) -> None:
        del self.server.jails["sbox-blacklist"]
        self.assertEqual(self.run_main("blacklist", "add", "198.51.100.7")[0], 0)
        self.assertEqual(self.sets("sbox-blacklist", "banip"), [])

    def test_sync(self) -> None:
        wanted = ["198.51.100.7", "203.0.113.0/24", "2001:db8::/48"]
        self.black.write_text(f2b.render_blacklist([(addr, "") for addr in wanted]))
        self.server.add_jail("sbox-blacklist", ["198.51.100.7", "192.0.2.99"])
        code, out, _ = self.run_main("blacklist", "sync", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would ban 203.0.113.0/24", out)
        self.assertIn("Would unban 192.0.2.99", out)
        self.assertEqual(self.server.jails["sbox-blacklist"], ["198.51.100.7", "192.0.2.99"])
        code, out, _ = self.run_main("blacklist", "sync")
        self.assertEqual(code, 0)
        self.assertEqual(sorted(self.server.jails["sbox-blacklist"]), sorted(wanted))
        code, out, _ = self.run_main("blacklist", "sync")
        self.assertIn("already matches", out)

    def test_sync_errors(self) -> None:
        self.server.running = False
        self.assertEqual(self.run_main("blacklist", "sync")[0], 1)
        self.server.running = True
        del self.server.jails["sbox-blacklist"]
        code, _, err = self.run_main("blacklist", "sync")
        self.assertEqual(code, 1)
        self.assertIn("sbox-blacklist jail is not active", err)

    def test_usage(self) -> None:
        self.assertEqual(self.run_main("blacklist")[0], 2)
        self.assertEqual(self.run_main("blacklist", "frobnicate")[0], 2)
        self.assertEqual(self.run_main("blacklist", "add")[0], 2)
        self.assertEqual(self.run_main("blacklist", "remove", "a", "b")[0], 2)


class TestAndReloadTest(F2bCase):
    def test_test_and_check(self) -> None:
        for name in ("test", "check"):
            code, out, _ = self.run_main(name)
            self.assertEqual(code, 0)
            self.assertIn("configuration test is successful", out)
        self.server.config_ok = False
        code, out, _ = self.run_main("test")
        self.assertEqual(code, 255)
        self.assertIn("ERROR", out)

    def test_reload_with_systemd_syncs_the_blacklist(self) -> None:
        self.black.write_text(f2b.render_blacklist([("198.51.100.7", "")]))
        code, out, _ = self.run_main("reload")
        self.assertEqual(code, 0)
        self.assertIn(("reload", "fail2ban.service"), self.server.systemctl_calls)
        self.assertNotIn(("reload",), self.server.calls)
        self.assertEqual(self.server.jails["sbox-blacklist"], ["198.51.100.7"])
        self.assertIn("fail2ban reloaded", out)

    def test_reload_without_systemd_uses_the_client(self) -> None:
        with mock.patch.object(f2b, "systemd_running", lambda: False):
            self.assertEqual(self.run_main("reload")[0], 0)
        self.assertIn(("reload",), self.server.calls)
        self.assertEqual(self.server.systemctl_calls, [])

    def test_reload_refuses_a_broken_config(self) -> None:
        self.server.config_ok = False
        code, _, err = self.run_main("reload")
        self.assertEqual(code, 1)
        self.assertIn("nothing reloaded", err)
        self.assertEqual(self.server.systemctl_calls, [])

    def test_reload_dry_run(self) -> None:
        code, out, _ = self.run_main("reload", "--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("Would run: systemctl reload fail2ban.service", out)
        self.assertEqual(self.server.systemctl_calls, [])


class RootAndUsageTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.server = FakeServer()
        self.server.add_jail("sbox-blacklist")
        patches = [
            mock.patch.object(f2b, "WHITELIST_FILE", Path(self.tmp.name) / "white"),
            mock.patch.object(f2b, "BLACKLIST_FILE", Path(self.tmp.name) / "black"),
            mock.patch.object(f2b, "run_cmd", self.server.run_cmd),
            mock.patch.object(f2b, "client", self.server.client),
            mock.patch.object(f2b.os, "geteuid", lambda: 1000),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def run_main(self, *args: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = f2b.main(["sbox-f2b", *args])
        return code, out.getvalue(), err.getvalue()

    def test_privileged_commands_need_root(self) -> None:
        for args in (
            ("status",), ("banned",), ("ban", "192.0.2.5"), ("unban", "192.0.2.5"), ("test",), ("check",), ("reload",),
            ("whitelist", "init"), ("whitelist", "add", "192.0.2.5"), ("whitelist", "remove", "192.0.2.5"),
            ("ignore", "add", "192.0.2.5"), ("blacklist", "add", "192.0.2.5"), ("blacklist", "remove", "192.0.2.5"),
            ("blacklist", "sync"),
        ):
            code, _, err = self.run_main(*args)
            self.assertEqual(code, 2, args)
            self.assertIn("needs root", err, args)
            self.assertIn("sudo sbox f2b", err, args)
        self.assertEqual(self.server.calls, [])
        self.assertFalse(f2b.WHITELIST_FILE.exists())
        self.assertFalse(f2b.BLACKLIST_FILE.exists())

    def test_lists_work_without_root(self) -> None:
        f2b.WHITELIST_FILE.write_text(f2b.render_whitelist([("192.0.2.10", "home")]))
        f2b.BLACKLIST_FILE.write_text(f2b.render_blacklist([("198.51.100.7", "bot")]))
        code, out, _ = self.run_main("whitelist", "list")
        self.assertEqual(code, 0)
        self.assertIn("192.0.2.10", out)
        code, out, _ = self.run_main("ignore", "list")
        self.assertEqual(code, 0)
        code, out, _ = self.run_main("blacklist", "list")
        self.assertEqual(code, 0)
        self.assertIn("198.51.100.7", out)
        self.assertEqual(self.server.calls, [])

    def test_help_and_usage(self) -> None:
        for args in (("--help",), ("-h",), ("help",), ("ban", "--help")):
            code, out, _ = self.run_main(*args)
            self.assertEqual(code, 0, args)
            self.assertIn("sbox f2b", out)
        self.assertEqual(self.run_main()[0], 2)
        code, _, err = self.run_main("frobnicate")
        self.assertEqual(code, 2)
        self.assertIn("unknown command", err)

    def test_require_root_passes_for_root(self) -> None:
        with mock.patch.object(f2b.os, "geteuid", lambda: 0):
            f2b.require_root("status")


class ParsingTest(unittest.TestCase):
    def test_jail_list_and_status(self) -> None:
        text = "Status\n|- Number of jail:\t2\n`- Jail list:\tsshd, sbox-blacklist\n"
        self.assertEqual(f2b.parse_jail_list(text), ["sshd", "sbox-blacklist"])
        self.assertEqual(f2b.parse_jail_list("Status\n|- Number of jail:\t0\n`- Jail list:\t\n"), [])
        st = f2b.parse_jail_status(sshd_status_text())
        self.assertEqual((st.current, st.total, st.banned), (2, 9, ["192.0.2.1", "2001:db8::1"]))

    def test_empty_banned_list(self) -> None:
        fake = FakeServer()
        fake.add_jail("sshd", [], total=3)
        st = f2b.parse_jail_status(fake.jail_text("sshd"))
        self.assertEqual((st.current, st.total, st.banned), (0, 3, []))

    def test_self_protection_helpers(self) -> None:
        with mock.patch.dict("os.environ", {"SSH_CONNECTION": "::ffff:192.0.2.5 1 2 3"}, clear=True):
            self.assertEqual(str(f2b.ssh_client_ip()), "192.0.2.5")
        with mock.patch.dict("os.environ", {"SSH_CONNECTION": "garbage", "SSH_CLIENT": "192.0.2.6 1 22"}, clear=True):
            self.assertEqual(str(f2b.ssh_client_ip()), "192.0.2.6")
        with mock.patch.dict("os.environ", {}, clear=True):
            self.assertIsNone(f2b.ssh_client_ip())


def sshd_status_text() -> str:
    fake = FakeServer()
    fake.add_jail("sshd", ["192.0.2.1", "2001:db8::1"], total=9)
    return fake.jail_text("sshd")


if __name__ == "__main__":
    unittest.main()
