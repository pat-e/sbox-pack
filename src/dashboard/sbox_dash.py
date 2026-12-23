#!/usr/bin/python3
"""sbox-dash: the sbox-pack dashboard at /panel.

A small HTTP server (Python standard library only) for one page: system
load, memory, disks, RAID/SMART, certificates, alerts, containers, network
traffic, and buttons for a fixed list of systemd units.

How it runs (installed by the dashboard app):
  - sbox-dash.service, as the system user `sboxdash` (no shell, no login),
    listening on 127.0.0.1:8333 only. nginx proxies /panel to it behind
    basic auth and passes the login name as X-Remote-User.
  - It reads /proc and /sys, `systemctl show` (no privileges needed), vnstat,
    `fastfetch` (cli-tools app; text only, for the System box),
    and three files written by root jobs: /run/sbox-pack/health.json
    (sbox-health.timer: RAID, SMART, disks, certificates, WireGuard, fail2ban),
    /run/sbox-pack/docker-status.json (sbox-docker-status.timer; the dashboard
    never touches the Docker socket) and /var/lib/sbox-pack/alerts.json.
  - Service buttons run `sudo -n /usr/bin/systemctl <action> <unit>`, and
    container buttons `sudo -n /usr/bin/systemctl start
    sbox-container@<action>-<app>.service` (a root oneshot that runs
    `docker compose start|stop|restart <app>` as the master user; the
    dashboard itself never gets the Docker socket). Nothing else. /etc/sudoers.d/sbox-dash allows exactly those command lines
    (no wildcards), and this program checks every request against the same
    whitelist (config.toml) before it calls sudo.
  - Acknowledging an alert only hides it here: the acks are kept in the
    dashboard's own file (/var/lib/sbox-dash/acks.json), so no root write is
    needed. An mdadm or smartd event alert (they never resolve by themselves)
    is then closed by the root health timer (sbox-alert close-acked, within a
    minute) and moves to the history; an ack older than the event's last
    occurrence does not count. The same goes for purging the alert history: the Alerts page
    stores a cut-off in /var/lib/sbox-dash/history.json and hides (and leaves
    out of the export) every episode resolved before it. sbox-alert keeps at
    most 1000 episodes; `sudo sbox-alert purge DAYS|all` deletes them.

Requests: GET only, except the four actions, which need POST with a JSON
body, the header X-Sbox-Dash: 1, and an Origin of https://<an allowed host>
equal to the request's Host. Every answer has Cache-Control: no-store and a
Content-Security-Policy that allows only the page's own inline script and
style (by hash).

Local run with fake data (no root, nothing changes):
  python3 dashboard/sbox_dash.py --config dashboard/config.example.toml \\
      --sample-data dashboard/sample-data
  then open http://127.0.0.1:8333/panel/

Exit codes: 0 ok, 1 error, 2 usage.
"""

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import http.server
import json
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import urllib.parse
from collections.abc import Mapping
from pathlib import Path
from typing import Any

# Actions the page may ask for, and the systemctl arguments they map to.
ACTION_ARGS: dict[str, tuple[str, ...]] = {
    "start": ("start",),
    "stop": ("stop",),
    "restart": ("restart",),
    "reload": ("reload",),
    "enable": ("enable", "--now"),
    "disable": ("disable", "--now"),
}
SYSTEMCTL = "/usr/bin/systemctl"
# The System box's facts, from fastfetch (cli-tools app): text only, no logo,
# no user config. Uptime, memory and disk are left out (the page shows them
# already), and so are shell, terminal, display and locale (they describe a
# login session, not the server).
FASTFETCH = "/usr/bin/fastfetch"
FASTFETCH_MODULES = "OS:Host:Kernel:Packages:CPU:GPU:Swap:LocalIp"
# Container buttons: what the page may ask for. Each runs the root oneshot
# sbox-container@<action>-<app>.service (docker compose <action> <app> as the
# master user, scripts/sbox-container).
CONTAINER_ACTIONS = ("start", "stop", "restart")
UNIT_RE = re.compile(r"^[A-Za-z0-9@._-]{1,128}\.(service|timer)$")
# An app link is a same-site path ("/sonarr/"), never a URL: no scheme, no
# "//host", nothing the page would have to escape.
LINK_PATH_RE = re.compile(r"^/[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]*)*$")
CONTAINER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")


def parse_links(raw: object) -> list[dict[str, str]]:
    """The [[links]] of the config that pass the checks; others are dropped."""
    links: list[dict[str, str]] = []
    for item in raw if isinstance(raw, list) else []:
        if not isinstance(item, dict):
            continue
        path, label = str(item.get("path", "")), str(item.get("label", "")).strip()
        container = str(item.get("container", ""))
        if LINK_PATH_RE.match(path) and 0 < len(label) <= 40 and (not container or CONTAINER_RE.match(container)):
            links.append({"label": label, "path": path, "container": container})
    return links
DOCKER_STALE_SECONDS = 120
VNSTAT_CACHE_SECONDS = 600
# A fresh vnStat has no saved rows yet (vnstatd writes its database every
# SaveInterval, 5 minutes by default). Until rows exist, ask again sooner.
VNSTAT_EMPTY_CACHE_SECONDS = 60
MAX_BODY = 4096


# --------------------------------------------------------------------------
# Formulas. Pure functions; the unit tests call them directly.
# --------------------------------------------------------------------------

def iec(n: float | int | None) -> str:
    """Bytes as IEC units: 1536 -> '1.5 KiB'."""
    if n is None:
        return "?"
    value = float(n)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if abs(value) < 1024 or unit == "PiB":
            return f"{value:.0f} {unit}" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024
    return f"{value:.1f} PiB"


def load_status(load1: float, ncpu: int) -> dict[str, Any]:
    """Percent utilised = load1 / cores; green up to 75 %, yellow above, red above 90 %."""
    pct = 100.0 * load1 / max(ncpu, 1)
    level = "red" if pct > 90 else ("yellow" if pct > 75 else "green")
    return {"percent": round(pct, 1), "level": level}


