"""Unit tests for scripts/lib/applogin.py (the file edits behind sbox_app_login).

The login itself is tested with the real images in test-applogin.sh."""

from __future__ import annotations

import base64
import contextlib
import hashlib
import importlib.util
import io
import json
import re
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path
from typing import Any
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("applogin", ROOT / "scripts" / "lib" / "applogin.py")
assert spec is not None and spec.loader is not None
applogin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(applogin)


class QbittorrentTest(unittest.TestCase):
    def test_hash_is_qbittorrents_pbkdf2(self) -> None:
        value = applogin.qbt_hash("Test-Pass-123")
        m = re.fullmatch(r"@ByteArray\(([A-Za-z0-9+/=]+):([A-Za-z0-9+/=]+)\)", value)
        assert m is not None
        salt, key = base64.b64decode(m.group(1)), base64.b64decode(m.group(2))
        self.assertEqual(len(salt), 16)
        self.assertEqual(key, hashlib.pbkdf2_hmac("sha512", b"Test-Pass-123", salt, 100_000, 64))

    def test_after_first_start_keys_go_to_webui_section(self) -> None:
        conf = "[Meta]\nMigrationVersion=12\n\n[Preferences]\nWebUI\\Username=old\nX=1\n\n[WebUI]\nPort=10767\nUsername=admin\n"
        out = applogin.qbittorrent_conf(conf, "seed", "H")
        self.assertIn('[WebUI]\nUsername=seed\nPassword_PBKDF2="H"\nPort=10767\n', out)
        self.assertNotIn("Username=admin", out)
        self.assertNotIn("WebUI\\Username=old", out)
        self.assertIn("X=1", out)

    def test_before_first_start_keys_go_to_preferences(self) -> None:
        self.assertEqual(applogin.qbittorrent_conf("", "seed", "H"),
                         '\n[Preferences]\nWebUI\\Username=seed\nWebUI\\Password_PBKDF2="H"\n')
        out = applogin.qbittorrent_conf("[Preferences]\nX=1\n", "seed", "H")
        self.assertTrue(out.startswith('[Preferences]\nWebUI\\Username=seed\nWebUI\\Password_PBKDF2="H"\nX=1'))


class QbittorrentSavePathTest(unittest.TestCase):
    HOME = "/home/seed/torrents/qbittorrent"

    def test_image_default_and_tilde_are_replaced(self) -> None:
        for value in ("/downloads/", "/config/Downloads", "/config/Downloads/~/torrents/qbittorrent", ""):
            conf = f"[BitTorrent]\nSession\\DefaultSavePath={value}\nSession\\Port=6881\n"
            out, changed = applogin.qbittorrent_save_path(conf, self.HOME)
            self.assertTrue(changed, value)
            self.assertIn(f"Session\\DefaultSavePath={self.HOME}\n", out)
            self.assertIn(f"Session\\TempPath={self.HOME}/incomplete\n", out)
            self.assertIn("Session\\Port=6881", out)

    def test_users_choice_is_kept(self) -> None:
        conf = "[BitTorrent]\nSession\\DefaultSavePath=/home/seed/films\nSession\\TempPath=/home/seed/tmp\n"
        out, changed = applogin.qbittorrent_save_path(conf, self.HOME)
        self.assertFalse(changed)
        self.assertEqual(out, conf)
        again, changed = applogin.qbittorrent_save_path(applogin.qbittorrent_save_path(
            "[BitTorrent]\nSession\\DefaultSavePath=/downloads/\n", self.HOME)[0], self.HOME)
        self.assertFalse(changed)  # idempotent

    def test_before_first_start(self) -> None:
        out, changed = applogin.qbittorrent_save_path("[Preferences]\nDownloads\\SavePath=/downloads/\n", self.HOME)
        self.assertTrue(changed)
        self.assertIn(f"Downloads\\SavePath={self.HOME}", out)


