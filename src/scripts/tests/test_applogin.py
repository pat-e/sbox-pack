"""Unit tests for scripts/lib/applogin.py (the file edits behind sbox_app_login).

The login itself is tested with the real images in test-applogin.sh."""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import re
import unittest
import urllib.parse
from pathlib import Path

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
                "Session\\MaxConnections=500\n\n[Network]\nCookies=@Invalid()\n\n[WebUI]\nPort=10767\n")
        out = applogin.qbittorrent_seeding(conf)
        self.assertIn("Session\\QueueingSystemEnabled=false\n", out)
        self.assertIn("Session\\MaxConnections=-1\n", out)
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
