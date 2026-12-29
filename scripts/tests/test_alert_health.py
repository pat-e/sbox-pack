"""Unit tests for scripts/sbox-alert and scripts/sbox-health (stdlib only).

Run with: python3 -m unittest discover -s scripts/tests -p 'test_*.py'
The two scripts have no .py suffix, so they are loaded by path.
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path
from types import ModuleType
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]


def load(name: str) -> ModuleType:
    loader = importlib.machinery.SourceFileLoader(name.replace("-", "_"), str(SCRIPTS / name))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


alert = load("sbox-alert")
health = load("sbox-health")
docker_status = load("sbox-docker-status")

MDSTAT_OK = """\
Personalities : [raid6] [raid5] [raid4] [raid0]
md0 : active raid5 sdd1[4] sdc1[2] sdb1[1] sda1[0]
      23441682432 blocks super 1.2 level 5, 512k chunk, algorithm 2 [4/4] [UUUU]
      bitmap: 0/59 pages [0KB], 65536KB chunk

md1 : active raid0 sdb2[1] sda2[0]
      1046528 blocks super 1.2 512k chunks

unused devices: <none>
"""

MDSTAT_DEGRADED = """\
Personalities : [raid5]
md0 : active raid5 sde1[5] sdc1[2] sdb1[1](F) sda1[0]
      23441682432 blocks super 1.2 level 5, 512k chunk, algorithm 2 [4/3] [U_UU]
      [====>................]  recovery = 22.1% (1726530944/7813894144) finish=512.3min speed=197956K/sec

md127 : inactive sdf[0](S)
      7813894144 blocks super 1.2

unused devices: <none>
"""


class MdstatTest(unittest.TestCase):
    def test_healthy_raid5_and_raid0(self) -> None:
        arrays = {a["name"]: a for a in health.parse_mdstat(MDSTAT_OK)}
        self.assertEqual(set(arrays), {"md0", "md1"})
        md0 = arrays["md0"]
        self.assertEqual((md0["level"], md0["state"], md0["degraded"]), ("raid5", "active", False))
        self.assertEqual((md0["devices_total"], md0["devices_up"]), (4, 4))
        self.assertEqual(md0["members"], ["sdd1", "sdc1", "sdb1", "sda1"])
        self.assertTrue(md0["redundant"])
        self.assertFalse(arrays["md1"]["redundant"])
        self.assertFalse(arrays["md1"]["degraded"])
        self.assertEqual(health.conditions({"raid": list(arrays.values()), "smart": [], "disks": []}), [])

    def test_degraded_recovering_and_inactive(self) -> None:
        arrays = {a["name"]: a for a in health.parse_mdstat(MDSTAT_DEGRADED)}
        md0 = arrays["md0"]
        self.assertTrue(md0["degraded"])
        self.assertEqual(md0["failed_members"], ["sdb1"])
        self.assertEqual(md0["sync"], {"action": "recovery", "percent": 22.1})
        self.assertEqual(arrays["md127"]["state"], "inactive")
        found = {c["id"]: c for c in health.conditions({"raid": list(arrays.values()), "smart": [], "disks": []})}
        self.assertEqual(set(found), {"health:raid-degraded:md0", "health:raid-inactive:md127"})
        self.assertIn("3/4 disks, recovery at 22.1%", found["health:raid-degraded:md0"]["message"])
        self.assertTrue(all(c["severity"] == "critical" for c in found.values()))

    def test_clean_rebuild_is_warning_not_critical(self) -> None:
        # Fresh RAID 5 creation (or a replaced healthy disk): [UUU_] with active
        # recovery and no (F) failed member is a warning, not critical.
        mdstat = """\
Personalities : [raid6] [raid5] [raid4]
md1 : active raid5 sdd1[4](S) sdc1[2] sdb1[1] sda1[0]
      23441676288 blocks super 1.2 level 5, 512k chunk, algorithm 2 [4/3] [UUU_]
      [=================>...]  recovery = 86.3% (6743234560/7813892096) finish=220.1min speed=81000K/sec

