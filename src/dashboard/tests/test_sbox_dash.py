"""Unit tests for dashboard/sbox_dash.py (python3 -m unittest discover -s dashboard/tests)."""

from __future__ import annotations

import base64
import hashlib
import http.client
import http.server
import importlib.util
import json
import re
import threading
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
DASH = HERE.parent
spec = importlib.util.spec_from_file_location("sbox_dash", DASH / "sbox_dash.py")
assert spec is not None and spec.loader is not None
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)
SAMPLE = DASH / "sample-data"


class FormulaTest(unittest.TestCase):
    def test_load_levels(self) -> None:
        self.assertEqual(dash.load_status(3.0, 4), {"percent": 75.0, "level": "green"})
        self.assertEqual(dash.load_status(3.2, 4)["level"], "yellow")
        self.assertEqual(dash.load_status(3.7, 4)["level"], "red")
        self.assertEqual(dash.load_status(1.0, 0)["percent"], 100.0)  # no division by zero

    def test_meminfo_used_is_total_minus_available(self) -> None:
        m = dash.parse_meminfo("MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 400 kB\n")
        self.assertEqual(m, {"total": 1024000, "available": 409600, "used": 614400, "used_pct": 60.0})

    def test_cpu_and_iowait_delta(self) -> None:
        a = dash.parse_cpu_times("cpu  100 0 100 700 100 0 0 0 0 0\ncpu0 1 1 1 1 1 1 1 1 0 0\n")
        b = dash.parse_cpu_times("cpu  150 0 150 850 150 0 0 0 0 0\n")
        self.assertEqual(a, (200, 100, 1000))
        self.assertIsNone(dash.cpu_percentages(None, a))
        # Delta: active=100, iowait=50, idle=150, total=300 -> CPU 33.3 %, IOWait 16.7 %.
        self.assertEqual(dash.cpu_percentages(a, b), (33.3, 16.7))
        self.assertIsNone(dash.cpu_percentages(b, b))

    def test_iec_units(self) -> None:
        self.assertEqual(dash.iec(0), "0 B")
        self.assertEqual(dash.iec(1536), "1.5 KiB")
        self.assertEqual(dash.iec(23_900_000_000_000), "21.7 TiB")
        self.assertEqual(dash.iec(None), "?")

    def test_fastfetch_lines(self) -> None:
        text = "OS: Debian GNU/Linux 13 (trixie) x86_64\nLocal IP (eth0): 192.0.2.10/24\nno colon here\nEmpty: \n"
        self.assertEqual(dash.parse_fastfetch(text),
                         [["OS", "Debian GNU/Linux 13 (trixie) x86_64"], ["Local IP (eth0)", "192.0.2.10/24"]])

    def test_ipv6_row(self) -> None:
        ip_json = [{"ifname": "eth0", "addr_info": [
            {"family": "inet6", "local": "2001:db8::10", "prefixlen": 64, "scope": "global", "dynamic": True},
            {"family": "inet6", "local": "2001:db8::99", "prefixlen": 64, "scope": "global", "temporary": True},
            {"family": "inet6", "local": "2001:db8::98", "prefixlen": 64, "scope": "global", "deprecated": True},
            {"family": "inet6", "local": "2001:db8::97", "prefixlen": 64, "scope": "global", "tentative": True},
            {"family": "inet6", "local": "fe80::1", "prefixlen": 64, "scope": "global"},
            {"family": "inet6", "local": "fe80::2", "prefixlen": 64, "scope": "link"},
            {"family": "inet6", "local": "::1", "prefixlen": 128, "scope": "host"},
            {"family": "inet", "local": "192.0.2.10", "prefixlen": 24, "scope": "global"},
            {}]}]
        self.assertEqual(dash.global_ipv6(ip_json), ["2001:db8::10/64"])
        self.assertEqual(dash.global_ipv6("junk"), [])
        rows = [["OS", "Debian"], ["Local IP (eth0)", "192.0.2.10/24"], ["Swap", "0 B"]]
        asked: list[str] = []
        def ipv6(iface: str) -> list[str]:
            asked.append(iface)
            return ["2001:db8::10/64"]
        self.assertEqual(dash.with_ipv6(rows, ipv6),
                         [["OS", "Debian"], ["Local IP (eth0)", "192.0.2.10/24"],
                          ["Local IPv6 (eth0)", "2001:db8::10/64"], ["Swap", "0 B"]])
        self.assertEqual(asked, ["eth0"])
        # No IPv6 address, no row; no (or an odd) interface name, no lookup.
        self.assertEqual(dash.with_ipv6(rows, lambda _: []), rows)
        odd = [["Local IP (eth0 x)", "192.0.2.10/24"]]
        self.assertEqual(dash.with_ipv6(odd, ipv6), odd)
        self.assertEqual(asked, ["eth0"])

    def test_default_interface_and_cpus(self) -> None:
        route = (SAMPLE / "proc" / "net" / "route").read_text()
        self.assertEqual(dash.default_interface(route), "eth0")
        self.assertIsNone(dash.default_interface(route.splitlines()[0] + "\n"))
        # A port without DHCP: dhcpcd's fallback default route comes first in
        # the table but has the higher metric, so it is not the one in use.
        two = (route.splitlines()[0] + "\n"
               "eth1\t00000000\t00000000\t0001\t0\t0\t1001005\t00000000\t0\t0\t0\n"
               "eth0\t00000000\t010200C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n")
        self.assertEqual(dash.default_interface(two), "eth0")
        self.assertEqual(dash.ncpu_from_stat((SAMPLE / "proc" / "stat").read_text()), 4)