def parse_fastfetch(text: str) -> list[list[str]]:
    """`fastfetch --pipe --logo none` lines "Key: value" -> [[key, value]]."""
    out: list[list[str]] = []
    for line in text.splitlines():
        key, sep, value = line.partition(": ")
        if sep and key.strip() and value.strip() and len(out) < 20:
            out.append([key.strip()[:40], value.strip()[:200]])
    return out


# fastfetch's "Local IP (eth0)" row names the interface; its IPv6 addresses
# come from `ip` (fastfetch's own IPv6 choice moved into its JSON config).
LOCAL_IP_RE = re.compile(r"^Local IP \(([A-Za-z0-9_.@-]{1,15})\)$")
# Addresses that are not "the server's address": still being checked or
# failed the duplicate check, on their way out, or short-lived privacy ones.
IPV6_SKIP_FLAGS = ("tentative", "dadfailed", "deprecated", "temporary")


def global_ipv6(data: object) -> list[str]:
    """`ip -j -6 addr show dev X scope global` -> ["2001:db8::10/64"]. Link-local
    (fe80::/10, valid only on the wire itself) and loopback (::1) are never
    global scope; checked again here so the page never shows them."""
    out: list[str] = []
    for iface in data if isinstance(data, list) else []:
        for a in iface.get("addr_info", []) if isinstance(iface, dict) else []:
            if not isinstance(a, dict) or a.get("family") != "inet6" or a.get("scope") != "global":
                continue
            addr = str(a.get("local", ""))
            if not addr or addr == "::1" or addr.lower().startswith(("fe8", "fe9", "fea", "feb")):
                continue
            if any(a.get(flag) for flag in IPV6_SKIP_FLAGS):
                continue
            out.append(f"{addr}/{a['prefixlen']}" if isinstance(a.get("prefixlen"), int) else addr)
    return out[:4]


def with_ipv6(rows: list[list[str]], ipv6: Any) -> list[list[str]]:
    """Adds "Local IPv6 (eth0)" right after fastfetch's "Local IP (eth0)" row
    when that interface has a global IPv6 address; else rows as they are.
    `ipv6` is called with the interface name."""
    for i, (key, _) in enumerate(rows):
        m = LOCAL_IP_RE.match(key)
        if m:
            addrs = ipv6(m.group(1))
            if addrs:
                return rows[:i + 1] + [[f"Local IPv6 ({m.group(1)})", ", ".join(addrs)]] + rows[i + 1:]
            break
    return rows


def parse_loadavg(text: str) -> tuple[float, float, float]:
    parts = text.split()
    return float(parts[0]), float(parts[1]), float(parts[2])


def parse_meminfo(text: str) -> dict[str, int]:
    """Total, available and used (= MemTotal - MemAvailable), in bytes."""
    values: dict[str, int] = {}
    for line in text.splitlines():
        key, _, rest = line.partition(":")
        fields = rest.split()
        if fields:
            values[key] = int(fields[0]) * (1024 if len(fields) > 1 and fields[1] == "kB" else 1)
    total = values.get("MemTotal", 0)
    available = values.get("MemAvailable", values.get("MemFree", 0))
    used = max(total - available, 0)
    return {"total": total, "available": available, "used": used,
            "used_pct": round(100.0 * used / total, 1) if total else 0.0}


def parse_cpu_times(text: str) -> tuple[int, int, int]:
    """(active, iowait, total) jiffies from the aggregate 'cpu' line of /proc/stat."""
    for line in text.splitlines():
        if line.startswith("cpu "):
            fields = [int(x) for x in line.split()[1:]]
            # user nice system idle iowait irq softirq steal guest guest_nice;
            # guest time is already counted in user/nice.
            total = sum(fields[:8])
            idle = fields[3]
            iowait = fields[4]
            active = max(total - idle - iowait, 0)
            return active, iowait, total
    raise ValueError("no cpu line in /proc/stat")


def cpu_percentages(prev: tuple[int, int, int] | None, cur: tuple[int, int, int]) -> tuple[float, float] | None:
    """(cpu_pct, iowait_pct) between two /proc/stat samples, each clamped to 0..100."""
    if prev is None:
        return None
    d_total = cur[2] - prev[2]
    if d_total <= 0:
        return None
    cpu = min(max(100.0 * (cur[0] - prev[0]) / d_total, 0.0), 100.0)
    io = min(max(100.0 * (cur[1] - prev[1]) / d_total, 0.0), 100.0)
    return round(cpu, 1), round(io, 1)


def parse_btime(text: str) -> int | None:
    for line in text.splitlines():
        if line.startswith("btime "):
            return int(line.split()[1])
    return None


def ncpu_from_stat(text: str) -> int:
    return sum(1 for line in text.splitlines() if re.match(r"^cpu\d+ ", line)) or 1


def default_interface(route_text: str) -> str | None:
    """The interface of the IPv4 default route (destination 00000000) with the
    lowest metric, the one Linux uses. A second card without DHCP can carry a
    default route too (dhcpcd's 169.254.x.x fallback, metric near 1000000)."""
    best: tuple[int, str] | None = None
    for line in route_text.splitlines()[1:]:
        fields = line.split()
        if len(fields) > 6 and fields[1] == "00000000":
            try:
                metric = int(fields[6])
            except ValueError:
                continue
            if best is None or metric < best[0]:
                best = (metric, fields[0])
    return best[1] if best else None


def _vn_label(entry: Mapping[str, Any], kind: str) -> str:
    d = entry.get("date", {})
    if kind == "hour":
        t = entry.get("time", {})
        return f"{d.get('year', 0):04d}-{d.get('month', 0):02d}-{d.get('day', 0):02d} {t.get('hour', 0):02d}:00"
    if kind == "month":
        return f"{d.get('year', 0):04d}-{d.get('month', 0):02d}"
    return f"{d.get('year', 0):04d}-{d.get('month', 0):02d}-{d.get('day', 0):02d}"