unused devices: <none>
"""
        arrays = health.parse_mdstat(mdstat)
        self.assertEqual(arrays[0]["failed_members"], [])
        self.assertTrue(arrays[0]["degraded"])
        (cond,) = health.conditions({"raid": arrays, "smart": [], "disks": []})
        self.assertEqual((cond["id"], cond["severity"]), ("health:raid-rebuilding:md1", "warning"))
        self.assertIn("rebuilding (3/4 disks, recovery at 86.3%)", cond["message"])
        # If recovery stops while still degraded, it escalates to critical.
        stalled = dict(arrays[0], sync=None)
        (cond2,) = health.conditions({"raid": [stalled], "smart": [], "disks": []})
        self.assertEqual((cond2["id"], cond2["severity"]), ("health:raid-degraded:md1", "critical"))

    def test_no_arrays(self) -> None:
        self.assertEqual(health.parse_mdstat("Personalities : \nunused devices: <none>\n"), [])
        self.assertEqual(health.parse_mdstat(""), [])


class DockerStatusTest(unittest.TestCase):
    def test_slow_run_does_not_overwrite_a_newer_state(self) -> None:
        # The first run reads the old state and is slow to finish; the second
        # must not even read before the first has written.
        first_reading, let_first_finish = threading.Event(), threading.Event()
        second_reading = threading.Event()
        states = iter(["old", "new"])

        def snapshot() -> dict[str, str]:
            state = next(states)
            if state == "old":
                first_reading.set()
                let_first_finish.wait(10)
            else:
                second_reading.set()
            return {"state": state}

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(docker_status, "snapshot", snapshot):
            target = Path(tmp) / "run" / "docker-status.json"
            first = threading.Thread(target=docker_status.refresh, args=(target,))
            second = threading.Thread(target=docker_status.refresh, args=(target,))
            first.start()
            self.assertTrue(first_reading.wait(10))
            second.start()
            try:
                self.assertFalse(second_reading.wait(0.3), "the second run did not wait for the lock")
            finally:
                let_first_finish.set()
                first.join(10)
                second.join(10)
            self.assertEqual(json.loads(target.read_text()), {"state": "new"})


class HealthConditionsTest(unittest.TestCase):
    def test_disk_smart_and_units(self) -> None:
        # Without alerts.conf: warning below 10 % free, critical below 5 %
        # (the old fixed rule was "over 90 % used").
        snapshot = {
            "raid": [],
            "smart": [{"device": "/dev/sda", "passed": False}, {"device": "/dev/sdb", "passed": None}],
            "disks": [{"mount": "/", "used_pct": 91.5}, {"mount": "/home", "used_pct": 90.0},
                      {"mount": "/srv", "used_pct": 96.0, "free": 4 * 2**30}],
            "failed_units": ["mdmonitor.service"],
        }
        found = health.conditions(snapshot)
        self.assertEqual([c["id"] for c in found],
                         ["health:smart-failed:/dev/sda", "health:disk-full:/", "health:disk-critical:/srv",
                          "health:unit-failed:mdmonitor.service"])
        self.assertEqual(found[2]["severity"], "critical")
        self.assertIn("/srv has 4.0 GiB free (4.0 %), below DISK_CRITICAL_FREE=5%", found[2]["message"])

    def test_container_buttons_are_no_failed_units(self) -> None:
        button = "sbox-container@stop-sonarr.service"
        found = health.conditions({"raid": [], "smart": [], "disks": [],
                                   "failed_units": [button, "mdmonitor.service"]})
        self.assertEqual([c["id"] for c in found], ["health:unit-failed:mdmonitor.service"])
        listing = (f"{button} loaded failed failed sbox-pack: stop-sonarr\n"
                   "mdmonitor.service loaded failed failed MD array monitor\n")
        res = subprocess.CompletedProcess([], 0, stdout=listing, stderr="")
        with mock.patch.object(health, "run", return_value=res), \
                mock.patch.object(health.Path, "is_dir", return_value=True):
            self.assertEqual(health.failed_units(), ["mdmonitor.service"])

    def test_parse_free(self) -> None:
        self.assertEqual(health.parse_free("10%"), ("pct", 10.0))
        self.assertEqual(health.parse_free(" 2.5 % "), ("pct", 2.5))
        self.assertEqual(health.parse_free("2TB"), ("bytes", 2e12))
        self.assertEqual(health.parse_free("1TiB"), ("bytes", float(2**40)))
        self.assertEqual(health.parse_free("300gib"), ("bytes", 300.0 * 2**30))
        self.assertEqual(health.parse_free("500 G"), ("bytes", 500.0 * 2**30))
        self.assertEqual(health.parse_free('"750MB"'), ("bytes", 750e6))
        self.assertIsNone(health.parse_free("off"))
        for bad in ("", "10", "ten%", "5 apples", "150%", "-1%"):
            with self.assertRaises(ValueError, msg=bad):
                health.parse_free(bad)

    def test_disk_levels_from_alerts_conf(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "alerts.conf"
            self.assertEqual(health.disk_levels(conf)["warning"]["value"], "10%")  # no file: defaults
            conf.write_text("# big disks\nDISK_WARN_FREE = 1TiB   # about 3 %\nDISK_CRITICAL_FREE=off\n")
            levels = health.disk_levels(conf)
            self.assertEqual(levels["errors"], [])
            self.assertEqual((levels["warning"]["value"], levels["warning"]["limit"]), ("1TiB", ["bytes", 2.0**40]))
            self.assertIsNone(levels["critical"]["limit"])
            big = {"mount": "/", "used_pct": 97.0, "free": 900 * 2**30}
            self.assertEqual(health.disk_level(big, levels), "warning")  # critical is off
            self.assertEqual(health.disk_level({**big, "free": 2**41}, levels), "ok")
            conf.write_text("DISK_WARN_FREE=lots\nDISK_WARNING=5%\n")
            levels = health.disk_levels(conf)
            self.assertEqual(levels["warning"]["value"], "10%")
            self.assertEqual(len(levels["errors"]), 2)
            snapshot = {"raid": [], "smart": [], "failed_units": [], "disk_alerts": levels,
                        "alerts_conf": str(conf), "disks": [{"mount": "/", "used_pct": 50.0, "free": 2**40}]}
            (cond,) = health.conditions(snapshot)
            self.assertEqual((cond["id"], cond["severity"]), ("health:alerts-conf", "warning"))
            self.assertIn("unknown setting 'DISK_WARNING'", cond["message"])
            self.assertIn("'lots' is not a number", cond["message"])

    def test_certificates(self) -> None:
        today = health.datetime.datetime(2026, 11, 29, tzinfo=health.datetime.UTC)
        le = health.parse_cert("subject=CN=host.example.com\nissuer=C=US, O=Let's Encrypt, CN=E6\n"
                               "notBefore=Sep 11 12:00:00 2026 GMT\nnotAfter=Dec 10 12:00:00 2026 GMT\n", today)
        self.assertEqual((le["days_left"], le["lifetime_days"], le["self_signed"]), (11, 90, False))
        own = health.parse_cert("subject=CN=host.example.com\nissuer=CN=host.example.com\n"
                                "notAfter=Nov 29 12:00:00 2027 GMT\n", today)
        self.assertTrue(own["self_signed"])
        self.assertIsNone(own["lifetime_days"])
        self.assertIsNone(health.parse_cert("garbage", today))

        def found(certs: list[dict], web: str = "web.example.com") -> list[tuple[str, str]]:
            return [(c["id"], c["severity"]) for c in health.conditions(
                {"raid": [], "smart": [], "disks": [], "web_host": web, "certs": certs})]

        # 90 days: certbot renews with 30 left; late below 22.5; critical below 7.
        def cert(host: str, left: int, lifetime: int | None = 90) -> dict:
            return {**le, "host": host, "days_left": left, "lifetime_days": lifetime}
        self.assertEqual(found([cert("a.example.com", 30), cert("b.example.com", 23)]), [])
        self.assertEqual(found([cert("a.example.com", 22)]), [("health:cert-renewal:a.example.com", "warning")])
        self.assertEqual(found([cert("a.example.com", 6)]), [("health:cert-expiry:a.example.com", "critical")])
        self.assertEqual(found([cert("a.example.com", -1)]), [("health:cert-expiry:a.example.com", "critical")])
        # 64 and 45 days: certbot renews with 21 and 15 left, which must stay quiet.
        self.assertEqual(found([cert("a.example.com", 21, 64), cert("b.example.com", 15, 45)]), [])
        self.assertEqual(found([cert("a.example.com", 15, 64), cert("b.example.com", 11, 45)]),
                         [("health:cert-renewal:a.example.com", "warning"),
                          ("health:cert-renewal:b.example.com", "warning")])
        # Unknown lifetime: assumed 90 days.
        self.assertEqual(found([cert("a.example.com", 22, None)]), [("health:cert-renewal:a.example.com", "warning")])
        # Self-signed: an alert only for the web host, never an expiry alert.
        self.assertEqual(found([{**own, "host": "web.example.com", "days_left": 3},
                                {**own, "host": "old.example.com", "days_left": 3}]),
                         [("health:cert-selfsigned:web.example.com", "info")])

    def test_web_host(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "sbox.conf"
            conf.write_text("# sbox-pack settings. No passwords.\nSBOX_MASTER=seed\nSBOX_WEB_HOST=box.example.com\n")
            self.assertEqual(health.web_host(conf), "box.example.com")
            self.assertEqual(health.web_host(Path(tmp) / "missing"), health.socket.getfqdn())

    def test_mounts_filter(self) -> None:
        mounts = (
            "/dev/md0 / ext4 rw 0 0\n"
            "/dev/sda1 /boot ext4 rw 0 0\n"
            "/dev/md0 /srv/bind ext4 rw 0 0\n"
            "/dev/loop0 /snap/x squashfs ro 0 0\n"
            "tmpfs /run tmpfs rw 0 0\n"
            "/dev/md1 /home ext4 rw 0 0\n"
        )
        self.assertEqual(health.parse_mounts(mounts), [("/dev/md0", "/"), ("/dev/md1", "/home")])

    def test_smart_scan_uses_scan_open_and_parses_temperature(self) -> None:
        # --scan-open resolves Linux SATA drives from "scsi" to "sat" so
        # smartctl queries ATA SMART instead of SCSI log pages (which return 0 C).
        scan_out = json.dumps({"devices": [
            {"name": "/dev/sda", "type": "sat", "protocol": "ATA"},
            {"name": "/dev/sdb", "type": "sat", "protocol": "ATA"},
        ]})
        sda_out = json.dumps({"model_name": "WDC WD40EFRX", "smart_status": {"passed": True},
                              "temperature": {"current": 24}})
        sdb_out = json.dumps({"smartctl": {"exit_status": 2}})
        calls: list[list[str]] = []

        def fake_run(cmd: list[str], timeout: int = 30) -> mock.Mock:
            calls.append(cmd)
            res = mock.Mock()
            if "--scan-open" in cmd:
                res.returncode, res.stdout = 0, scan_out
            elif "/dev/sda" in cmd:
                res.returncode, res.stdout = 0, sda_out
            else:
                res.returncode, res.stdout = 2, sdb_out
            return res

        with mock.patch.object(health.shutil, "which", return_value="/usr/sbin/smartctl"), \
                mock.patch.object(health, "run", side_effect=fake_run):
            entries = health.smart_scan()
        self.assertEqual(calls[0], ["smartctl", "--scan-open", "-j"])
        self.assertEqual(calls[1], ["smartctl", "-H", "-A", "-n", "standby", "-j", "-d", "sat", "/dev/sda"])
        self.assertEqual(entries[0], {"device": "/dev/sda", "type": "sat", "model": "WDC WD40EFRX",
                                      "passed": True, "temperature": 24, "standby": False})
        self.assertEqual(entries[1], {"device": "/dev/sdb", "type": "sat", "model": None,
                                      "passed": None, "temperature": None, "standby": True})
        with mock.patch.object(health.shutil, "which", return_value=None):
            self.assertEqual(health.smart_scan(), [])

    def test_detect_vm_and_smart_zero_temp_on_vm(self) -> None:
        kvm = mock.Mock(returncode=0, stdout="kvm\n")
        bare = mock.Mock(returncode=1, stdout="none\n")
        with mock.patch.object(health.shutil, "which", return_value="/usr/bin/systemd-detect-virt"), \
                mock.patch.object(health, "run", return_value=kvm) as mocked:
            self.assertEqual(health.detect_vm(), "kvm")
        mocked.assert_called_once_with(["systemd-detect-virt", "--vm"], timeout=5)
        with mock.patch.object(health.shutil, "which", return_value="/usr/bin/systemd-detect-virt"), \
                mock.patch.object(health, "run", return_value=bare):
            self.assertIsNone(health.detect_vm())
        with mock.patch.object(health.shutil, "which", return_value=None):
            self.assertIsNone(health.detect_vm())

        # Virtual SCSI disks on a VM report 0 C; clear it to None while keeping
        # real positive readings (e.g. a passed-through physical disk).
        scan_out = json.dumps({"devices": [
            {"name": "/dev/sda", "type": "scsi", "protocol": "SCSI"},
            {"name": "/dev/sdb", "type": "sat", "protocol": "ATA"},
        ]})
        sda_out = json.dumps({"smart_status": {"passed": True}, "temperature": {"current": 0}})
        sdb_out = json.dumps({"smart_status": {"passed": True}, "temperature": {"current": 33}})

        def fake_run(cmd: list[str], timeout: int = 30) -> mock.Mock:
            res = mock.Mock(returncode=0)
            res.stdout = scan_out if "--scan-open" in cmd else (sda_out if "/dev/sda" in cmd else sdb_out)
            return res

        with mock.patch.object(health.shutil, "which", return_value="/usr/sbin/smartctl"), \
                mock.patch.object(health, "run", side_effect=fake_run):
            vm_entries = health.smart_scan(vm="kvm")
            hw_entries = health.smart_scan(vm=None)
        self.assertIsNone(vm_entries[0]["temperature"])
        self.assertEqual(vm_entries[1]["temperature"], 33)
        self.assertEqual(hw_entries[0]["temperature"], 0)


class WireGuardFail2banTest(unittest.TestCase):
    # Fake keys: 43 base64 characters and "=", like WireGuard's, not real ones.
    PUB = "A" * 43 + "="
    OTHER = "B" * 43 + "="

    def test_wg_dump_names_and_no_secrets(self) -> None:
        dump = (
            "privkey-of-interface\tpubkey\t51000\toff\n"
            f"{self.PUB}\tpresharedsecret\t198.51.100.7:40000\t10.100.0.2/32\t1796000000\t5000\t7000\t25\n"
            f"{self.OTHER}\t(none)\t(none)\t10.100.0.3/32\t0\t0\t0\toff\n"
        )
        peers = health.parse_wg_dump(dump, {self.PUB: ("seed", "10.100.0.2")})
        self.assertEqual(peers[0], {"name": "seed", "address": "10.100.0.2", "latest_handshake": 1796000000,
                                    "rx": 5000, "tx": 7000})
        self.assertEqual(peers[1]["name"], "?")
        self.assertEqual(peers[1]["address"], "10.100.0.3")
        self.assertIsNone(peers[1]["latest_handshake"])
        self.assertNotIn("presharedsecret", json.dumps(peers))

    def test_fail2ban_status(self) -> None:
        status = "Status\n|- Number of jail:\t3\n`- Jail list:\tnginx-http-auth, recidive, sshd\n"
        self.assertEqual(health.parse_f2b_jails(status), ["nginx-http-auth", "recidive", "sshd"])
        self.assertEqual(health.parse_f2b_jails("Status\n"), [])
        jail = ("Status for the jail: sshd\n|- Filter\n|  |- Currently failed:\t1\n|  `- Total failed:\t20\n"
                "`- Actions\n   |- Currently banned:\t2\n   |- Total banned:\t9\n   `- Banned IP list:\t192.0.2.1 192.0.2.2\n")
        self.assertEqual(health.parse_f2b_jail(jail), (2, 9))

    def test_wireguard_absent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(health.wireguard(Path(tmp) / "none"))


class AlertStoreTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.store = Path(self.tmp.name) / "alerts.json"
        self.env = {"SBOX_ALERTS_FILE": str(self.store)}

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def alerts(self) -> list[dict]:
        return json.loads(self.store.read_text())["alerts"]

    def run_main(self, *args: str, env: dict[str, str] | None = None, stdin: str = "") -> int:
        with mock.patch("sys.stdin", io.StringIO(stdin)), mock.patch("sys.stderr", io.StringIO()), \
                mock.patch("sys.stdout", io.StringIO()):
            return alert.main(["sbox-alert", *args], {**self.env, **(env or {})})

    def test_mdadm_event_dedupes(self) -> None:
        self.assertEqual(self.run_main("DegradedArray", "/dev/md0"), 0)
        self.assertEqual(self.run_main("DegradedArray", "/dev/md0"), 0)
        self.assertEqual(self.run_main("Fail", "/dev/md0", "/dev/sdb1"), 0)
        alerts = {a["id"]: a for a in self.alerts()}
        self.assertEqual(alerts["mdadm:DegradedArray:/dev/md0"]["count"], 2)
        self.assertEqual(alerts["mdadm:Fail:/dev/md0"]["severity"], "critical")
        self.assertIn("member /dev/sdb1", alerts["mdadm:Fail:/dev/md0"]["message"])
        self.assertEqual(self.store.stat().st_mode & 0o777, 0o644)

    def test_mdadm_disappeared_but_active(self) -> None:
        # mdadm's monitor at boot: DeviceDisappeared for /dev/md/md3 (no such
        # link), while /proc/mdstat lists md3 as active. Info, not critical.
        proc = Path(self.tmp.name) / "proc"
        proc.mkdir()
        (proc / "mdstat").write_text(
            "Personalities : [raid0] [raid1]\n"
            "md3 : active raid1 sdc3[2] sdb3[1] sda3[0] sdd3[3]\n"
            "      1046528 blocks super 1.2 [4/4] [UUUU]\n\n"
            "md127 : active raid0 sdc4[2] sdb4[1] sda4[0] sdd4[3]\n"
            "      31250000000 blocks super 1.2 512k chunks\n\n"
            "unused devices: <none>\n")
        env = {"SBOX_PROC": str(proc)}
        self.assertEqual(self.run_main("DeviceDisappeared", "/dev/md/md3", env=env), 0)
        self.assertEqual(self.run_main("DeviceDisappeared", "/dev/md2", env=env), 0)
        self.assertEqual(self.run_main("DeviceDisappeared", "/dev/md12", env=env), 0)
        self.assertEqual(self.run_main("NewArray", "/dev/md3", env=env), 0)
        self.assertEqual(self.run_main("NewArray", "/dev/md5", env=env), 0)
        alerts = {a["id"]: a for a in self.alerts()}
        self.assertEqual(alerts["mdadm:DeviceDisappeared:/dev/md/md3"]["severity"], "info")
        self.assertIn("still active", alerts["mdadm:DeviceDisappeared:/dev/md/md3"]["message"])
        self.assertEqual(alerts["mdadm:DeviceDisappeared:/dev/md2"]["severity"], "critical")
        self.assertEqual(alerts["mdadm:DeviceDisappeared:/dev/md12"]["severity"], "critical")
        # The boot-time pair for an active array goes straight to the history;
        # a vanished array, or a new one not (yet) active, stays open.
        resolved = {k: a["resolved"] for k, a in alerts.items()}
        self.assertEqual(resolved, {"mdadm:DeviceDisappeared:/dev/md/md3": True, "mdadm:DeviceDisappeared:/dev/md2": False,
                                    "mdadm:DeviceDisappeared:/dev/md12": False, "mdadm:NewArray:/dev/md3": True,
                                    "mdadm:NewArray:/dev/md5": False})
        history = json.loads(self.store.read_text())["history"]
        self.assertEqual(sorted(e["id"] for e in history), ["mdadm:DeviceDisappeared:/dev/md/md3", "mdadm:NewArray:/dev/md3"])
        # The next boot: one more episode each, still nothing open.
        self.assertEqual(self.run_main("DeviceDisappeared", "/dev/md/md3", env=env), 0)
        self.assertEqual(len(json.loads(self.store.read_text())["history"]), 3)
        self.assertTrue(next(a for a in self.alerts() if a["id"] == "mdadm:DeviceDisappeared:/dev/md/md3")["resolved"])

    def test_mdadm_degraded_clean_rebuild_is_warning(self) -> None:
        proc = Path(self.tmp.name) / "proc"
        proc.mkdir()
        (proc / "mdstat").write_text(
            "Personalities : [raid5]\n"
            "md1 : active raid5 sdd1[4](S) sdc1[2] sdb1[1] sda1[0]\n"
            "      23441676288 blocks super 1.2 level 5, 512k chunk, algorithm 2 [4/3] [UUU_]\n"
            "      [=================>...]  recovery = 86.3% (6743234560/7813892096)\n\n"
            "md2 : active raid5 sde1[4](S) sdd1[3] sdc1[2] sdb1[1](F) sda1[0]\n"
            "      7813894144 blocks super 1.2 [4/3] [U_UU]\n"
            "      [====>................]  recovery = 22.1% (1726530944/7813894144)\n\n"
            "md3 : active raid5 sdc1[2] sdb1[1] sda1[0]\n"
            "      7813894144 blocks super 1.2 [4/3] [UUU_]\n\n"
            "unused devices: <none>\n")
        env = {"SBOX_PROC": str(proc)}
        self.assertEqual(self.run_main("DegradedArray", "/dev/md1", env=env), 0)
        self.assertEqual(self.run_main("DegradedArray", "/dev/md2", env=env), 0)
        self.assertEqual(self.run_main("DegradedArray", "/dev/md3", env=env), 0)
        alerts = {a["id"]: a for a in self.alerts()}
        self.assertEqual(alerts["mdadm:DegradedArray:/dev/md1"]["severity"], "warning")
        self.assertIn("rebuilding cleanly", alerts["mdadm:DegradedArray:/dev/md1"]["message"])
        self.assertEqual(alerts["mdadm:DegradedArray:/dev/md2"]["severity"], "critical")
        self.assertEqual(alerts["mdadm:DegradedArray:/dev/md3"]["severity"], "critical")

    def test_ack_closes_event_alerts(self) -> None:
        # mdadm/smartd events never resolve by themselves: an ack closes them
        # (to the history), and a repeat opens a new, unacknowledged alert.
        self.assertEqual(self.run_main("Fail", "/dev/md0", "/dev/sdb1"), 0)
        self.assertEqual(self.run_main("ack", "mdadm:Fail:/dev/md0"), 0)
        (entry,) = self.alerts()
        self.assertTrue(entry["resolved"])
        history = json.loads(self.store.read_text())["history"]
        self.assertEqual([e["id"] for e in history], ["mdadm:Fail:/dev/md0"])
        self.assertEqual(self.run_main("Fail", "/dev/md0", "/dev/sdb1"), 0)
        (entry,) = self.alerts()
        self.assertEqual((entry["resolved"], entry["acked"]), (False, False))
        # A health condition is only hidden by an ack, not closed.
        cond = [{"id": "health:disk-full:/", "severity": "warning", "message": "/ is 95% full"}]
        self.assertEqual(self.run_main("sync", "health", stdin=json.dumps(cond)), 0)
        self.assertEqual(self.run_main("ack", "health:disk-full:/"), 0)
        disk = next(a for a in self.alerts() if a["id"] == "health:disk-full:/")
        self.assertEqual((disk["acked"], disk["resolved"]), (True, False))

    def test_close_acked_from_dashboard_file(self) -> None:
        for dev in ("/dev/md/md1", "/dev/md/md2"):
            self.assertEqual(self.run_main("DeviceDisappeared", dev), 0)
        cond = [{"id": "health:disk-full:/", "severity": "warning", "message": "/ is 95% full"}]
        self.assertEqual(self.run_main("sync", "health", stdin=json.dumps(cond)), 0)
        last = {a["id"]: a["last_seen"] for a in self.alerts()}
        acks = Path(self.tmp.name) / "acks.json"
        acks.write_text(json.dumps({
            "mdadm:DeviceDisappeared:/dev/md/md1": last["mdadm:DeviceDisappeared:/dev/md/md1"],  # acked after it
            "mdadm:DeviceDisappeared:/dev/md/md2": "2000-01-01T00:00:00+00:00",  # before its last occurrence
            "health:disk-full:/": "2099-01-01T00:00:00+00:00",  # not an event: stays
            "mdadm:Fail:/dev/nonexistent": "2099-01-01T00:00:00+00:00",
        }))
        self.assertEqual(self.run_main("close-acked", env={"SBOX_DASH_ACKS": str(acks)}), 0)
        state = {a["id"]: a["resolved"] for a in self.alerts()}
        self.assertEqual(state, {"mdadm:DeviceDisappeared:/dev/md/md1": True,
                                 "mdadm:DeviceDisappeared:/dev/md/md2": False, "health:disk-full:/": False})
        self.assertEqual(len(json.loads(self.store.read_text())["history"]), 1)
        # Missing, broken or odd acks files close nothing.
        for text in (None, "not json", "[1, 2]", "x" * 1_000_001):
            if text is None:
                acks.unlink(missing_ok=True)
            else:
                acks.write_text(text)
            self.assertEqual(self.run_main("close-acked", str(acks)), 0)
        self.assertEqual(sum(a["resolved"] for a in self.alerts()), 1)

    def test_smartd_environment(self) -> None:
        env = {"SMARTD_DEVICE": "/dev/sda", "SMARTD_FAILTYPE": "CurrentPendingSector",
               "SMARTD_MESSAGE": "Device: /dev/sda, 8 Currently unreadable (pending) sectors"}
        self.assertEqual(self.run_main(env=env), 0)
        (entry,) = self.alerts()
        self.assertEqual((entry["id"], entry["severity"], entry["source"]),
                         ("smartd:CurrentPendingSector:/dev/sda", "critical", "smartd"))
        self.assertEqual(self.run_main(env={"SMARTD_DEVICE": "/dev/sdb", "SMARTD_FAILTYPE": "EmailTest"}), 0)
        self.assertEqual(self.alerts()[1]["severity"], "info")

    def test_sync_raises_resolves_and_reopens(self) -> None:
        cond = [{"id": "health:disk-full:/", "severity": "warning", "message": "/ is 95% full"}]
        self.assertEqual(self.run_main("sync", "health", stdin=json.dumps(cond)), 0)
        self.assertEqual(self.run_main("ack", "health:disk-full:/"), 0)
        self.assertTrue(self.alerts()[0]["acked"])
        self.assertEqual(self.run_main("sync", "health", stdin="[]"), 0)
        self.assertTrue(self.alerts()[0]["resolved"])
        # The condition returns: shown again, the earlier ack no longer applies.
        self.assertEqual(self.run_main("sync", "health", stdin=json.dumps(cond)), 0)
        (entry,) = self.alerts()
        self.assertEqual((entry["resolved"], entry["acked"], entry["count"]), (False, False, 2))

    def test_history_episodes_and_purge(self) -> None:
        cond = [{"id": "health:disk-full:/", "severity": "warning", "message": "/ is 95% full"}]
        for _ in range(3):
            self.run_main("sync", "health", stdin=json.dumps(cond))
        self.run_main("sync", "health", stdin="[]")
        self.run_main("sync", "health", stdin=json.dumps(cond))
        self.run_main("sync", "health", stdin="[]")
        history = json.loads(self.store.read_text())["history"]
        # Two episodes: seen 3 times, then once; each with its own opening time.
        self.assertEqual([(e["id"], e["seen"]) for e in history], [("health:disk-full:/", 3), ("health:disk-full:/", 1)])
        self.assertTrue(all(e["opened"] <= e["resolved"] for e in history))
        self.assertEqual(self.alerts()[0]["count"], 4)  # the entry keeps the total
        data = json.loads(self.store.read_text())
        data["history"][0]["resolved"] = "2026-01-01T00:00:00+00:00"
        self.store.write_text(json.dumps(data))
        with mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(self.run_main("purge", "30"), 0)
            self.assertEqual(len(json.loads(self.store.read_text())["history"]), 1)
            self.assertEqual(self.run_main("history"), 0)
            self.assertEqual(self.run_main("purge", "all"), 0)
        data = json.loads(self.store.read_text())
        self.assertEqual((data["history"], data["alerts"]), ([], []))
        self.assertEqual(self.run_main("purge", "soon"), 2)

    def test_old_store_gets_a_history(self) -> None:
        self.store.write_text(json.dumps({"version": 1, "alerts": [
            {"id": "a", "source": "health", "severity": "info", "message": "m", "first_seen": "2026-11-01T00:00:00+00:00",
             "last_seen": "2026-11-01T01:00:00+00:00", "count": 5, "acked": False, "resolved": True,
             "resolved_at": "2026-11-01T01:01:00+00:00"}]}))
        self.run_main("sync", "health", stdin="[]")
        (ep,) = json.loads(self.store.read_text())["history"]
        self.assertEqual((ep["id"], ep["opened"], ep["resolved"], ep["seen"]),
                         ("a", "2026-11-01T00:00:00+00:00", "2026-11-01T01:01:00+00:00", 5))

    def test_history_is_capped(self) -> None:
        data = alert.empty_store()
        for i in range(alert.MAX_HISTORY + 5):
            alert.raise_alert(data, f"x:{i}", "health", "info", "x")
            alert.resolve(data, f"x:{i}")
        self.assertEqual(len(data["history"]), alert.MAX_HISTORY)
        self.assertEqual(data["history"][-1]["id"], f"x:{alert.MAX_HISTORY + 4}")

    def test_sync_leaves_other_sources_alone(self) -> None:
        self.run_main("DegradedArray", "/dev/md0")
        self.run_main("sync", "health", stdin="[]")
        self.assertFalse(self.alerts()[0]["resolved"])

    def test_bad_input_and_usage(self) -> None:
        self.assertEqual(self.run_main("sync", "health", stdin="{not json"), 2)
        self.assertEqual(self.run_main("ack", "nope"), 1)
        self.assertEqual(self.run_main(), 2)

    def test_corrupt_store_is_moved_aside(self) -> None:
        self.store.write_text("{broken")
        self.assertEqual(self.run_main("NewArray", "/dev/md1"), 0)
        self.assertEqual(len(self.alerts()), 1)
        self.assertEqual(len(list(Path(self.tmp.name).glob("alerts.json.corrupt-*"))), 1)

    def test_prune_keeps_open_alerts(self) -> None:
        data = alert.empty_store()
        for i in range(alert.MAX_ALERTS):
            alert.raise_alert(data, f"old:{i}", "health", "info", "old")
            alert.resolve(data, f"old:{i}")
        alert.raise_alert(data, "new", "health", "critical", "new")
        self.assertEqual(len(data["alerts"]), alert.MAX_ALERTS)
        self.assertIn("new", [a["id"] for a in data["alerts"]])


class AlertsConfMigrationTest(unittest.TestCase):
    def run_migration(self, tmp: Path, conf: Path, dry_run: bool = False) -> subprocess.CompletedProcess[str]:
        markers = tmp / "installed"
        markers.mkdir(parents=True, exist_ok=True)
        (markers / "base").write_text("")
        env = {
            **os.environ,
            "SBOX_ROOT": str(SCRIPTS.parent),
            "SBOX_MARKERS": str(markers),
            "SBOX_LOG_FILE": str(tmp / "install.log"),
            "SBOX_ALERTS_CONF": str(conf),
            "SBOX_DRY_RUN": "1" if dry_run else "0",
        }
        return subprocess.run(
            ["bash", str(SCRIPTS / "migrations" / "0042-alerts-conf-comments.sh")],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_updates_comment_and_preserves_custom_values(self) -> None:
        old_file = (
            "# /etc/sbox-pack/alerts.conf\n"
            "# A value sbox-health cannot read raises its own warning on the dashboard,\n"
            "# and the default (10% and 5%) is used until it is fixed.\n"
            "#\n"
            "DISK_WARN_FREE=1TiB\n"
            "DISK_CRITICAL_FREE=300GiB\n"
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            conf = tmp / "alerts.conf"
            conf.write_text(old_file)

            dry = self.run_migration(tmp, conf, dry_run=True)
            self.assertEqual(dry.returncode, 0, dry.stderr)
            self.assertEqual(conf.read_text(), old_file)

            res = self.run_migration(tmp, conf)
            self.assertEqual(res.returncode, 0, res.stderr)
            updated = conf.read_text()
            self.assertIn("#   DISK_WARN_FREE=10%       WARNING  (yellow bar)", updated)
            self.assertIn("#   DISK_CRITICAL_FREE=5%    CRITICAL (red bar)", updated)
            self.assertIn("DISK_WARN_FREE=1TiB\nDISK_CRITICAL_FREE=300GiB\n", updated)
            self.assertEqual(conf.stat().st_mode & 0o777, 0o644)
            # sbox-health still parses the updated file cleanly with the user's values
            levels = health.disk_levels(conf)
            self.assertEqual(levels["errors"], [])
            self.assertEqual(levels["warning"]["value"], "1TiB")
            self.assertEqual(levels["critical"]["value"], "300GiB")

            # Re-running is idempotent
            again = self.run_migration(tmp, conf)
            self.assertEqual(again.returncode, 0, again.stderr)
            self.assertEqual(conf.read_text(), updated)

    def test_leaves_custom_file_untouched(self) -> None:
        custom = "# my custom alerts.conf\nDISK_WARN_FREE=500GiB\nDISK_CRITICAL_FREE=off\n"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            conf = tmp / "alerts.conf"
            conf.write_text(custom)
            res = self.run_migration(tmp, conf)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(conf.read_text(), custom)


if __name__ == "__main__":
    unittest.main()