class FaviconTest(unittest.TestCase):
    def test_favicon_is_docs_icon(self) -> None:
        """The page's favicon is docs/icon.svg as a data: URI (the CSP allows
        img-src data:; no extra request). The repo's docs/ sits next to src/."""
        icon = DASH.parent.parent / "docs" / "icon.svg"
        if not icon.exists():
            self.skipTest("no docs/icon.svg (not a repository checkout)")
        page = (DASH / "static" / "index.html").read_text()
        match = re.search(r'<link rel="icon" type="image/svg\+xml" href="data:image/svg\+xml;base64,([A-Za-z0-9+/=]+)">', page)
        self.assertIsNotNone(match, "no favicon link in index.html")
        assert match is not None
        self.assertEqual(base64.b64decode(match.group(1)).decode(), icon.read_text(),
                         "index.html's favicon differs from docs/icon.svg: embed it again")
        # Browsers drop an SVG that is not well-formed XML ("--" in a comment).
        import xml.dom.minidom
        xml.dom.minidom.parseString(icon.read_text())

    def test_login_form_uses_the_same_logo(self) -> None:
        """The login form (login/index.html) shows the favicon as its logo
        and as its own favicon; nginx's CSP for it allows img-src data:."""
        page = (DASH / "static" / "index.html").read_text()
        login = (DASH / "login" / "index.html").read_text()
        uri = re.search(r'<link rel="icon" type="image/svg\+xml" href="(data:[^"]+)">', page)
        assert uri is not None
        self.assertIn(uri.group(0), login, "login/index.html's favicon differs from index.html's")
        self.assertIn(f'<img src="{uri.group(1)}"', login, "login/index.html's logo is not the favicon")
        # No inline script or style: the CSP in nginx/apps/panel-login.conf
        # allows only files from the site.
        self.assertNotRegex(login, r"<script>|<style|\sstyle=|\son[a-z]+=")