def parse_vnstat(docs: Mapping[str, str]) -> dict[str, Any]:
    """vnstat --json h/d/m/t (jsonversion 2, bytes) -> the dashboard's tables.

    docs maps the mode letter to vnstat's output. Missing modes give empty
    lists; an unparsable document raises ValueError.
    """
    traffic: dict[str, Any] = {}
    for mode, text in docs.items():
        if not text:
            continue
        data = json.loads(text)
        if str(data.get("jsonversion")) != "2":
            raise ValueError(f"vnstat jsonversion {data.get('jsonversion')} is not 2")
        ifaces = data.get("interfaces") or []
        if not ifaces:
            continue
        for key, value in ifaces[0].get("traffic", {}).items():
            traffic.setdefault(key, value)

    def rows(key: str, kind: str) -> list[dict[str, Any]]:
        out = []
        for e in traffic.get(key, []) or []:
            out.append({"label": _vn_label(e, kind), "rx": int(e.get("rx", 0)), "tx": int(e.get("tx", 0)),
                        "ts": int(e.get("timestamp", 0))})
        out.sort(key=lambda r: r["ts"])
        return out

    hours, days, months = rows("hour", "hour"), rows("day", "day"), rows("month", "month")
    top = sorted(rows("top", "day"), key=lambda r: r["rx"] + r["tx"], reverse=True)
    total = traffic.get("total") or {}
    return {
        "this_hour": hours[-1] if hours else None,
        "last_hour": hours[-2] if len(hours) > 1 else None,
        "today": days[-1] if days else None,
        "this_month": months[-1] if months else None,
        "all_time": {"rx": int(total.get("rx", 0)), "tx": int(total.get("tx", 0))} if total else None,
        "last_days": days[-10:],
        "top_days": top[:5],
    }


def docker_view(data: Mapping[str, Any] | None, now: float) -> dict[str, Any]:
    """docker-status.json with its age; stale when older than two minutes."""
    if not data:
        return {"available": False, "containers": [], "age": None, "stale": True}
    generated = data.get("generated_ts")
    age = None if generated is None else max(0, int(now - float(generated)))
    return {
        "available": bool(data.get("docker", True)),
        "containers": [
            {k: str(c.get(k, "")) for k in ("name", "image", "state", "status", "health")}
            for c in data.get("containers", [])
        ],
        "age": age,
        "stale": age is None or age > DOCKER_STALE_SECONDS,
    }


def check_post_headers(headers: Mapping[str, str], allowed_hosts: list[str],
                       schemes: tuple[str, ...] = ("https",)) -> str | None:
    """CSRF check for a POST. Returns an error message, or None when it passes.

    A browser adds Origin to every cross-site POST and cannot be made to send
    a custom header cross-site without a CORS preflight, which this server
    never grants.
    """
    if headers.get("X-Sbox-Dash") != "1":
        return "missing X-Sbox-Dash header"
    host = (headers.get("Host") or "").lower()
    if host not in [h.lower() for h in allowed_hosts]:
        return "Host is not an allowed host name"
    origin = (headers.get("Origin") or "").lower()
    if origin not in [f"{scheme}://{host}" for scheme in schemes]:
        return "Origin does not match the host"
    return None


def validate_action(body: Any, whitelist: Mapping[str, list[str]]) -> tuple[str, str] | str:
    """{unit, action} against the whitelist: (unit, action), or an error message."""
    if not isinstance(body, dict) or set(body) != {"unit", "action"}:
        return "the body must be exactly {\"unit\": ..., \"action\": ...}"
    unit, action = body.get("unit"), body.get("action")
    if not isinstance(unit, str) or not isinstance(action, str):
        return "unit and action must be strings"
    if unit not in whitelist:
        return "unit is not on the whitelist"
    if action not in whitelist[unit] or action not in ACTION_ARGS:
        return "action is not allowed for this unit"
    return unit, action


def validate_container_action(body: Any, allowed: Mapping[str, list[str]]) -> tuple[str, str] | str:
    """{container, action} against the container whitelist: (container, action), or an error message."""
    if not isinstance(body, dict) or set(body) != {"container", "action"}:
        return "the body must be exactly {\"container\": ..., \"action\": ...}"
    name, action = body.get("container"), body.get("action")
    if not isinstance(name, str) or not isinstance(action, str):
        return "container and action must be strings"
    if name not in allowed:
        return "container is not on the whitelist"
    if action not in allowed[name] or action not in CONTAINER_ACTIONS:
        return "action is not allowed for this container"
    return name, action


PURGE_CHOICES = (30, 60, 90, "all")


def episodes(store: Mapping[str, Any] | None, cutoff: str | None) -> list[dict[str, Any]]:
    """Closed alerts from sbox-alert's history, newest first, without those resolved before cutoff."""
    store = store or {}
    history = store.get("history")
    if not isinstance(history, list):
        # A store from before the history (sbox-alert adds it on its next run).
        history = [{"id": a.get("id"), "source": a.get("source"), "severity": a.get("severity"),
                    "message": a.get("message"), "opened": a.get("first_seen"), "resolved": a.get("resolved_at"),
                    "seen": a.get("count")} for a in store.get("alerts", []) if a.get("resolved")]
    keys = ("id", "source", "severity", "message", "opened", "resolved", "seen")
    out = [{k: e.get(k) for k in keys} for e in history
           if isinstance(e, dict) and (not cutoff or str(e.get("resolved") or "") >= cutoff)]
    out.sort(key=lambda e: str(e["resolved"] or ""), reverse=True)
    return out


def validate_purge(body: Any) -> int | str | None:
    """The purge choice from {"older_than": 30|60|90|"all"}, or None."""
    if not isinstance(body, dict) or set(body) != {"older_than"}:
        return None
    value = body["older_than"]
    if isinstance(value, bool) or value not in PURGE_CHOICES:
        return None
    return value


def purge_cutoff(choice: int | str, current: str | None, today: datetime.datetime) -> str:
    """The new cut-off: never earlier than the current one (purged stays purged)."""
    stamp = today if choice == "all" else today - datetime.timedelta(days=int(choice))
    new = stamp.replace(microsecond=0).isoformat()
    return max(new, current) if current else new