class QbittorrentSeedingTest(unittest.TestCase):
    def test_settings_replace_qbittorrents_defaults(self) -> None:
        conf = ("[BitTorrent]\nSession\\Port=6881\nSession\\QueueingSystemEnabled=true\n"
                "Session\\MaxConnections=-1\n\n[Network]\nCookies=@Invalid()\n\n[WebUI]\nPort=10767\n")
        out = applogin.qbittorrent_seeding(conf)
        self.assertIn("Session\\QueueingSystemEnabled=false\n", out)
        self.assertIn("Session\\MaxConnections=500\n", out)
        self.assertIn("Session\\Preallocation=true\n", out)
        self.assertNotIn("=true\nSession\\QueueingSystemEnabled=true", out)
        self.assertEqual(out.count("QueueingSystemEnabled"), 1)
        self.assertEqual(out.count("MaxConnections="), 1)
        for kept in ("Session\\Port=6881", "Cookies=@Invalid()", "[WebUI]\nPort=10767"):
            self.assertIn(kept, out)
        self.assertIn("[Network]\nPortForwardingEnabled=false\n", out)
        self.assertEqual(applogin.qbittorrent_seeding(out), out)  # idempotent

    def test_sections_created(self) -> None:
        out = applogin.qbittorrent_seeding("[Preferences]\nX=1\n")
        self.assertIn("\n[BitTorrent]\nSession\\QueueingSystemEnabled=false\n", out)
        self.assertTrue(out.endswith("[Network]\nPortForwardingEnabled=false\n"))
        # Saltbox's uTP switch-off is not taken over.
        self.assertNotIn("BTProtocol", out)

    def test_common_keys_on_every_tier(self) -> None:
        common = {"QueueingSystemEnabled": "false", "FilePoolSize": "5000", "CoalesceReadWrite": "true",
                  "DiskIOReadMode": "EnableOSCache", "DiskIOWriteMode": "EnableOSCache",
                  "DiskCacheTTL": "60", "SocketBacklogSize": "1000", "MultiConnectionsPerIp": "true",
                  "PieceExtentAffinity": "true", "SuggestMode": "true", "Preallocation": "true"}
        for storage in ("hdd", "hdd-raid", "ssd"):
            for link in (1000, 10000):
                profile = applogin.qbittorrent_seeding_profile(8192, storage, link)
                session = profile["[BitTorrent]"]
                for key, value in common.items():
                    self.assertEqual(session[f"Session\\{key}"], value, (storage, link, key))
                self.assertEqual(profile["[Network]"], {"PortForwardingEnabled": "false"})

    def test_tiers_by_link_and_storage(self) -> None:
        keys = ("DiskQueueSize", "AsyncIOThreadsCount", "SendBufferLowWatermark", "SendBufferWatermark",
                "SendBufferWatermarkFactor", "RequestQueueSize", "MaxConnections", "MaxConnectionsPerTorrent",
                "MaxUploads", "MaxUploadsPerTorrent", "ConnectionSpeed")
        tiers = {
            (1000, "hdd"): (16777216, 4, 3072, 10240, 150, 2000, 500, 100, 60, 15, 50),
            (1000, "hdd-raid"): (67108864, 8, 3072, 16384, 150, 4000, 750, 150, 100, 25, 50),
            (1000, "ssd"): (67108864, 12, 5120, 20480, 200, 4000, 1000, 200, 100, 25, 50),
            (2500, "hdd"): (67108864, 4, 3072, 16384, 250, 4000, 800, 150, 120, 30, 100),
            (2500, "hdd-raid"): (67108864, 8, 3072, 16384, 250, 8000, 1000, 200, 180, 40, 100),
            (10000, "ssd"): (134217728, 16, 5120, 32768, 300, 10000, 2000, 300, 300, 100, 150),
        }
        for (link, storage), values in tiers.items():
            session = applogin.qbittorrent_seeding_profile(8192, storage, link)["[BitTorrent]"]
            got = tuple(int(session[f"Session\\{k}"]) for k in keys)
            self.assertEqual(got, values, (link, storage))
        self.assertEqual(applogin.qbittorrent_seeding_profile(8192, "hdd", 2499),
                         applogin.qbittorrent_seeding_profile(8192, "hdd", 1000))
        self.assertEqual(applogin.qbittorrent_seeding_profile(), applogin.qbittorrent_seeding_profile(8192, "hdd", 1000))

    def test_cache_by_ram(self) -> None:
        for mem, want in ((31000, 512), (14000, 512), (13999, 256), (7000, 256), (3500, 256),
                          (3499, 128), (1024, 128)):
            self.assertEqual(applogin.qbittorrent_cache_mib(mem), want, mem)
            for link in (1000, 10000):
                for storage in ("hdd", "hdd-raid", "ssd"):
                    session = applogin.qbittorrent_seeding_profile(mem, storage, link)["[BitTorrent]"]
                    self.assertEqual(session["Session\\DiskCacheSize"], str(want), (mem, link, storage))

    def test_command(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "qBittorrent.conf"
            conf.write_text("[BitTorrent]\nSession\\Port=6881\n", encoding="utf-8")
            self.assertEqual(applogin.main(["qbittorrent-seeding", str(conf)]), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"),
                             applogin.qbittorrent_seeding("[BitTorrent]\nSession\\Port=6881\n"))
            self.assertEqual(applogin.main(["qbittorrent-seeding", str(conf), "--link-mbps", "10000",
                                            "--storage", "ssd", "--mem-mib", "31000"]), 0)
            out = conf.read_text(encoding="utf-8")
            self.assertIn("Session\\DiskCacheSize=512\n", out)
            self.assertIn("Session\\MaxConnections=2000\n", out)
            with contextlib.redirect_stderr(io.StringIO()):
                for bad in (["--storage", "nvme"], ["--mem-mib", "0"], ["--link-mbps", "-1"],
                            ["--mem-mib"], ["--other", "1"]):
                    self.assertEqual(applogin.main(["qbittorrent-seeding", str(conf), *bad]), 2, bad)
            self.assertEqual(conf.read_text(encoding="utf-8"), out)
            self.assertEqual(applogin.main(["qbittorrent-seeding", str(conf), "--storage", "hdd-raid"]), 0)
            self.assertIn("Session\\RequestQueueSize=4000\n", conf.read_text(encoding="utf-8"))


class QbittorrentRecommendTest(unittest.TestCase):
    # Saltbox's defaults, as sbox-pack set them before the hardware profiles.
    OLD = ("[BitTorrent]\nSession\\Port=6881\nSession\\CoalesceReadWrite=false\nSession\\MaxConnections=-1\n"
           "Session\\MaxConnectionsPerTorrent=-1\nSession\\MaxUploads=-1\nSession\\MaxUploadsPerTorrent=-1\n"
           "\n[Network]\nPortForwardingEnabled=false\n")
    # Tuned by hand for a 10 Gbit/s link and hard disks: other values than the
    # profile's are the user's choice.
    TUNED = ("[BitTorrent]\nSession\\CoalesceReadWrite=true\nSession\\DiskCacheSize=512\n"
             "Session\\DiskIOReadMode=EnableOSCache\nSession\\DiskIOWriteMode=EnableOSCache\n"
             "Session\\DiskQueueSize=134217728\nSession\\MaxConnections=3000\n"
             "Session\\MaxConnectionsPerTorrent=300\nSession\\MaxUploads=250\nSession\\MaxUploadsPerTorrent=50\n")

    def test_fresh_and_tuned_configs_are_quiet(self) -> None:
        for mem in (1024, 8192, 31000):
            for storage in ("hdd", "hdd-raid", "ssd"):
                for link in (1000, 10000):
                    fresh = applogin.qbittorrent_seeding("[BitTorrent]\n", mem, storage, link)
                    self.assertEqual(applogin.qbittorrent_recommend(fresh, mem, storage, link), "")
        self.assertEqual(applogin.qbittorrent_recommend(self.TUNED, 31000, "hdd", 10000), "")

    def test_default_disk_io_modes_are_quiet(self) -> None:
        # Without DiskIO*Mode qBittorrent uses EnableOSCache.
        text = (self.TUNED.replace("DiskCacheSize=512", "DiskCacheSize=256")
                .replace("Session\\DiskIOReadMode=EnableOSCache\n", "")
                .replace("Session\\DiskIOWriteMode=EnableOSCache\n", ""))
        self.assertNotIn("DiskIO", text)
        self.assertEqual(applogin.qbittorrent_recommend(text, 8192, "hdd", 1000), "")

    def test_large_uncached_and_auto_caches_are_flagged(self) -> None:
        # What sbox-pack v0.1.79 set on a large server with a fast link, and Auto.
        old = self.TUNED.replace("EnableOSCache", "DisableOSCache").replace("DiskCacheSize=512", "DiskCacheSize=4096")
        for text in (old, self.TUNED.replace("DiskCacheSize=512", "DiskCacheSize=-1")):
            out = applogin.qbittorrent_recommend(text, 31000, "hdd", 10000)
            self.assertEqual(out.count("\n   - "), 1, out)
            for want in ("Session\\DiskIOReadMode=EnableOSCache", "Session\\DiskIOWriteMode=EnableOSCache",
                         "Session\\DiskCacheSize=512", "Session\\DiskCacheTTL=60", "MGLRU"):
                self.assertIn(want, out)

    def test_old_defaults_on_hard_disks(self) -> None:
        out = applogin.qbittorrent_recommend(self.OLD, 31000, "hdd", 10000)
        self.assertTrue(out.startswith("qBittorrent: ~/docker/qbittorrent/qBittorrent/qBittorrent.conf\n"))
        self.assertEqual(out.count("\n   - "), 4)
        for want in ("Session\\DiskIOReadMode=EnableOSCache", "Session\\DiskIOWriteMode=EnableOSCache",
                     "Session\\DiskCacheSize=512", "Session\\DiskCacheTTL=60", "Session\\CoalesceReadWrite=true",
                     "Session\\DiskQueueSize=67108864", "Session\\MaxConnections=800",
                     "Session\\MaxConnectionsPerTorrent=150", "Session\\MaxUploads=120",
                     "Session\\MaxUploadsPerTorrent=30", "Tools > Options", "docker compose stop qbittorrent",
                     "docker compose start qbittorrent", "overwrites qBittorrent.conf"):
            self.assertIn(want, out)

    def test_old_defaults_on_hdd_raid(self) -> None:
        out = applogin.qbittorrent_recommend(self.OLD, 8192, "hdd-raid", 10000)
        self.assertEqual(out.count("\n   - "), 4)
        for want in ("Session\\MaxConnections=1000", "Session\\MaxConnectionsPerTorrent=200",
                     "Session\\MaxUploads=180", "Session\\MaxUploadsPerTorrent=40"):
            self.assertIn(want, out)
        out = applogin.qbittorrent_recommend(self.OLD, 8192, "hdd-raid", 1000)
        self.assertIn("Session\\MaxConnections=750", out)
        self.assertIn("Session\\MaxUploads=100", out)
        for unwanted in ("SendBuffer", "AsyncIOThreadsCount", "RequestQueueSize"):
            self.assertNotIn(unwanted, out)

    def test_old_defaults_on_ssd(self) -> None:
        out = applogin.qbittorrent_recommend(self.OLD, 8192, "ssd", 1000)
        self.assertEqual(out.count("\n   - "), 3)
        self.assertNotIn("MaxConnections", out)
        self.assertNotIn("MaxUploads", out)

    def test_partial_configs(self) -> None:
        for old, new, key in (
                ("DiskCacheSize=512", "DiskCacheSize=-1", "DiskCacheSize"),
                ("DiskCacheSize=512", "DiskCacheSize=0", "DiskCacheSize"),
                ("DiskCacheSize=512", "DiskCacheSize=1025", "DiskCacheSize"),
                ("Session\\DiskCacheSize=512\n", "", "DiskCacheSize"),
                ("DiskIOReadMode=EnableOSCache", "DiskIOReadMode=DisableOSCache", "DiskIOReadMode"),
                ("DiskIOWriteMode=EnableOSCache", "DiskIOWriteMode=DisableOSCache", "DiskIOWriteMode"),
                ("Session\\CoalesceReadWrite=true\n", "", "CoalesceReadWrite"),
                ("DiskQueueSize=134217728", "DiskQueueSize=1048576", "DiskQueueSize"),
                ("Session\\DiskQueueSize=134217728\n", "", "DiskQueueSize")):
            out = applogin.qbittorrent_recommend(self.TUNED.replace(old, new), 8192, "hdd", 1000)
            self.assertEqual(out.count("\n   - "), 1, new)
            self.assertIn(f"Session\\{key}=", out)
        for size in ("1", "1024"):
            self.assertEqual(applogin.qbittorrent_recommend(
                self.TUNED.replace("DiskCacheSize=512", f"DiskCacheSize={size}")), "", size)
        # Only the unlimited ones are named.
        out = applogin.qbittorrent_recommend(self.TUNED.replace("MaxUploads=250", "MaxUploads=-1"), 8192, "hdd", 1000)
        self.assertIn("Session\\MaxUploads=60", out)
        self.assertNotIn("MaxUploadsPerTorrent", out)
        self.assertNotIn("MaxConnections", out)
        # The smallest accepted queue.
        self.assertEqual(applogin.qbittorrent_recommend(
            self.TUNED.replace("DiskQueueSize=134217728", "DiskQueueSize=16777216")), "")

    def test_command_only_reads(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "qBittorrent.conf"
            conf.write_text(self.OLD, encoding="utf-8")
            args = ["qbittorrent-recommend", str(conf), "--mem-mib", "8192", "--storage", "hdd", "--link-mbps", "1000"]
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(applogin.main(args), 0)
            self.assertEqual(out.getvalue(), applogin.qbittorrent_recommend(self.OLD) + "\n")
            self.assertEqual(conf.read_text(encoding="utf-8"), self.OLD)
            conf.write_text(self.TUNED, encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(applogin.main(args), 0)
            self.assertEqual(out.getvalue(), "")


class SabnzbdTest(unittest.TestCase):
    NEW = {"download_dir": "/home/seed/usenet/sabnzbd/incomplete",
           "complete_dir": "/home/seed/usenet/sabnzbd/complete",
           "dirscan_dir": "/home/seed/usenet/sabnzbd/import"}
    IMAGE = {"download_dir": "Downloads/incomplete", "complete_dir": "Downloads/complete", "dirscan_dir": ""}
    EARLIER = {"download_dir": "/home/seed/Downloads/incomplete",
               "complete_dir": "/home/seed/Downloads/complete/",
               "dirscan_dir": "/home/seed/Downloads/import"}

    def test_folders_from_both_defaults(self) -> None:
        for misc in (self.IMAGE, self.EARLIER):
            self.assertEqual(applogin.sabnzbd_folders(misc, "/home/seed/"), self.NEW)
        self.assertEqual(applogin.sabnzbd_folders({**self.IMAGE, "dirscan_dir": None}, "/home/seed"), self.NEW)
        self.assertEqual(applogin.sabnzbd_folders(self.NEW, "/home/seed"), {})

    def test_users_folders_are_kept(self) -> None:
        # Also another setting's old default, and another user's ~/Downloads.
        mine = {"download_dir": "/mnt/fast", "complete_dir": "/home/seed/Downloads/import",
                "dirscan_dir": "/home/other/Downloads/import"}
        self.assertEqual(applogin.sabnzbd_folders(mine, "/home/seed"), {})
        partly = {**self.EARLIER, "complete_dir": "/home/seed/Downloads"}
        self.assertEqual(applogin.sabnzbd_folders(partly, "/home/seed"),
                         {k: v for k, v in self.NEW.items() if k != "complete_dir"})

    def run_arr(self, misc: dict[str, str], queued: int) -> tuple[int, str]:
        """sabnzbd_arr against a stand-in SABnzbd API that has everything but
        the folders; changes misc, returns the exit code and stderr."""
        cats = [{"name": "sonarr", "order": 1}, {"name": "prowlarr", "order": 2}]

        def http(_method: str, url: str, *_: Any, **__: Any) -> tuple[int, Any]:
            q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(url).query))
            if q["mode"] == "queue":
                return 200, {"queue": {"noofslots_total": queued}}
            if q.get("section") == "categories":
                return 200, {"config": {"categories": cats}}
            if q["mode"] == "set_config":
                self.assertIn(q["keyword"], misc)
                misc[q["keyword"]] = q["value"]
            return 200, {"config": {"misc": {**misc, "host_whitelist": ["host", "sabnzbd"]}}}

        err = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            ini = Path(tmp) / "sabnzbd.ini"
            ini.write_text(f"api_key = {'x' * 32}\n[categories]\n[[sonarr]]\n[[prowlarr]]\n", encoding="utf-8")
            with mock.patch.object(applogin, "http", http), contextlib.redirect_stderr(err):
                return applogin.sabnzbd_arr("http://sab", ini, "/home/seed"), err.getvalue()

    def test_arr_moves_folders_once(self) -> None:
        for start in (self.IMAGE, self.EARLIER):
            misc = dict(start)
            self.assertEqual(self.run_arr(misc, 0), (0, ""))
            self.assertEqual(misc, self.NEW)
            self.assertEqual(self.run_arr(misc, 0), (3, ""))

    def test_arr_keeps_the_temporary_folder_while_queued(self) -> None:
        misc = dict(self.EARLIER)
        code, err = self.run_arr(misc, 2)
        self.assertEqual(code, 0)
        self.assertEqual(misc, {**self.NEW, "download_dir": self.EARLIER["download_dir"]})
        self.assertIn("download_dir stays '/home/seed/Downloads/incomplete' while downloads are queued", err)


class NzbgetTest(unittest.TestCase):
    # The lines that matter of linuxserver.io's default nzbget.conf.
    CONF = """# Root directory for all tasks.
MainDir=/config

# Destination directory for downloaded files.
DestDir=/downloads/completed
InterDir=/downloads/intermediate
NzbDir=${MainDir}/nzb
QueueDir=${MainDir}/queue
ControlPort=6789
# ControlUsername=commented
ControlUsername=nzbget
ControlPassword=some-default
AuthorizedIP=127.0.0.1

# Category name.
Category1.Name=Movies
Category1.DestDir=
Category2.Name=Series
Category3.Name=Music
Category4.Name=Software

# Next section
AppendCategoryDir=yes
"""

    def options(self, text: str) -> dict[str, str]:
        return dict(line.split("=", 1) for line in text.splitlines() if "=" in line and not line.startswith("#"))

    def test_defaults(self) -> None:
        out, changed = applogin.nzbget_setup(self.CONF, "/home/seed/")
        self.assertTrue(changed)
        opts = self.options(out)
        self.assertEqual((opts["ControlUsername"], opts["ControlPassword"]), ("", ""))
        self.assertEqual(opts["DestDir"], "/home/seed/usenet/nzbget/complete")
        self.assertEqual(opts["InterDir"], "/home/seed/usenet/nzbget/incomplete")
        self.assertEqual(opts["NzbDir"], "/home/seed/usenet/nzbget/import")
        self.assertEqual(opts["MainDir"], "/config")
        self.assertIn("Category4.Name=Software\n"
                      "Category5.Name=sonarr\nCategory5.DestDir=\nCategory5.Unpack=yes\n"
                      "Category5.Extensions=\nCategory5.Aliases=\n"
                      "Category6.Name=prowlarr\nCategory6.DestDir=\nCategory6.Unpack=yes\n"
                      "Category6.Extensions=\nCategory6.Aliases=\n\n# Next section\n", out)
        # Nothing else changed: every other line is there, in order.
        ours = ("DestDir=", "InterDir=", "NzbDir=", "ControlUsername=", "ControlPassword=", "Category5.", "Category6.")
        self.assertEqual([x for x in out.splitlines() if not x.startswith(ours)],
                         [x for x in self.CONF.splitlines() if not x.startswith(ours)])
        self.assertEqual(applogin.nzbget_setup(out, "/home/seed"), (out, False))  # idempotent

    def test_nzbgets_own_defaults(self) -> None:
        for dest, inter, nzb in (("${MainDir}/dst", "${MainDir}/inter", "/config/nzb/"),
                                 ("/config/dst/", "/config/inter", ""),
                                 ("", "/downloads/intermediate/", "${MainDir}/nzb")):
            conf = f"DestDir={dest}\nInterDir={inter}\nNzbDir={nzb}\n"
            opts = self.options(applogin.nzbget_setup(conf, "/home/seed")[0])
            self.assertEqual([opts[k] for k in ("DestDir", "InterDir", "NzbDir")],
                             [f"/home/seed/usenet/nzbget/{sub}" for sub in ("complete", "incomplete", "import")])

    def test_users_choices_are_kept(self) -> None:
        conf = (self.CONF.replace("DestDir=/downloads/completed", "DestDir=/home/seed/films")
                .replace("InterDir=/downloads/intermediate", "InterDir=")
                .replace("NzbDir=${MainDir}/nzb", "NzbDir=/home/seed/nzb"))
        opts = self.options(applogin.nzbget_setup(conf, "/home/seed")[0])
        self.assertEqual([opts[k] for k in ("DestDir", "InterDir", "NzbDir")],
                         ["/home/seed/films", "", "/home/seed/nzb"])
        self.assertEqual(opts["ControlPassword"], "")

    def test_categories_are_not_duplicated(self) -> None:
        conf = "Category1.Name=Sonarr\nCategory7.Name=Other\nCategory7.DestDir=/x\n"
        out = applogin.nzbget_setup(conf, "/home/seed")[0]
        self.assertTrue(out.startswith(conf + "Category8.Name=prowlarr\n"))
        self.assertNotIn("Name=sonarr", out)
        both = applogin.nzbget_setup("Category1.Name=PROWLARR\nCategory2.Name=sonarr\n", "/home/seed")[0]
        self.assertEqual(both.count(".Name="), 2)

    def test_missing_lines_are_added(self) -> None:
        # Without them NZBGet uses its built-in login and folders.
        out, changed = applogin.nzbget_setup("ControlPort=6789\n", "/home/seed")
        self.assertTrue(changed)
        opts = self.options(out)
        self.assertEqual((opts["ControlUsername"], opts["ControlPassword"]), ("", ""))
        self.assertEqual(opts["InterDir"], "/home/seed/usenet/nzbget/incomplete")
        self.assertEqual((opts["Category1.Name"], opts["Category2.Name"]), ("sonarr", "prowlarr"))

    # NZBGet's own values of the first-run options (AppendCategoryDir=yes is
    # already in CONF), and DirectRename, which a new install leaves alone.
    TUNING = "WriteBuffer=0\nArticleCache=0\nParBuffer=16\nDirectUnpack=no\nContinuePartial=yes\nDirectRename=no\n"

    def test_cache_size_by_ram(self) -> None:
        for mem, cache in ((0, 100), (2000, 100), (3799, 100), (3800, 250), (7800, 250),
                           (9799, 250), (9800, 500), (16000, 500), (65536, 500)):
            self.assertEqual(applogin.nzbget_cache_mb(mem), cache, mem)

    def test_first_run_tuning(self) -> None:
        for mem, cache in ((2000, "100"), (7800, "250"), (16000, "500")):
            out, changed = applogin.nzbget_setup(self.CONF + self.TUNING, "/home/seed", mem)
            self.assertTrue(changed)
            opts = self.options(out)
            self.assertEqual(
                [opts[k] for k in ("WriteBuffer", "ArticleCache", "ParBuffer",
                                   "DirectUnpack", "ContinuePartial", "AppendCategoryDir")],
                ["1024", cache, cache, "yes", "no", "no"],
            )
            self.assertEqual(opts["DirectRename"], "no")
            self.assertEqual(opts["ControlPassword"], "")
            self.assertEqual(applogin.nzbget_setup(out, "/home/seed", mem), (out, False))  # idempotent
        # Missing lines are added; DirectRename is not one of them.
        opts = self.options(applogin.nzbget_setup("ControlPort=6789\n", "/home/seed", 0)[0])
        self.assertEqual(
            (opts["WriteBuffer"], opts["ArticleCache"], opts["ParBuffer"],
             opts["DirectUnpack"], opts["ContinuePartial"], opts["AppendCategoryDir"]),
            ("1024", "100", "100", "yes", "no", "no"),
        )
        self.assertNotIn("DirectRename", opts)

    def test_tuning_only_on_a_new_install(self) -> None:
        out = applogin.nzbget_setup(self.CONF + self.TUNING, "/home/seed")[0]
        self.assertTrue(out.endswith(self.TUNING))
        self.assertEqual(self.options(out)["AppendCategoryDir"], "yes")
        missing = self.options(applogin.nzbget_setup(self.CONF, "/home/seed")[0])
        for name in ("WriteBuffer", "ArticleCache", "ParBuffer", "DirectUnpack", "ContinuePartial"):
            self.assertNotIn(name, missing)
        self.assertEqual(missing["AppendCategoryDir"], "yes")

    def test_first_run_command(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "nzbget.conf"
            conf.write_text(self.CONF, encoding="utf-8")
            args = ["nzbget-setup", str(conf), "/home/seed", "--first", "4000"]
            self.assertEqual(applogin.main([*args, "--check"]), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"), self.CONF)
            self.assertEqual(applogin.main(args), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"),
                             applogin.nzbget_setup(self.CONF, "/home/seed", 4000)[0])
            self.assertEqual(applogin.main([*args, "--check"]), 3)
            self.assertEqual(applogin.main(args), 3)
            for bad in (["--first"], ["--first", "-1"], ["--first", "4G"], ["--first", ""],
                        ["--check", "--first", "4000"]):
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(applogin.main(["nzbget-setup", str(conf), "/home/seed", *bad]), 2, bad)

    def test_command(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "nzbget.conf"
            conf.write_text(self.CONF, encoding="utf-8")
            conf.chmod(0o640)
            args = ["nzbget-setup", str(conf), "/home/seed"]
            self.assertEqual(applogin.main([*args, "--check"]), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"), self.CONF)
            self.assertEqual(applogin.main(args), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"), applogin.nzbget_setup(self.CONF, "/home/seed")[0])
            self.assertEqual(conf.stat().st_mode & 0o777, 0o640)
            self.assertEqual(applogin.main([*args, "--check"]), 3)
            self.assertEqual(applogin.main(args), 3)


class NzbgetExtensionsTest(unittest.TestCase):
    GOOD = "https://github.com/nzbgetcom/Extension-{0}/releases/download/v1.0/{0}-1.0-dist.zip"

    def test_enable(self) -> None:
        names = ["Completion", "ExtendedUnpacker"]
        out, changed = applogin.nzbget_enable_extensions("A=1\nExtensions=\nB=2\n", names)
        self.assertEqual((out, changed), ("A=1\nExtensions=Completion, ExtendedUnpacker\nB=2\n", True))
        self.assertEqual(applogin.nzbget_enable_extensions(out, names), (out, False))  # idempotent
        # Already enabled ones stay, in any case and with either separator.
        out = applogin.nzbget_enable_extensions("Extensions=Foo;completion\n", names)[0]
        self.assertEqual(out, "Extensions=Foo, completion, ExtendedUnpacker\n")
        out = applogin.nzbget_enable_extensions("extensions=Foo\nCategory1.Extensions=Bar\n", names)[0]
        self.assertEqual(out, "Extensions=Foo, Completion, ExtendedUnpacker\nCategory1.Extensions=Bar\n")
        # The last line of an option counts.
        out = applogin.nzbget_enable_extensions("Extensions=Old\nX=1\nExtensions=Foo\n", ["Completion"])[0]
        self.assertEqual(out, "Extensions=Foo, Completion\nX=1\n")
        out = applogin.nzbget_enable_extensions("# Extensions=Foo\nX=1\n", ["Completion"])[0]
        self.assertEqual(out, "# Extensions=Foo\nX=1\nExtensions=Completion\n")

    def test_option_defaults_are_added(self) -> None:
        defaults = {"ExtendedUnpacker": [("UnrarCmd", ""), ("WaitTime", "0"), ("DeleteLeftover", "yes")]}
        conf = "Extensions=ExtendedUnpacker\nextendedunpacker:waittime=5\n"
        out, changed = applogin.nzbget_enable_extensions(conf, ["ExtendedUnpacker"], defaults)
        self.assertTrue(changed)
        self.assertEqual(out, conf + "ExtendedUnpacker:UnrarCmd=\nExtendedUnpacker:DeleteLeftover=yes\n")
        self.assertEqual(applogin.nzbget_enable_extensions(out, ["ExtendedUnpacker"], defaults), (out, False))

    def manifest(self, root: Path, name: str, options: list[dict[str, Any]]) -> Path:
        path = root / "scripts" / name / "manifest.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"name": name, "options": options}), encoding="utf-8")
        return path

    def test_option_defaults_from_the_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = self.manifest(Path(tmp), "X", [{"name": "A", "value": 4.0}, {"name": "B", "value": 0.5},
                                                  {"name": "C", "value": "e -aos"}, {"name": "D", "value": ""}])
            self.assertEqual(applogin.nzbget_option_defaults(path),
                             [("A", "4"), ("B", "0.5"), ("C", "e -aos"), ("D", "")])
            for bad in ([{"name": "A", "value": "1\nControlPassword=x"}], [{"name": "A=1", "value": ""}],
                        [{"name": "A"}], [{"name": "A", "value": None}]):
                path.write_text(json.dumps({"options": bad}), encoding="utf-8")
                with self.assertRaises(SystemExit):
                    applogin.nzbget_option_defaults(path)
            with self.assertRaises(SystemExit):
                applogin.nzbget_option_defaults(path.parent / "missing.json")

    def test_enable_command(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "nzbget.conf"
            conf.write_text("Extensions=\n", encoding="utf-8")
            args = ["nzbget-enable-extensions", str(conf), "Completion"]
            with self.assertRaises(SystemExit):  # no manifest: nothing written
                applogin.main(args)
            self.assertEqual(conf.read_text(encoding="utf-8"), "Extensions=\n")
            self.manifest(Path(tmp), "Completion", [{"name": "AgeLimit", "value": 4}])
            self.assertEqual(applogin.main(args), 0)
            self.assertEqual(conf.read_text(encoding="utf-8"), "Extensions=Completion\nCompletion:AgeLimit=4\n")
            self.assertEqual(applogin.main(args), 3)
            for bad in (["../x"], [".x"], []):
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(applogin.main(["nzbget-enable-extensions", str(conf), *bad]), 2, bad)

    def test_download_url_check(self) -> None:
        self.assertTrue(applogin.nzbget_extension_url_ok(self.GOOD.format("Completion")))
        for bad in ("http://github.com/nzbgetcom/x/y.zip", "https://github.com/other/x/y.zip",
                    "https://github.com.evil.example/nzbgetcom/x.zip", "https://github.com/nzbgetcom/../other/y.zip",
                    "https://github.com/nzbgetcom/%2e%2e/other/y.zip", "https://github.com/nzbgetcom/x/y.zip?u=1",
                    "https://github.com/nzbgetcom/", ""):
            self.assertFalse(applogin.nzbget_extension_url_ok(bad), bad)

    def install(self, catalog: Any, names: list[str], failing: tuple[str, ...] = ()) -> tuple[int, str, str, list[Any]]:
        """nzbget-extensions-install against a stand-in for the catalog and
        NZBGet's JSON-RPC: (exit code, stdout, stderr, RPC calls)."""
        import http.server
        import threading
        calls: list[Any] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def answer(self, code: int, doc: Any) -> None:
                self.send_response(code)
                self.end_headers()
                self.wfile.write(json.dumps(doc).encode())

            def do_GET(self) -> None:  # noqa: N802 (http.server's name)
                if self.path == "/extensions.json" and catalog is not None:
                    self.answer(200, catalog)
                else:
                    self.answer(404, {})

            def do_POST(self) -> None:  # noqa: N802 (http.server's name)
                call = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                calls.append((self.path, call["method"], call["params"]))
                if call["method"] == "downloadextension" and call["params"][1] in failing:
                    self.answer(200, {"version": "1.1", "error": {"code": 3, "message": "Failed to read URL"}})
                else:
                    self.answer(200, {"version": "1.1", "result": True})

            def log_message(self, *args: object) -> None:
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        out, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    code = applogin.main(["nzbget-extensions-install", base, "--catalog",
                                          f"{base}/extensions.json", *names])
                except SystemExit as exc:
                    code = 1
                    print(exc, file=sys.stderr)
        finally:
            srv.shutdown()
            srv.server_close()
        return code, out.getvalue(), err.getvalue(), calls

    def catalog(self, *names: str) -> list[dict[str, str]]:
        return [{"name": name, "url": self.GOOD.format(name)} for name in names]

    def test_install(self) -> None:
        names = ["Completion", "ExtendedUnpacker"]
        code, out, err, calls = self.install(self.catalog("Other", *names), names)
        self.assertEqual((code, out, err), (0, "Completion\nExtendedUnpacker\n", ""))
        self.assertEqual(calls, [("/jsonrpc", "downloadextension", [self.GOOD.format(n), n]) for n in names]
                         + [("/jsonrpc", "loadextensions", [True])])

    def test_install_refuses_other_hosts(self) -> None:
        catalog = [{"name": "Completion", "url": "https://evil.example/nzbgetcom/x.zip"},
                   {"name": "ExtendedUnpacker", "url": "https://github.com/someone/x/releases/x.zip"}]
        code, out, err, calls = self.install(catalog, ["Completion", "ExtendedUnpacker"])
        self.assertEqual((code, out, calls), (1, "", []))
        self.assertEqual(err.count("refused the download URL"), 2)

    def test_install_partial(self) -> None:
        names = ["Completion", "ExtendedUnpacker", "Gone"]
        code, out, err, calls = self.install(self.catalog(*names[:2]), names, failing=("Completion",))
        self.assertEqual((code, out), (1, "ExtendedUnpacker\n"))
        self.assertIn("could not install Completion", err)
        self.assertIn("Failed to read URL", err)
        self.assertIn("Gone is not in the extension catalog", err)
        self.assertEqual([c[1] for c in calls], ["downloadextension", "downloadextension", "loadextensions"])

    def test_install_without_a_catalog(self) -> None:
        for catalog in (None, {"not": "a list"}):
            code, out, err, calls = self.install(catalog, ["Completion"])
            self.assertEqual((code, out, calls), (1, "", []))
            self.assertIn("extension catalog", err)
        with self.assertRaises(SystemExit):  # nothing listens there
            applogin.nzbget_catalog("http://127.0.0.1:1/extensions.json")


class OtherAppsTest(unittest.TestCase):
    def test_syncthing_setup(self) -> None:
        xml = '<configuration version="51"><gui enabled="true"><address>0.0.0.0:8384</address>' \
              '<user>old</user><password>$2a$x</password><insecureAdminAccess>false</insecureAdminAccess></gui>' \
              '<defaults><folder id="" path="~" type="sendreceive" rescanIntervalS="3600"/></defaults></configuration>'
        later, changed = applogin.syncthing_setup(xml, "/home/seed")
        self.assertTrue(changed)
        self.assertNotIn("<user>", later)
        self.assertNotIn("<password>", later)
        self.assertIn("<insecureAdminAccess>false</insecureAdminAccess>", later)  # the user's
        self.assertIn('path="~"', later)
        self.assertEqual(applogin.syncthing_setup(later, "/home/seed"), (later, False))
        out, changed = applogin.syncthing_setup(xml, "/home/seed", first=True)
        self.assertTrue(changed)
        self.assertNotIn("<user>", out)
        self.assertIn("<insecureAdminAccess>true</insecureAdminAccess>", out)
        self.assertIn('path="/home/seed/sync"', out)
        self.assertIn('rescanIntervalS="3600"', out)
        self.assertEqual(applogin.syncthing_setup(out, "/home/seed", first=True), (out, False))  # idempotent
        bare = applogin.syncthing_setup('<configuration><gui/></configuration>', "/home/seed/", first=True)[0]
        self.assertIn("<insecureAdminAccess>true</insecureAdminAccess>", bare)
        with self.assertRaises(SystemExit):
            applogin.syncthing_setup("<configuration/>", "/home/seed")

    def test_syncthing_folders_under(self) -> None:
        xml = (
            '<configuration>'
            '<folder id="nzb-1" label="NZB Import" path="/home/seed/Downloads/import/"/>'
            '<folder id="dl-root" label="" path="/home/seed/Downloads"/>'
            '<folder id="other-1" label="Other" path="/home/seed/Downloads2/import"/>'
            '<folder id="sync-1" label="Sync" path="/home/seed/sync"/>'
            '<folder id="rel-1" label="Rel" path="~/Downloads/import"/>'
            '</configuration>'
        )
        self.assertEqual(
            applogin.syncthing_folders_under(xml, "/home/seed/Downloads"),
            [("NZB Import", "/home/seed/Downloads/import"), ("dl-root", "/home/seed/Downloads")],
        )
        self.assertEqual(applogin.syncthing_folders_under(xml, "/home/seed/usenet"), [])
        self.assertEqual(applogin.syncthing_folders_under("<broken", "/home/seed/Downloads"), [])
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "config.xml"
            conf.write_text(xml, encoding="utf-8")
            self.assertEqual(applogin.main(["syncthing-folders", str(conf), "/home/seed/Downloads"]), 0)
            self.assertEqual(applogin.main(["syncthing-folders", str(conf), "/home/seed/usenet"]), 3)
            self.assertEqual(applogin.main(["syncthing-folders", str(Path(tmp) / "missing.xml"), "/home/seed/Downloads"]), 3)

    def test_sftpgo_loaddata_and_login(self) -> None:
        """loaddata JSON + CSRF login check against a stand-in SFTPGo WebClient."""
        import http.server
        import threading
        doc = json.loads(applogin.sftpgo_loaddata("seed", "p w&%"))
        self.assertEqual(doc["users"][0]["username"], "seed")
        self.assertEqual(doc["users"][0]["password"], "p w&%")
        self.assertEqual(doc["users"][0]["home_dir"], "/srv/home")
        self.assertEqual(doc["admins"][0]["username"], "seed")
        self.assertGreaterEqual(len(doc["admins"][0]["password"]), 40)
        # Authelia owns auth and 2FA: SFTPGo's own are hidden (and its TOTP
        # switched off first, or it rejects mfa-disabled).
        filters = doc["users"][0]["filters"]
        self.assertEqual(filters["totp_config"], {"enabled": False})
        self.assertEqual(filters["web_client"], [
            "mfa-disabled", "password-change-disabled", "password-reset-disabled",
            "publickey-change-disabled", "tls-cert-change-disabled", "api-key-auth-change-disabled",
        ])
        # OpenID Connect sign-in: no password given = a random, unknown one.
        a = json.loads(applogin.sftpgo_loaddata("seed"))["users"][0]["password"]
        b = json.loads(applogin.sftpgo_loaddata("seed"))["users"][0]["password"]
        self.assertGreaterEqual(len(a), 40)
        self.assertNotEqual(a, b)

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802 (http.server's name)
                if self.path == "/sftpgo/web/client/login":
                    self.send_response(200)
                    self.send_header("Set-Cookie", "jwt=csrf-cookie-1; Path=/sftpgo/web/client")
                    self.end_headers()
                    self.wfile.write(b'<form><input type="hidden" name="_form_token" value="tok123"></form>')
                else:
                    self.send_response(404)
                    self.end_headers()

            def do_POST(self) -> None:  # noqa: N802 (http.server's name)
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode("utf-8")
                form = urllib.parse.parse_qs(body)
                ok = (
                    self.path == "/sftpgo/web/client/login"
                    and "jwt=csrf-cookie-1" in (self.headers.get("Cookie") or "")
                    and form.get("_form_token") == ["tok123"]
                    and form.get("username") == ["seed"]
                    and form.get("password") == ["p w&%"]
                )
                if ok:
                    self.send_response(302)
                    self.send_header("Location", "/sftpgo/web/client/files")
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"invalid credentials")

            def log_message(self, *args: object) -> None:
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{srv.server_address[1]}/sftpgo"
        try:
            self.assertEqual(applogin.sftpgo_login(base, "seed", "p w&%"), 0)
            self.assertEqual(applogin.sftpgo_login(base, "seed", "wrong"), 1)
        finally:
            srv.shutdown()
            srv.server_close()

if __name__ == "__main__":
    unittest.main()