class VnstatTest(unittest.TestCase):
    def test_real_vnstat_json(self) -> None:
        docs = {m: (SAMPLE / "vnstat" / f"{m}.json").read_text() for m in ("h", "d", "m", "t")}
        v = dash.parse_vnstat(docs)
        self.assertEqual(v["today"]["rx"], 151993)
        self.assertEqual(v["all_time"], {"rx": 151993, "tx": 8091})
        self.assertEqual(v["this_month"]["label"], "2026-11")
        self.assertTrue(v["this_hour"]["label"].startswith("2026-11-30 "))
        self.assertEqual(len(v["top_days"]), 1)

    def test_tables_sorted_and_limited(self) -> None:
        days = [{"date": {"year": 2026, "month": 11, "day": d}, "timestamp": 1000 + d, "rx": d * 10, "tx": 1}
                for d in range(1, 21)]
        doc = json.dumps({"jsonversion": "2", "interfaces": [{"traffic": {"day": list(reversed(days)),
                                                                           "top": days, "total": {"rx": 1, "tx": 2}}}]})
        v = dash.parse_vnstat({"d": doc})
        self.assertEqual([r["label"][-2:] for r in v["last_days"]], [f"{d:02d}" for d in range(11, 21)])
        self.assertEqual(v["top_days"][0]["rx"], 200)
        self.assertEqual(len(v["top_days"]), 5)

    def test_fresh_vnstat_is_collecting(self) -> None:
        # What a new vnStat database returns: the interface, a zero total, no rows.
        fresh = json.dumps({"jsonversion": "2", "interfaces": [{"name": "eth0", "traffic": {
            "total": {"rx": 0, "tx": 0}, "fiveminute": [], "hour": [], "day": [], "month": [], "year": [], "top": []}}]})

        class Fresh(dash.SampleAdapter):
            def vnstat(self, iface: str, mode: str) -> str:
                return fresh

        config = dash.load_config(DASH / "config.example.toml")
        d = dash.Dashboard(config, Fresh(SAMPLE, config.get("paths", {})), (DASH / "static" / "index.html").read_text())
        n = d.network()
        self.assertTrue(n["available"] and n["collecting"])
        self.assertEqual(d.vn_cache[2], dash.VNSTAT_EMPTY_CACHE_SECONDS)  # asks again soon
        real = dash.Dashboard(config, dash.SampleAdapter(SAMPLE, config.get("paths", {})),
                              (DASH / "static" / "index.html").read_text())
        self.assertNotIn("collecting", real.network())
        self.assertEqual(real.vn_cache[2], dash.VNSTAT_CACHE_SECONDS)

    def test_wrong_version(self) -> None:
        with self.assertRaises(ValueError):
            dash.parse_vnstat({"d": json.dumps({"jsonversion": "1", "interfaces": []})})