def alerts_text(host: str, open_alerts: list[dict[str, Any]], history: list[dict[str, Any]],
                cutoff: str | None, today: datetime.datetime) -> str:
    """The Alerts page as plain text, for the export button."""
    lines = [f"sbox alerts: {host}",
             f"Exported {today.replace(microsecond=0).isoformat()} (times in UTC).",
             f"History since {cutoff} (older entries were purged)." if cutoff else "History: everything sbox-alert keeps.",
             "", f"Current alerts ({len(open_alerts)})"]
    for a in open_alerts:
        state = "acked" if a.get("acked") else "open"
        lines.append(f"  [{a.get('severity')!s:8}] {state:5}  since {a.get('first_seen')}  x{a.get('count')}  "
                     f"{a.get('message')}  ({a.get('id')}, {a.get('source')})")
    if not open_alerts:
        lines.append("  none")
    lines += ["", f"History ({len(history)})"]
    for e in history:
        lines.append(f"  [{e.get('severity')!s:8}] {e.get('opened')} .. {e.get('resolved')}  x{e.get('seen')}  "
                     f"{e.get('message')}  ({e.get('id')}, {e.get('source')})")
    if not history:
        lines.append("  none")
    return "\n".join(lines) + "\n"


# sbox-alert's EVENT_SOURCES: one-shot events, closed by an ack.
EVENT_SOURCES = ("mdadm", "smartd")


def visible_alerts(store: Mapping[str, Any] | None, acks: Mapping[str, str]) -> list[dict[str, Any]]:
    """Open alerts first (critical, warning, info), then acknowledged ones; resolved ones are left out."""
    order = {"critical": 0, "warning": 1, "info": 2}
    out = []
    for a in (store or {}).get("alerts", []):
        if a.get("resolved"):
            continue
        stamp = acks.get(a.get("id"))
        if a.get("source") in EVENT_SOURCES:
            # The event came again after the ack: open again (the health
            # timer closes an event acked after its last occurrence).
            acked = isinstance(stamp, str) and stamp >= str(a.get("last_seen") or "")
        else:
            acked = bool(a.get("acked")) or stamp is not None
        out.append({k: a.get(k) for k in ("id", "severity", "message", "source", "first_seen", "last_seen", "count")}
                   | {"acked": acked})
    out.sort(key=lambda a: (a["acked"], order.get(str(a["severity"]), 3), str(a["last_seen"])))
    return out


# --------------------------------------------------------------------------
# Adapter: every read of the system goes through here.
# --------------------------------------------------------------------------

class Adapter:
    """Reads the real system and runs the whitelisted sudo commands."""

    def __init__(self, paths: Mapping[str, str]) -> None:
        self.proc = Path(paths.get("proc", "/proc"))
        self.sys = Path(paths.get("sys", "/sys"))
        self.health = Path(paths.get("health", "/run/sbox-pack/health.json"))
        self.docker_status = Path(paths.get("docker_status", "/run/sbox-pack/docker-status.json"))
        self.alerts = Path(paths.get("alerts", "/var/lib/sbox-pack/alerts.json"))
        self.acks = Path(paths.get("acks", "/var/lib/sbox-dash/acks.json"))
        self.history_state = Path(paths.get("history_state", "/var/lib/sbox-dash/history.json"))

    def read_proc(self, name: str) -> str:
        return (self.proc / name).read_text()

    def net_counters(self, iface: str) -> tuple[int, int]:
        base = self.sys / "class" / "net" / iface / "statistics"
        return int((base / "rx_bytes").read_text()), int((base / "tx_bytes").read_text())

    def read_json(self, path: Path) -> Any:
        try:
            return json.loads(path.read_text())
        except (OSError, ValueError):
            return None

    def units(self, names: list[str]) -> dict[str, dict[str, str]]:
        out: dict[str, dict[str, str]] = {}
        for name in names:
            try:
                res = subprocess.run([SYSTEMCTL, "show", "-p", "ActiveState,SubState,UnitFileState", "--", name],
                                     capture_output=True, text=True, timeout=10, check=False)
            except (OSError, subprocess.TimeoutExpired):
                continue
            props = dict(line.split("=", 1) for line in res.stdout.splitlines() if "=" in line)
            out[name] = props
        return out

    def addresses(self) -> list[str]:
        """This machine's global IP addresses (`ip -j addr`), so the page also
        works when it is opened by IP. Read again every minute (DHCP)."""
        try:
            res = subprocess.run(["ip", "-j", "addr", "show", "scope", "global"], capture_output=True, text=True,
                                 timeout=5, check=False)
            data = json.loads(res.stdout or "[]")
        except (OSError, subprocess.TimeoutExpired, ValueError):
            return []
        return [str(a["local"]) for iface in data if isinstance(iface, dict)
                for a in iface.get("addr_info", []) if isinstance(a, dict) and a.get("local")]

    def sysinfo(self) -> list[list[str]]:
        """fastfetch's facts about the server, plus its IPv6 address; [] without fastfetch."""
        return with_ipv6(parse_fastfetch(self.fastfetch()), self.ipv6_addresses)

    def fastfetch(self) -> str:
        if not os.access(FASTFETCH, os.X_OK):
            return ""
        try:
            res = subprocess.run([FASTFETCH, "--config", "none", "--pipe", "--logo", "none", "-s", FASTFETCH_MODULES],
                                 capture_output=True, text=True, timeout=10, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return ""
        return res.stdout

    def ipv6_addresses(self, iface: str) -> list[str]:
        """The global IPv6 addresses of `iface` (a name LOCAL_IP_RE accepted)."""
        try:
            res = subprocess.run(["ip", "-j", "-6", "addr", "show", "dev", iface, "scope", "global"],
                                 capture_output=True, text=True, timeout=5, check=False)
            return global_ipv6(json.loads(res.stdout or "[]"))
        except (OSError, subprocess.TimeoutExpired, ValueError):
            return []

    def timers(self) -> list[dict[str, Any]]:
        try:
            res = subprocess.run([SYSTEMCTL, "list-timers", "--all", "--output=json", "--no-pager"],
                                 capture_output=True, text=True, timeout=10, check=False)
            data = json.loads(res.stdout or "[]")
        except (OSError, subprocess.TimeoutExpired, ValueError):
            return []
        return [{"unit": t.get("unit"), "next": t.get("next"), "last": t.get("last")} for t in data]

    def vnstat(self, iface: str, mode: str) -> str:
        try:
            res = subprocess.run(["vnstat", "-i", iface, "--json", mode], capture_output=True, text=True,
                                 timeout=15, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return ""
        return res.stdout if res.returncode == 0 else ""

    def run_action(self, unit: str, action: str) -> tuple[bool, str]:
        cmd = ["sudo", "-n", SYSTEMCTL, *ACTION_ARGS[action], unit]
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return False, str(exc)
        return res.returncode == 0, (res.stderr or res.stdout).strip()[:500]

    def run_container(self, name: str, action: str) -> tuple[bool, str]:
        cmd = ["sudo", "-n", SYSTEMCTL, "start", f"sbox-container@{action}-{name}.service"]
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=180, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return False, str(exc)
        return res.returncode == 0, (res.stderr or res.stdout).strip()[-500:]

    def load_acks(self) -> dict[str, str]:
        data = self.read_json(self.acks)
        return data if isinstance(data, dict) else {}

    def _write_json_atomic(self, path: Path, payload: Mapping[str, Any]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
        try:
            with os.fdopen(fd, "w") as handle:
                json.dump(payload, handle, indent=1)
            os.replace(tmp, path)
        except BaseException:
            Path(tmp).unlink(missing_ok=True)
            raise

    def save_acks(self, acks: Mapping[str, str]) -> None:
        self._write_json_atomic(self.acks, acks)

    def load_cutoff(self) -> str | None:
        data = self.read_json(self.history_state)
        cutoff = data.get("cutoff") if isinstance(data, dict) else None
        return cutoff if isinstance(cutoff, str) else None

    def save_cutoff(self, cutoff: str) -> None:
        self._write_json_atomic(self.history_state, {"cutoff": cutoff})


class SampleAdapter(Adapter):
    """Reads dashboard/sample-data instead of the system; actions are only recorded."""

    def __init__(self, base: Path, paths: Mapping[str, str]) -> None:
        super().__init__(paths)
        self.base = base
        self.proc = base / "proc"
        self.sys = base / "sys"
        self.health = base / "health.json"
        self.docker_status = base / "docker-status.json"
        self.alerts = base / "alerts.json"
        self.acks_mem: dict[str, str] = {}
        self.cutoff_mem: str | None = None
        self.unit_state: dict[str, dict[str, str]] = self.read_json(base / "units.json") or {}
        self.actions: list[tuple[str, str]] = []
        self.container_state: dict[str, str] = {}
        self._fake = [0, 0]

    def net_counters(self, iface: str) -> tuple[int, int]:
        rx, tx = super().net_counters(iface)
        # Make the live graph move: about 40 MB/s down, 90 MB/s up.
        self._fake[0] += 40_000_000
        self._fake[1] += 90_000_000
        return rx + self._fake[0], tx + self._fake[1]

    def read_json(self, path: Path) -> Any:
        data = super().read_json(path)
        if path == self.docker_status and isinstance(data, dict):
            data = dict(data, generated_ts=time.time() - 20)
            data["containers"] = [dict(c, state=self.container_state.get(c.get("name"), c.get("state")))
                                  for c in data.get("containers", [])]
        return data

    def addresses(self) -> list[str]:
        return ["192.0.2.10", "2001:db8::10"]

    def fastfetch(self) -> str:
        return (self.base / "fastfetch.txt").read_text()

    def ipv6_addresses(self, iface: str) -> list[str]:
        return global_ipv6(self.read_json(self.base / "ip-6-addr.json"))

    def units(self, names: list[str]) -> dict[str, dict[str, str]]:
        return {n: dict(self.unit_state.get(n, {"ActiveState": "inactive", "SubState": "dead",
                                                "UnitFileState": "disabled"})) for n in names}

    def timers(self) -> list[dict[str, Any]]:
        return self.read_json(self.base / "timers.json") or []

    def vnstat(self, iface: str, mode: str) -> str:
        path = self.base / "vnstat" / f"{mode}.json"
        return path.read_text() if path.exists() else ""

    def run_action(self, unit: str, action: str) -> tuple[bool, str]:
        self.actions.append((unit, action))
        state = self.unit_state.setdefault(unit, {})
        if action in ("start", "restart", "reload", "enable"):
            state["ActiveState"], state["SubState"] = "active", "running"
        if action in ("stop", "disable"):
            state["ActiveState"], state["SubState"] = "inactive", "dead"
        if action in ("enable", "disable"):
            state["UnitFileState"] = "enabled" if action == "enable" else "disabled"
        return True, "sample mode: nothing was run"

    def run_container(self, name: str, action: str) -> tuple[bool, str]:
        self.actions.append((name, action))
        self.container_state[name] = "exited" if action == "stop" else "running"
        return True, "sample mode: nothing was run"

    def load_acks(self) -> dict[str, str]:
        return dict(self.acks_mem)

    def save_acks(self, acks: Mapping[str, str]) -> None:
        self.acks_mem = dict(acks)

    def load_cutoff(self) -> str | None:
        return self.cutoff_mem

    def save_cutoff(self, cutoff: str) -> None:
        self.cutoff_mem = cutoff


# --------------------------------------------------------------------------
# Dashboard state: config, samplers, cached vnstat.
# --------------------------------------------------------------------------

class Dashboard:
    def __init__(self, config: Mapping[str, Any], adapter: Adapter, page: str) -> None:
        self.config = config
        self.adapter = adapter
        server = config.get("server", {})
        self.base_path = "/" + str(server.get("base_path", "/panel")).strip("/")
        self.allowed_hosts = [str(h) for h in server.get("allowed_hosts", [])]
        self.addr_cache: tuple[float, list[str]] | None = None
        self.whitelist: dict[str, list[str]] = {}
        self.labels: dict[str, str] = {}
        for unit in config.get("units", []):
            name = str(unit.get("name", ""))
            actions = [str(a) for a in unit.get("actions", [])]
            if UNIT_RE.match(name) and all(a in ACTION_ARGS for a in actions):
                self.whitelist[name] = actions
                self.labels[name] = str(unit.get("label", name))
        self.links = parse_links(config.get("links", []))
        self.containers: dict[str, list[str]] = {}
        for item in config.get("containers", []):
            name = str(item.get("name", "")) if isinstance(item, dict) else ""
            actions = [str(x) for x in item.get("actions", [])] if isinstance(item, dict) else []
            if CONTAINER_RE.match(name) and actions and all(x in CONTAINER_ACTIONS for x in actions):
                self.containers[name] = actions
        self.timer_names = [str(t) for t in config.get("timers", {}).get("names", [])]
        self.iface = str(config.get("network", {}).get("interface", "")) or None
        self.page, self.csp = build_page(page)
        # Sample mode runs on plain http://127.0.0.1:8333; the server behind
        # nginx only ever accepts https origins.
        self.origin_schemes: tuple[str, ...] = ("https", "http") if isinstance(adapter, SampleAdapter) else ("https",)
        self.lock = threading.Lock()
        # Button actions still running ({"containers": {name: action},
        # "units": {unit: action}}), so every page, also one reloaded in the
        # meantime, shows "stopping…" and reads again until they are done.
        self.busy: dict[str, dict[str, str]] = {"containers": {}, "units": {}}
        self.busy_lock = threading.Lock()
        self.state_lock = threading.Lock()
        self.cpu_prev: tuple[int, int, int] | None = None
        self.cpu_pct: float | None = None
        self.iowait: float | None = None
        self.net_prev: tuple[float, int, int] | None = None
        self.net_rate: dict[str, Any] = {"rx": 0.0, "tx": 0.0}
        self.vn_cache: tuple[float, dict[str, Any], float] | None = None  # (when, result, ttl)
        self.sysinfo_cache: tuple[float, list[list[str]]] | None = None

    def post_hosts(self) -> list[str]:
        """Host names a POST may name: the configured ones, plus this
        machine's own IP addresses (the page opened as https://<ip>/panel/).
        Another site's name stays refused, also one that resolves to this
        machine (DNS rebinding): its Host and Origin carry that name."""
        now = time.monotonic()
        if self.addr_cache is None or now - self.addr_cache[0] > 60:
            addrs = [f"[{a}]" if ":" in a else a for a in self.adapter.addresses()]
            self.addr_cache = (now, addrs)
        return self.allowed_hosts + self.addr_cache[1]

    def interface(self) -> str | None:
        if self.iface:
            return self.iface
        try:
            return default_interface(self.adapter.read_proc("net/route"))
        except OSError:
            return None

    # Called every second by the sampler thread.
    def sample_net(self) -> None:
        iface = self.interface()
        if not iface:
            return
        try:
            rx, tx = self.adapter.net_counters(iface)
        except (OSError, ValueError):
            return
        now = time.monotonic()
        with self.lock:
            if self.net_prev is not None:
                dt = now - self.net_prev[0]
                if dt > 0:
                    self.net_rate = {"rx": max(rx - self.net_prev[1], 0) / dt,
                                     "tx": max(tx - self.net_prev[2], 0) / dt}
            self.net_prev = (now, rx, tx)

    # Called every 5 seconds.
    def sample_cpu(self) -> None:
        try:
            cur = parse_cpu_times(self.adapter.read_proc("stat"))
        except (OSError, ValueError):
            return
        with self.lock:
            vals = cpu_percentages(self.cpu_prev, cur)
            if vals is not None:
                self.cpu_pct, self.iowait = vals
            self.cpu_prev = cur

    def live(self) -> dict[str, Any]:
        with self.lock:
            return {"interface": self.interface(), "rx_per_s": self.net_rate["rx"], "tx_per_s": self.net_rate["tx"],
                    "cpu_pct": self.cpu_pct, "iowait_pct": self.iowait}

    def overview(self) -> dict[str, Any]:
        a = self.adapter
        stat = a.read_proc("stat")
        ncpu = ncpu_from_stat(stat)
        load = parse_loadavg(a.read_proc("loadavg"))
        btime = parse_btime(stat)
        health = a.read_json(a.health) or {}
        with self.state_lock:
            acks = a.load_acks()
            store = a.read_json(a.alerts)
            # Forget acks of alerts that were resolved (or pruned), so a new
            # occurrence shows up again.
            live_ids = {x.get("id") for x in (store or {}).get("alerts", []) if not x.get("resolved")}
            if any(k not in live_ids for k in acks):
                acks = {k: v for k, v in acks.items() if k in live_ids}
                a.save_acks(acks)
        units = a.units(list(self.whitelist))
        disks = health.get("disks") or []
        for d in disks:
            d["used_h"], d["total_h"], d["free_h"] = iec(d.get("used")), iec(d.get("total")), iec(d.get("free"))
        mem = parse_meminfo(a.read_proc("meminfo"))
        timers = [t for t in a.timers() if not self.timer_names or t.get("unit") in self.timer_names]
        # fastfetch's facts barely change: read again every 5 minutes.
        now = time.monotonic()
        if self.sysinfo_cache is None or now - self.sysinfo_cache[0] > 300:
            self.sysinfo_cache = (now, a.sysinfo())
        with self.lock:
            cpu_pct, iowait = self.cpu_pct, self.iowait
        return {
            "host": health.get("host"),
            "now": int(time.time()),
            "uptime_s": int(time.time() - btime) if btime else None,
            "cpus": ncpu,
            "cpu_pct": cpu_pct,
            "iowait_pct": iowait,
            "sysinfo": self.sysinfo_cache[1],
            "load": {"1": load[0], "5": load[1], "15": load[2], **load_status(load[0], ncpu)},
            "memory": mem | {"used_h": iec(mem["used"]), "total_h": iec(mem["total"]),
                             "available_h": iec(mem["available"])},
            "disks": disks,
            "vm": health.get("vm"),
            "raid": health.get("raid") or [],
            "smart": health.get("smart") or [],
            "certs": health.get("certs") or [],
            "wireguard": health.get("wireguard"),
            "fail2ban": health.get("fail2ban"),
            "failed_units": health.get("failed_units") or [],
            # The levels from /etc/sbox-pack/alerts.conf, as written there.
            "disk_alerts": {k: ((health.get("disk_alerts") or {}).get(k) or {}).get("value")
                            for k in ("warning", "critical")},
            "health_generated": health.get("generated"),
            "alerts": visible_alerts(store, acks),
            "services": [{"unit": u, "label": self.labels[u], "actions": self.whitelist[u], **units.get(u, {})}
                         for u in self.whitelist],
            "docker": docker_view(a.read_json(a.docker_status), time.time()),
            "timers": timers,
            "links": self.links,
            "container_actions": self.containers,
            "busy": self.busy_view(),
        }

    def network(self) -> dict[str, Any]:
        now = time.monotonic()
        if self.vn_cache and now - self.vn_cache[0] < self.vn_cache[2]:
            return self.vn_cache[1]
        iface = self.interface()
        result: dict[str, Any] = {"interface": iface, "available": False}
        if iface:
            docs = {m: self.adapter.vnstat(iface, m) for m in ("h", "d", "m", "t")}
            if any(docs.values()):
                try:
                    result = {"interface": iface, "available": True, **parse_vnstat(docs)}
                except ValueError as exc:
                    result["error"] = str(exc)
        # collecting: vnStat runs but has not saved a row yet (fresh install).
        if result.get("available") and not result.get("this_hour") and not result.get("last_days"):
            result["collecting"] = True
        ttl = VNSTAT_EMPTY_CACHE_SECONDS if result.get("collecting") or not result.get("available") else VNSTAT_CACHE_SECONDS
        self.vn_cache = (now, result, ttl)
        return result

    def _run_busy(self, kind: str, name: str, action: str, run: Any) -> tuple[bool, str]:
        with self.busy_lock:
            current = self.busy[kind].get(name)
            if current is not None:
                return False, f"{name} is already busy ({current})"
            self.busy[kind][name] = action
        try:
            result: tuple[bool, str] = run(name, action)
            return result
        finally:
            with self.busy_lock:
                self.busy[kind].pop(name, None)

    def busy_view(self) -> dict[str, dict[str, str]]:
        with self.busy_lock:
            return {kind: dict(items) for kind, items in self.busy.items()}

    def action(self, unit: str, action: str, user: str) -> tuple[bool, str]:
        ok, out = self._run_busy("units", unit, action, self.adapter.run_action)
        print(f"sbox-dash: {user or '-'} {action} {unit}: {'ok' if ok else 'failed'} {out}", file=sys.stderr, flush=True)
        return ok, out

    def container_action(self, name: str, action: str, user: str) -> tuple[bool, str]:
        ok, out = self._run_busy("containers", name, action, self.adapter.run_container)
        print(f"sbox-dash: {user or '-'} {action} container {name}: {'ok' if ok else 'failed'} {out}", file=sys.stderr, flush=True)
        return ok, out

    def alerts_page(self) -> dict[str, Any]:
        a = self.adapter
        store = a.read_json(a.alerts)
        cutoff = a.load_cutoff()
        return {"open": visible_alerts(store, a.load_acks()), "history": episodes(store, cutoff), "cutoff": cutoff}

    def host_name(self) -> str:
        health = self.adapter.read_json(self.adapter.health) or {}
        return str(health.get("host") or (self.allowed_hosts[0] if self.allowed_hosts else "sbox"))

    def alerts_export(self) -> tuple[bytes, str]:
        page = self.alerts_page()
        today = datetime.datetime.now(datetime.UTC)
        host = self.host_name()
        text = alerts_text(host, page["open"], page["history"], page["cutoff"], today)
        safe = re.sub(r"[^A-Za-z0-9.-]", "_", host) or "sbox"
        return text.encode(), f"sbox-alerts-{safe}-{today:%Y-%m-%d}.txt"

    def purge(self, choice: int | str, user: str) -> str:
        with self.state_lock:
            cutoff = purge_cutoff(choice, self.adapter.load_cutoff(), datetime.datetime.now(datetime.UTC))
            self.adapter.save_cutoff(cutoff)
        what = "all" if choice == "all" else f"older than {choice} days"
        print(f"sbox-dash: {user or '-'} purged the alert history ({what}): hidden before {cutoff}",
              file=sys.stderr, flush=True)
        return cutoff

    def ack(self, alert_id: str) -> bool:
        with self.state_lock:
            store = self.adapter.read_json(self.adapter.alerts) or {}
            if alert_id not in {x.get("id") for x in store.get("alerts", [])}:
                return False
            acks = self.adapter.load_acks()
            acks[alert_id] = datetime.datetime.now(datetime.UTC).replace(microsecond=0).isoformat()
            self.adapter.save_acks(acks)
        return True


def build_page(html: str) -> tuple[bytes, str]:
    """The page, and a CSP that allows exactly its inline <script> and <style>."""
    hashes: dict[str, list[str]] = {"script": [], "style": []}
    for tag in hashes:
        for body in re.findall(rf"<{tag}>(.*?)</{tag}>", html, flags=re.S):
            digest = base64.b64encode(hashlib.sha256(body.encode()).digest()).decode()
            hashes[tag].append(f"'sha256-{digest}'")
    csp = ("default-src 'none'; "
           f"script-src {' '.join(hashes['script']) or chr(39) + 'none' + chr(39)}; "
           f"style-src {' '.join(hashes['style']) or chr(39) + 'none' + chr(39)}; "
           "img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
    return html.encode(), csp


# --------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------

class Handler(http.server.BaseHTTPRequestHandler):
    dash: Dashboard
    server_version = "sbox-dash"
    sys_version = ""

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002 (stdlib signature)
        pass  # nginx logs the requests; actions are logged by Dashboard.action

    def send(self, code: int, body: bytes, ctype: str, extra: Mapping[str, str] | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", self.dash.csp)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code: int, data: Any) -> None:
        self.send(code, json.dumps(data).encode(), "application/json")

    def route(self) -> str | None:
        path = urllib.parse.urlsplit(self.path).path
        base = self.dash.base_path
        if path == base:
            return "redirect"
        if not path.startswith(base + "/"):
            return None
        return path[len(base):]

    def do_GET(self) -> None:  # noqa: N802 (stdlib name)
        sub = self.route()
        try:
            if sub == "redirect":
                self.send(301, b"", "text/plain", {"Location": self.dash.base_path + "/"})
            elif sub == "/":
                self.send(200, self.dash.page, "text/html; charset=utf-8")
            elif sub == "/api/live":
                self.send_json(200, self.dash.live())
            elif sub == "/api/overview":
                self.send_json(200, self.dash.overview())
            elif sub == "/api/network":
                self.send_json(200, self.dash.network())
            elif sub == "/api/alerts":
                self.send_json(200, self.dash.alerts_page())
            elif sub == "/api/alerts.txt":
                body, name = self.dash.alerts_export()
                self.send(200, body, "text/plain; charset=utf-8",
                          {"Content-Disposition": f'attachment; filename="{name}"'})
            else:
                self.send_json(404, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            return
        except (OSError, ValueError) as exc:
            self.send_json(500, {"error": f"{type(exc).__name__}: {exc}"})

    do_HEAD = do_GET  # noqa: N815 (stdlib name)

    def do_POST(self) -> None:  # noqa: N802 (stdlib name)
        sub = self.route()
        if sub not in ("/api/action", "/api/ack", "/api/container", "/api/purge"):
            self.send_json(404, {"error": "not found"})
            return
        err = check_post_headers(self.headers, self.dash.post_hosts(), self.dash.origin_schemes)
        if err:
            self.send_json(403, {"error": err})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if not 0 < length <= MAX_BODY or not (self.headers.get("Content-Type") or "").startswith("application/json"):
            self.send_json(400, {"error": "a JSON body of at most 4 KB is required"})
            return
        try:
            body = json.loads(self.rfile.read(length))
        except ValueError:
            self.send_json(400, {"error": "the body is not JSON"})
            return
        user = self.headers.get("X-Remote-User", "")
        try:
            if sub == "/api/ack":
                if not isinstance(body, dict) or set(body) != {"id"} or not isinstance(body["id"], str):
                    self.send_json(400, {"error": "the body must be exactly {\"id\": ...}"})
                    return
                ok = self.dash.ack(body["id"])
                self.send_json(200 if ok else 404, {"ok": ok})
                return
            if sub == "/api/purge":
                choice = validate_purge(body)
                if choice is None:
                    self.send_json(400, {"error": "the body must be exactly {\"older_than\": 30|60|90|\"all\"}"})
                    return
                self.send_json(200, {"ok": True, "cutoff": self.dash.purge(choice, user)})
                return
            if sub == "/api/container":
                picked = validate_container_action(body, self.dash.containers)
                if isinstance(picked, str):
                    self.send_json(403, {"error": picked})
                    return
                ok, out = self.dash.container_action(*picked, user=user)
                self.send_json(200 if ok else 502, {"ok": ok, "output": out})
                return
            checked = validate_action(body, self.dash.whitelist)
            if isinstance(checked, str):
                self.send_json(403, {"error": checked})
                return
            ok, out = self.dash.action(*checked, user=user)
            self.send_json(200 if ok else 502, {"ok": ok, "output": out})
        except (BrokenPipeError, ConnectionResetError):
            return
        except (OSError, ValueError) as exc:
            self.send_json(500, {"error": f"{type(exc).__name__}: {exc}"})

    def do_PUT(self) -> None:  # noqa: N802 (stdlib name)
        self.send_json(405, {"error": "method not allowed"})

    do_DELETE = do_PATCH = do_OPTIONS = do_PUT  # noqa: N815 (stdlib names)


def samplers(dash: Dashboard, stop: threading.Event) -> None:
    tick = 0
    while not stop.is_set():
        dash.sample_net()
        if tick % 5 == 0:
            dash.sample_cpu()
        tick += 1
        stop.wait(1.0)


def load_config(path: Path) -> dict[str, Any]:
    with path.open("rb") as fh:
        return tomllib.load(fh)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="sbox-pack dashboard")
    parser.add_argument("--config", default="/etc/sbox-dash/config.toml")
    parser.add_argument("--sample-data", help="read this directory instead of the system; actions are not run")
    args = parser.parse_args(argv)
    try:
        config = load_config(Path(args.config))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        print(f"sbox-dash: cannot read {args.config}: {exc}", file=sys.stderr)
        return 2
    here = Path(__file__).resolve().parent
    page_path = Path(config.get("paths", {}).get("page", here / "static" / "index.html"))
    if not page_path.is_absolute():
        page_path = here / page_path
    if args.sample_data:
        adapter: Adapter = SampleAdapter(Path(args.sample_data), config.get("paths", {}))
    else:
        adapter = Adapter(config.get("paths", {}))
    dash = Dashboard(config, adapter, page_path.read_text())
    server_cfg = config.get("server", {})
    listen, port = str(server_cfg.get("listen", "127.0.0.1")), int(server_cfg.get("port", 8333))
    if listen not in ("127.0.0.1", "::1", "localhost"):
        print("sbox-dash: refusing to listen on anything but the loopback address", file=sys.stderr)
        return 2
    Handler.dash = dash

    class _Server(http.server.ThreadingHTTPServer):
        address_family = socket.AF_INET6 if ":" in listen else socket.AF_INET

    httpd = _Server((listen, port), Handler)
    httpd.daemon_threads = True

    def shutdown(_signum: int, _frame: object) -> None:
        # shutdown() waits for serve_forever() to return on the main thread.
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, shutdown)
    stop = threading.Event()
    threading.Thread(target=samplers, args=(dash, stop), daemon=True).start()
    print(f"sbox-dash: listening on http://{listen}:{port}{dash.base_path}/"
          f"{' (sample data)' if args.sample_data else ''}", file=sys.stderr, flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