class SecurityTest(unittest.TestCase):
    WL = {"vsftpd.service": ["start", "stop"], "nginx.service": ["reload", "restart"]}

    def test_whitelist(self) -> None:
        self.assertEqual(dash.validate_action({"unit": "vsftpd.service", "action": "start"}, self.WL),
                         ("vsftpd.service", "start"))
        for body in ({"unit": "ssh.service", "action": "stop"},           # not listed
                     {"unit": "nginx.service", "action": "stop"},         # action not allowed for it
                     {"unit": "vsftpd.service", "action": "start", "x": 1},
                     {"unit": "vsftpd.service; rm -rf /", "action": "start"},
                     {"unit": "VSFTPD.service", "action": "start"},       # exact match only
                     {"unit": ["vsftpd.service"], "action": "start"},
                     ["vsftpd.service", "start"]):
            self.assertIsInstance(dash.validate_action(body, self.WL), str, body)

    def test_container_whitelist(self) -> None:
        cw = {"sonarr": ["start", "stop", "restart"], "prowlarr": ["restart"]}
        self.assertEqual(dash.validate_container_action({"container": "sonarr", "action": "stop"}, cw), ("sonarr", "stop"))
        for body in ({"container": "docker", "action": "stop"},         # not listed
                     {"container": "prowlarr", "action": "stop"},       # action not allowed for it
                     {"container": "sonarr", "action": "kill"},         # never a container action
                     {"container": "sonarr", "action": "stop", "x": 1},
                     {"container": "sonarr; rm -rf /", "action": "stop"},
                     {"container": "Sonarr", "action": "stop"},
                     {"unit": "sonarr", "action": "stop"},
                     ["sonarr", "stop"]):
            self.assertIsInstance(dash.validate_container_action(body, cw), str, body)
        self.assertIsInstance(dash.validate_container_action({"container": "x", "action": "kill"}, {"x": ["kill"]}), str)

    def test_container_config(self) -> None:
        config = dash.load_config(DASH / "config.example.toml")
        config["containers"] = [*config["containers"], {"name": "bad name", "actions": ["stop"]},
                                {"name": "evil", "actions": ["kill"]}]
        d = dash.Dashboard(config, dash.SampleAdapter(SAMPLE, config.get("paths", {})), (DASH / "static" / "index.html").read_text())
        self.assertEqual(sorted(d.containers), ["prowlarr", "rtorrent", "sabnzbd", "sonarr"])

    def test_csrf(self) -> None:
        ok = {"X-Sbox-Dash": "1", "Host": "sbox.example.com", "Origin": "https://sbox.example.com"}
        hosts = ["sbox.example.com"]
        self.assertIsNone(dash.check_post_headers(ok, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"X-Sbox-Dash": "0"}, hosts))
        self.assertIsNotNone(dash.check_post_headers({k: v for k, v in ok.items() if k != "X-Sbox-Dash"}, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Origin": "https://evil.example"}, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Origin": "http://sbox.example.com"}, hosts))
        self.assertIsNotNone(dash.check_post_headers({k: v for k, v in ok.items() if k != "Origin"}, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Host": "evil.example", "Origin": "https://evil.example"},
                                                     hosts))

    def test_csp_hashes_match_the_page(self) -> None:
        page = (DASH / "static" / "index.html").read_text()
        _, csp = dash.build_page(page)
        script = re.search(r"<script>(.*?)</script>", page, re.S)
        assert script is not None
        digest = base64.b64encode(hashlib.sha256(script.group(1).encode()).digest()).decode()
        self.assertIn(f"script-src 'sha256-{digest}'", csp)
        self.assertNotIn("unsafe-inline", csp)
        self.assertIn("default-src 'none'", csp)

    def test_links(self) -> None:
        good = {"label": "Sonarr", "path": "/sonarr/", "container": "sonarr"}
        self.assertEqual(dash.parse_links([good, {"label": "Speed", "path": "/speedtest/"}]),
                         [good, {"label": "Speed", "path": "/speedtest/", "container": ""}])
        for bad in ({"label": "x", "path": "https://evil.example/"},   # a URL, not a path
                    {"label": "x", "path": "//evil.example/"},          # protocol-relative
                    {"label": "x", "path": "javascript:alert(1)"},
                    {"label": "x", "path": "/a b/"},
                    {"label": "x", "path": "/a/\"onmouseover=1"},
                    {"label": "", "path": "/sonarr/"},
                    {"label": "x" * 41, "path": "/sonarr/"},
                    {"label": "x", "path": "/sonarr/", "container": "a;b"},
                    "not a table"):
            self.assertEqual(dash.parse_links([bad]), [], bad)
        self.assertEqual(dash.parse_links("nope"), [])

    def test_docker_stale(self) -> None:
        fresh = dash.docker_view({"generated_ts": 1000, "containers": [{"name": "a", "state": "running"}]}, 1030)
        self.assertEqual((fresh["age"], fresh["stale"]), (30, False))
        self.assertTrue(dash.docker_view({"generated_ts": 1000, "containers": []}, 1121)["stale"])
        self.assertTrue(dash.docker_view(None, 1000)["stale"])
        self.assertTrue(dash.docker_view({"containers": []}, 1000)["stale"])

    def test_alert_view(self) -> None:
        store = json.loads((SAMPLE / "alerts.json").read_text())
        view = dash.visible_alerts(store, {})
        self.assertEqual([a["severity"] for a in view], ["critical", "warning"])  # resolved one left out
        acked = dash.visible_alerts(store, {"smartd:/dev/sdc:CurrentPendingSector": "2099-01-01T00:00:00+00:00"})
        self.assertEqual([a["acked"] for a in acked], [False, True])  # acked ones sink to the end
        # An event (smartd, mdadm) seen again after its ack is open again.
        again = dash.visible_alerts(store, {"smartd:/dev/sdc:CurrentPendingSector": "2000-01-01T00:00:00+00:00"})
        self.assertEqual([a["acked"] for a in again], [False, False])


class HttpTest(unittest.TestCase):
    """The real handler with the sample adapter on an ephemeral port."""

    @classmethod
    def setUpClass(cls) -> None:
        config = dash.load_config(DASH / "config.example.toml")
        cls.adapter = dash.SampleAdapter(SAMPLE, config.get("paths", {}))
        cls.dash = dash.Dashboard(config, cls.adapter, (DASH / "static" / "index.html").read_text())
        dash.Handler.dash = cls.dash
        cls.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), dash.Handler)
        cls.port = cls.httpd.server_address[1]
        cls.dash.allowed_hosts.append(f"127.0.0.1:{cls.port}")
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def req(self, method: str, path: str, body: object = None, headers: dict[str, str] | None = None
            ) -> tuple[int, dict[str, str], bytes]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        data = None if body is None else json.dumps(body).encode()
        h = {"Content-Type": "application/json"} if data is not None else {}
        conn.request(method, path, body=data, headers=h | (headers or {}))
        r = conn.getresponse()
        out = (r.status, {k.lower(): v for k, v in r.getheaders()}, r.read())
        conn.close()
        return out

    def post_ok_headers(self) -> dict[str, str]:
        return {"X-Sbox-Dash": "1", "Origin": f"http://127.0.0.1:{self.port}"}

    def test_page_and_headers(self) -> None:
        code, headers, _ = self.req("GET", "/panel")
        self.assertEqual((code, headers["location"]), (301, "/panel/"))
        code, headers, body = self.req("GET", "/panel/")
        self.assertEqual(code, 200)
        self.assertIn(b"<title>sbox dashboard</title>", body)
        self.assertEqual(headers["cache-control"], "no-store")
        self.assertIn("frame-ancestors 'none'", headers["content-security-policy"])
        self.assertEqual(self.req("GET", "/other")[0], 404)

    def test_overview(self) -> None:
        code, _, body = self.req("GET", "/panel/api/overview")
        o = json.loads(body)
        self.assertEqual(code, 200)
        self.assertEqual(o["cpus"], 4)
        self.assertEqual(o["sysinfo"][0], ["OS", "Debian GNU/Linux 13 (trixie) x86_64"])
        self.assertEqual(o["sysinfo"][-1], ["Local IPv6 (eth0)", "2001:db8:5301:125::10/64"])
        self.assertEqual(o["memory"]["used_pct"], 37.5)
        self.assertEqual(o["disk_alerts"], {"warning": "10%", "critical": "5%"})
        self.assertEqual(o["disks"][0]["level"], "ok")
        self.assertEqual(len(o["services"]), 5)
        self.assertFalse(o["docker"]["stale"])
        self.assertEqual([link["path"] for link in o["links"]],
                         ["/speedtest/", "/prowlarr/", "/rutorrent/", "/sabnzbd/", "/sonarr/"])

    def test_action_rules(self) -> None:
        good = {"unit": "vsftpd.service", "action": "start"}
        self.assertEqual(self.req("POST", "/panel/api/action", good)[0], 403)  # no header, no origin
        self.assertEqual(self.req("POST", "/panel/api/action", good, {"X-Sbox-Dash": "1",
                                                                      "Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.req("POST", "/panel/api/action", {"unit": "nginx.service", "action": "stop"},
                                  self.post_ok_headers())[0], 403)
        self.assertEqual(self.req("GET", "/panel/api/action")[0], 404)
        self.assertEqual(self.req("PUT", "/panel/api/action", good, self.post_ok_headers())[0], 405)
        before = len(self.adapter.actions)
        code, _, body = self.req("POST", "/panel/api/action", good, self.post_ok_headers())
        self.assertEqual((code, json.loads(body)["ok"]), (200, True))
        self.assertEqual(self.adapter.actions[before:], [("vsftpd.service", "start")])

    def test_container_action(self) -> None:
        h = self.post_ok_headers()
        self.assertEqual(self.req("POST", "/panel/api/container", {"container": "sonarr", "action": "stop"})[0], 403)
        self.assertEqual(self.req("POST", "/panel/api/container", {"container": "qbittorrent", "action": "stop"}, h)[0], 403)
        self.assertEqual(self.req("POST", "/panel/api/container", {"unit": "nginx.service", "action": "stop"}, h)[0], 403)
        before = len(self.adapter.actions)
        code, _, body = self.req("POST", "/panel/api/container", {"container": "sonarr", "action": "stop"}, h)
        self.assertEqual((code, json.loads(body)["ok"]), (200, True))
        self.assertEqual(self.adapter.actions[before:], [("sonarr", "stop")])
        o = json.loads(self.req("GET", "/panel/api/overview")[2])
        self.assertEqual([c["state"] for c in o["docker"]["containers"] if c["name"] == "sonarr"], ["exited"])
        self.assertEqual(o["container_actions"]["sonarr"], ["start", "stop", "restart"])
        self.req("POST", "/panel/api/container", {"container": "sonarr", "action": "start"}, h)

    def test_busy_while_a_button_runs(self) -> None:
        # A page loaded while a stop is still running (F5 during the 15 s of
        # a JDownloader stop) learns about it from the overview.
        release, started = threading.Event(), threading.Event()
        orig = self.adapter.run_container

        def slow(name: str, action: str) -> tuple[bool, str]:
            started.set()
            release.wait(10)
            return orig(name, action)

        self.adapter.run_container = slow  # type: ignore[method-assign]
        try:
            worker = threading.Thread(target=self.dash.container_action, args=("sonarr", "stop", "t"))
            worker.start()
            self.assertTrue(started.wait(5))
            o = json.loads(self.req("GET", "/panel/api/overview")[2])
            self.assertEqual(o["busy"], {"containers": {"sonarr": "stop"}, "units": {}})
            release.set()
            worker.join(5)
        finally:
            self.adapter.run_container = orig  # type: ignore[method-assign]
        o = json.loads(self.req("GET", "/panel/api/overview")[2])
        self.assertEqual(o["busy"], {"containers": {}, "units": {}})
        self.dash.container_action("sonarr", "start", "t")

    def test_container_command(self) -> None:
        seen: list[list[str]] = []

        class Res:
            returncode, stdout, stderr = 0, "", ""

        orig = dash.subprocess.run
        dash.subprocess.run = lambda cmd, **kw: seen.append(cmd) or Res()  # type: ignore[assignment]
        try:
            ok, _ = dash.Adapter({}).run_container("sonarr", "restart")
        finally:
            dash.subprocess.run = orig  # type: ignore[assignment]
        self.assertTrue(ok)
        self.assertEqual(seen, [["sudo", "-n", "/usr/bin/systemctl", "start", "sbox-container@restart-sonarr.service"]])

    def test_post_by_ip(self) -> None:
        # The page opened as https://<this machine's IP>/panel/: allowed.
        # Another name (also one that points here) is still refused.
        hosts = self.dash.post_hosts()
        self.assertIn("192.0.2.10", hosts)
        self.assertIn("[2001:db8::10]", hosts)
        ok = {"X-Sbox-Dash": "1", "Host": "192.0.2.10", "Origin": "https://192.0.2.10"}
        self.assertIsNone(dash.check_post_headers(ok, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Host": "192.0.2.99", "Origin": "https://192.0.2.99"}, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Host": "evil.example", "Origin": "https://evil.example"}, hosts))
        self.assertIsNotNone(dash.check_post_headers(ok | {"Origin": "https://evil.example"}, hosts))

    def test_ack(self) -> None:
        h = self.post_ok_headers()
        self.assertEqual(self.req("POST", "/panel/api/ack", {"id": "no-such-alert"}, h)[0], 404)
        self.assertEqual(self.req("POST", "/panel/api/ack", {"id": "health:disk-full:/srv"}, h)[0], 200)
        o = json.loads(self.req("GET", "/panel/api/overview")[2])
        self.assertTrue([a for a in o["alerts"] if a["id"] == "health:disk-full:/srv"][0]["acked"])

    def test_alert_history_export_purge(self) -> None:
        self.adapter.cutoff_mem = None
        code, _, body = self.req("GET", "/panel/api/alerts")
        d = json.loads(body)
        self.assertEqual(code, 200)
        self.assertEqual([e["id"] for e in d["history"]], ["health:cert-selfsigned:sbox.example.com",
                                                          "health:unit-failed:vsftpd.service", "health:disk-full:/"])
        self.assertEqual({a["id"] for a in d["open"]}, {"health:disk-full:/srv", "smartd:/dev/sdc:CurrentPendingSector"})
        code, headers, body = self.req("GET", "/panel/api/alerts.txt")
        self.assertEqual(code, 200)
        self.assertTrue(headers["content-type"].startswith("text/plain"))
        self.assertRegex(headers["content-disposition"], r'^attachment; filename="sbox-alerts-sbox\.example\.com-\d{4}-\d\d-\d\d\.txt"$')
        text = body.decode()
        self.assertIn("Current alerts (2)", text)
        self.assertIn("History (3)", text)
        self.assertIn("/ is 91.4% full", text)
        # Purge: the CSRF rules of every POST, exact choices only.
        h = self.post_ok_headers()
        self.assertEqual(self.req("POST", "/panel/api/purge", {"older_than": 30})[0], 403)
        for bad in ({"older_than": 31}, {"older_than": "30"}, {"older_than": True}, {"older_than": 30, "x": 1}, [30]):
            self.assertEqual(self.req("POST", "/panel/api/purge", bad, h)[0], 400, bad)
        code, _, body = self.req("POST", "/panel/api/purge", {"older_than": 90}, h)
        self.assertEqual(code, 200)
        first = json.loads(body)["cutoff"]
        d = json.loads(self.req("GET", "/panel/api/alerts")[2])
        self.assertEqual(d["cutoff"], first)
        self.assertNotIn("health:disk-full:/", [e["id"] for e in d["history"]])  # July: older than 90 days
        self.assertEqual(json.loads(self.req("POST", "/panel/api/purge", {"older_than": "all"}, h)[2])["ok"], True)
        d = json.loads(self.req("GET", "/panel/api/alerts")[2])
        self.assertEqual(d["history"], [])
        self.assertEqual(len(d["open"]), 2)  # current alerts are never purged
        self.assertIn("History (0)", self.req("GET", "/panel/api/alerts.txt")[2].decode())
        # A later, smaller purge does not bring purged entries back.
        self.req("POST", "/panel/api/purge", {"older_than": 30}, h)
        self.assertEqual(json.loads(self.req("GET", "/panel/api/alerts")[2])["history"], [])
        self.adapter.cutoff_mem = None

    def test_purge_helpers(self) -> None:
        today = dash.datetime.datetime(2026, 12, 3, 12, 0, tzinfo=dash.datetime.UTC)
        self.assertEqual(dash.purge_cutoff(30, None, today), "2026-11-03T12:00:00+00:00")
        self.assertEqual(dash.purge_cutoff("all", None, today), "2026-12-03T12:00:00+00:00")
        self.assertEqual(dash.purge_cutoff(90, "2026-12-01T00:00:00+00:00", today), "2026-12-01T00:00:00+00:00")
        old_store = {"alerts": [{"id": "x", "resolved": True, "resolved_at": "2026-11-01T00:00:00+00:00",
                                 "first_seen": "2026-10-31T00:00:00+00:00", "count": 2, "severity": "info"}]}
        self.assertEqual([(e["id"], e["seen"]) for e in dash.episodes(old_store, None)], [("x", 2)])
        self.assertEqual(dash.episodes(old_store, "2026-11-02T00:00:00+00:00"), [])


if __name__ == "__main__":
    unittest.main()
