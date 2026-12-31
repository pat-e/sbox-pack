#!/usr/bin/env python3
"""App logins: single sign-on behind nginx, or the master user's login
(sbox_app_login, sbox_app_sso).

sbox-pack runs this as the master user (runuser), so every file it writes in
~/docker stays the master's and a planted link cannot make root write
elsewhere. The password, or the bcrypt hash made from it by htpasswd, comes
on stdin, never as an argument (arguments are visible in the process list).

Subcommands (the containers that read these files are stopped meanwhile):
  qbittorrent-conf CONF USER          the WebUI user and PBKDF2 password hash
                                      in qBittorrent.conf (stdin: password)
  qbittorrent-savepath CONF PATH [--check]
                                      default save path PATH (incomplete:
                                      PATH/incomplete) unless the user set
                                      other paths; --check: exit 0 when a
                                      change is due, 3 when not
  qbittorrent-seeding CONF [--mem-mib N] [--storage hdd|hdd-raid|ssd] [--link-mbps N]
                                      seeding settings for a new qBittorrent,
                                      sized for N MiB of RAM, the disk type and
                                      the link speed (defaults 8192, hdd, 1000)
  qbittorrent-recommend CONF [--mem-mib N] [--storage hdd|hdd-raid|ssd] [--link-mbps N]
                                      read only: print what is worth changing
                                      in an existing qBittorrent.conf for
                                      ~/recommendations.txt (nothing when fine)
  sftpgo-loaddata JSON USER           write a temporary SFTPGo loaddata JSON
                                      for USER (random password nobody
                                      knows: the sign-in is OpenID Connect) so
                                      `sftpgo initprovider --loaddata-clean`
                                      creates or updates the record in SQLite
  sftpgo-login BASE USER              SFTPGo WebClient: test login of USER over
                                      HTTP (stdin: password); exit 0 when
                                      redirected to /web/client/files, 1 else
  syncthing-setup CONFIG_XML HOME [--first] [--check]
                                      no GUI login of its own (single sign-on);
                                      --first (first setup only): also
                                      insecureAdminAccess and new folders
                                      under HOME/sync; --check: exit 0 when a
                                      change is due, 3 when not
  syncthing-folders CONFIG_XML PREFIX list Syncthing folders pointing to
                                      PREFIX or inside it (label<TAB>path);
                                      exit 3 when none match
  qbittorrent-bypass CONF CIDR        login bypass for CIDR only (the gateway)
  arr-external BASE CONFIG_XML VER    Sonarr/Prowlarr trust the proxy's login
                                      (the API still needs its key)
  arr-rootfolder BASE CONFIG_XML VER PATH
                                      Sonarr: PATH as a root folder through
                                      its API, unless it has it already
                                      (exit 3); other root folders stay
  sabnzbd-arr BASE INI [HOME]         SABnzbd ready for Sonarr and Prowlarr
                                      through its API (key from sabnzbd.ini):
                                      with HOME its folders under
                                      HOME/usenet/sabnzbd, "sabnzbd" on its
                                      host_whitelist, the categories sonarr
                                      and prowlarr saved; exit 3 when all was
                                      so already
  nzbget-setup CONF HOME [--first MEM_MIB] [--check]
                                      NZBGet without a login of its own
                                      (single sign-on), its folders under
                                      HOME/usenet/nzbget where still the
                                      image's defaults, the categories sonarr
                                      and prowlarr; --first (new install
                                      only): also WriteBuffer, DirectUnpack,
                                      and ArticleCache and ParBuffer sized for
                                      MEM_MIB of server RAM; exit 3 when all
                                      was so already; --check: change nothing,
                                      exit 0 when a change is due
  nzbget-extensions-install BASE [--catalog URL] NAME...
                                      a running NZBGet (no login) downloads
                                      the extensions NAME from nzbgetcom's
                                      catalog itself; prints each installed
                                      NAME; exit 1 when one of them failed
  nzbget-enable-extensions CONF NAME...
                                      NZBGet stopped: NAME in Extensions, and
                                      each option of its manifest.json that
                                      nzbget.conf lacks, with the default;
                                      exit 3 when all was so already
  arr-clients-password BASE CONFIG_XML VER USER
                                      Sonarr/Prowlarr: the new password in
                                      their download clients that log in to
                                      qBittorrent or rTorrent (hosts
                                      qbittorrent, rtorrent) as USER (stdin:
                                      password); prints their names; exit 3
                                      when there is none
  jellyfin-wizard BASE USER           Jellyfin's first-start wizard with USER
                                      as admin (stdin: password); exit 3 when
                                      the wizard was already done
Exit codes: 0 ok, 1 error, 2 usage, 3 nothing to do (arr-rootfolder,
sabnzbd-arr, nzbget-setup, nzbget-enable-extensions, syncthing-folders,
arr-clients-password, jellyfin-wizard, --check).
"""

from __future__ import annotations

import base64
import hashlib
from http.client import HTTPException
from http.cookiejar import CookieJar
import ipaddress
import json
import os
import re
import secrets
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

# qBittorrent's own scheme (Utils::Password::PBKDF2): PBKDF2-HMAC-SHA512,
# 100 000 iterations, 16-byte salt, 64-byte key, stored as
# @ByteArray(<salt base64>:<key base64>).
QBT_ITERATIONS = 100_000
# SABnzbd's and NZBGet's categories for Sonarr's and Prowlarr's downloads
# (~/step_by_step_guide.txt names them).
USENET_CATEGORIES = ("sonarr", "prowlarr")
# This server's download clients as other containers reach them (Compose
# service names), whose login is the master user's.
MASTER_CLIENT_HOSTS = ("qbittorrent", "rtorrent")
# SABnzbd's folders: setting, the image's default (relative to /config,
# which only SABnzbd mounts), and the folder under ~/usenet/sabnzbd it gets
# instead, a path that is the same in every container with the master's home.
# Before migration 0047 sbox-pack set the same names under ~/Downloads.
SABNZBD_FOLDERS = (("download_dir", "Downloads/incomplete", "incomplete"),
                   ("complete_dir", "Downloads/complete", "complete"),
                   ("dirscan_dir", "", "import"))


# NZBGet's folders: option, the folder under ~/usenet/nzbget it gets, and the
# values that are not a choice of the user: linuxserver.io's defaults
# (/downloads is not mounted here) and NZBGet's own (MainDir is /config, which
# only NZBGet mounts). An empty InterDir is a choice: NZBGet then downloads
# straight into DestDir.
NZBGET_FOLDERS = (("DestDir", "complete", {"/downloads/completed", "${MainDir}/dst", "/config/dst", ""}),
                  ("InterDir", "incomplete", {"/downloads/intermediate", "${MainDir}/inter", "/config/inter"}),
                  ("NzbDir", "import", {"${MainDir}/nzb", "/config/nzb", ""}))
# The Extension Manager's own catalog (name and download URL of each official
# extension), and the only place an extension is downloaded from.
NZBGET_EXT_CATALOG = "https://raw.githubusercontent.com/nzbgetcom/nzbget-extensions/main/extensions.json"
NZBGET_EXT_URL_PREFIX = "https://github.com/nzbgetcom/"


def secret_from_stdin() -> str:
    value = sys.stdin.readline().rstrip("\r\n")
    if not value:
        sys.exit("applogin: nothing on stdin")
    return value


def write_atomic(path: Path, text: str) -> None:
    """Replace path keeping its mode; the new file is created 0600 first."""
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def qbt_hash(password: str) -> str:
    salt = secrets.token_bytes(16)
    key = hashlib.pbkdf2_hmac("sha512", password.encode(), salt, QBT_ITERATIONS, 64)
    return f"@ByteArray({base64.b64encode(salt).decode()}:{base64.b64encode(key).decode()})"


def qbittorrent_conf(text: str, user: str, value: str) -> str:
    """Set the WebUI user and password hash; every other line stays.

    qBittorrent 5 moves the web settings at its first start from
    [Preferences] (WebUI\\Username=...) into a [WebUI] section (Username=...)
    and records that in [Meta] MigrationVersion. So: into [WebUI] when that
    section exists, else into [Preferences] (the next start moves them).
    Old copies of the keys in the other place are dropped."""
    lines = text.splitlines()
    migrated = any(line.strip() == "[WebUI]" for line in lines)
    target = "[WebUI]" if migrated else "[Preferences]"
    if migrated:
        ours = [f"Username={user}", f'Password_PBKDF2="{value}"']
    else:
        ours = [f"WebUI\\Username={user}", f'WebUI\\Password_PBKDF2="{value}"']
    drop = {"[Preferences]": ("WebUI\\Username=", "WebUI\\Password_PBKDF2=", "WebUI\\Password_ha1="),
            "[WebUI]": ("Username=", "Password_PBKDF2=", "Password_ha1=")}
    out: list[str] = []
    section = None
    placed = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped
            out.append(line)
            if section == target and not placed:
                out.extend(ours)
                placed = True
            continue
        if section in drop and stripped.startswith(drop[section]):
            continue
        out.append(line)
    if not placed:
        out.extend(["", target, *ours])
    return "\n".join(out) + "\n"


# qBittorrent's save paths that are not a choice of the user: the image's
# defaults (no such mount here) and anything with "~" (qBittorrent does not
# expand it: "~/x" becomes /config/Downloads/~/x).
QBT_DEFAULT_PATHS = {"", "/downloads", "/downloads/incomplete", "/downloads/temp",
                     "/config/Downloads", "/config/Downloads/temp", "/config/Downloads/incomplete"}


def qbt_path_is_default(value: str) -> bool:
    return value.rstrip("/") in QBT_DEFAULT_PATHS or "~" in value


def qbittorrent_save_path(text: str, path: str) -> tuple[str, bool]:
    """Default save path PATH and incomplete path PATH/incomplete, unless the
    user chose other paths. After qBittorrent 5's first start the keys are
    [BitTorrent] Session\\DefaultSavePath / Session\\TempPath; before it,
    [Preferences] Downloads\\SavePath / Downloads\\TempPath."""
    lines = text.splitlines()
    migrated = any(line.strip() == "[BitTorrent]" for line in lines) or not any(
        line.strip() == "[Preferences]" for line in lines)
    section = "[BitTorrent]" if migrated else "[Preferences]"
    prefix = "Session\\" if migrated else "Downloads\\"
    wanted = {f"{prefix}{'DefaultSavePath' if migrated else 'SavePath'}": path, f"{prefix}TempPath": f"{path}/incomplete"}
    current: dict[str, str] = {}
    sec = None
    for line in lines:
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            sec = st
        elif sec == section and "=" in st:
            k, v = st.split("=", 1)
            current[k] = v
    todo = {k: v for k, v in wanted.items() if qbt_path_is_default(current.get(k, "")) and current.get(k) != v}
    if not todo:
        return text, False
    out: list[str] = []
    sec = None
    placed = False
    for line in lines:
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            sec = st
            out.append(line)
            if sec == section and not placed:
                out.extend(f"{k}={v}" for k, v in todo.items())
                placed = True
            continue
        if sec == section and "=" in st and st.split("=", 1)[0] in todo:
            continue
        out.append(line)
    if not placed:
        out.extend(["", section, *(f"{k}={v}" for k, v in todo.items())])
    return "\n".join(out) + "\n", True


# Seeding settings for a new qBittorrent install. Common to every server:
# Torrent Queueing off (the upstream image caps active torrents at 5), a large
# file pool, file preallocation, no UPnP/NAT-PMP. uTP stays enabled (the UDP
# peer port is open) and automatic torrent management off.
#
# The OS page cache stays on, next to a small disk cache of libtorrent 1.2
# (the :libtorrentv1 image sbox-pack ships). That cache is anonymous heap
# memory, and Debian 13's kernel (6.12, Multi-Gen LRU) swaps its cold parts to
# disk when it is large (DisableOSCache with gigabytes of it). The page cache
# uses the free RAM instead, is never swapped, and 63-sbox-vm.conf keeps the
# data waiting to be written small.
QBT_SEEDING_COMMON = {
    "[BitTorrent]": {
        "Session\\QueueingSystemEnabled": "false",
        "Session\\FilePoolSize": "5000",
        "Session\\CoalesceReadWrite": "true",
        "Session\\DiskIOReadMode": "EnableOSCache",
        "Session\\DiskIOWriteMode": "EnableOSCache",
        "Session\\DiskCacheTTL": "60",
        "Session\\SocketBacklogSize": "1000",
        "Session\\MultiConnectionsPerIp": "true",
        "Session\\PieceExtentAffinity": "true",
        "Session\\SuggestMode": "true",
        "Session\\Preallocation": "true",
    },
    "[Network]": {"PortForwardingEnabled": "false"},
}

# The keys that depend on (fast link, storage), in the order of QBT_TIER_KEYS.
# A hard disk gets few connections and upload slots, so busy swarms do not make
# it seek all the time; several disks in an array (hdd-raid) take more.
# RequestQueueSize is above qBittorrent's 500, which holds back fast peers.
# SocketSend/ReceiveBufferSize stay unset (0): the kernel's TCP autotuning
# (61-sbox-net-buffers.conf) sizes the sockets.
QBT_TIER_KEYS = ("DiskQueueSize", "AsyncIOThreadsCount", "SendBufferLowWatermark",
                 "SendBufferWatermark", "SendBufferWatermarkFactor", "RequestQueueSize",
                 "MaxConnections", "MaxConnectionsPerTorrent", "MaxUploads", "MaxUploadsPerTorrent",
                 "ConnectionSpeed")
QBT_TIERS = {
    (False, "hdd"): (16777216, 4, 3072, 10240, 150, 2000, 500, 100, 60, 15, 50),
    (False, "hdd-raid"): (67108864, 8, 3072, 16384, 150, 4000, 750, 150, 100, 25, 50),
    (False, "ssd"): (67108864, 12, 5120, 20480, 200, 4000, 1000, 200, 100, 25, 50),
    (True, "hdd"): (67108864, 4, 3072, 16384, 250, 4000, 800, 150, 120, 30, 100),
    (True, "hdd-raid"): (67108864, 8, 3072, 16384, 250, 8000, 1000, 200, 180, 40, 100),
    (True, "ssd"): (134217728, 16, 5120, 32768, 300, 10000, 2000, 300, 300, 100, 150),
}
QBT_FAST_LINK_MBPS = 2500


def qbittorrent_cache_mib(mem_mib: int) -> int:
    """libtorrent's disk cache in MiB, by RAM (MemTotal is a little under the
    nominal size). Small on purpose: see QBT_SEEDING_COMMON."""
    if mem_mib >= 14000:
        return 512
    if mem_mib >= 3500:
        return 256
    return 128


def qbittorrent_seeding_profile(mem_mib: int = 8192, storage: str = "hdd",
                                link_mbps: int = 1000) -> dict[str, dict[str, str]]:
    """The settings for a server with this RAM, disk type and link speed."""
    profile = {section: dict(keys) for section, keys in QBT_SEEDING_COMMON.items()}
    session = profile["[BitTorrent]"]
    session["Session\\DiskCacheSize"] = str(qbittorrent_cache_mib(mem_mib))
    tier = QBT_TIERS[(link_mbps >= QBT_FAST_LINK_MBPS, storage)]
    for key, value in zip(QBT_TIER_KEYS, tier, strict=True):
        session[f"Session\\{key}"] = str(value)
    return profile


def qbittorrent_seeding(text: str, mem_mib: int = 8192, storage: str = "hdd", link_mbps: int = 1000) -> str:
    """qbittorrent_seeding_profile() into qBittorrent.conf; every other line stays.

    Only for a new qBittorrent (install/qbittorrent.sh decides): qBittorrent
    writes these keys with its defaults at its first stop, so a key that is
    there says nothing about the user's choice. Run while it is stopped."""
    profile = qbittorrent_seeding_profile(mem_mib, storage, link_mbps)
    lines = text.splitlines()
    out: list[str] = []
    sec = None
    done: set[str] = set()
    for line in lines:
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            sec = st
            out.append(line)
            if sec in profile and sec not in done:
                out.extend(f"{k}={v}" for k, v in profile[sec].items())
                done.add(sec)
            continue
        if sec in profile and "=" in st and st.split("=", 1)[0] in profile[sec]:
            continue
        out.append(line)
    for sec, keys in profile.items():
        if sec not in done:
            out.extend(["", sec, *(f"{k}={v}" for k, v in keys.items())])
    return "\n".join(out) + "\n"


def _qbt_int(value: str | None) -> int | None:
    if value is None or not re.fullmatch(r"-?[0-9]+", value.strip()):
        return None
    return int(value)


def qbittorrent_recommend(text: str, mem_mib: int = 8192, storage: str = "hdd", link_mbps: int = 1000) -> str:
    """The qBittorrent entry of ~/recommendations.txt (without its number) for
    a qBittorrent.conf, or "" when nothing is worth changing. Only settings
    that cost a lot are named; other values are the user's choice."""
    current: dict[str, str] = {}
    section = None
    for line in text.splitlines():
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            section = st
        elif section == "[BitTorrent]" and "=" in st:
            key, value = st.split("=", 1)
            current[key.removeprefix("Session\\")] = value
    wanted = {k.removeprefix("Session\\"): v
              for k, v in qbittorrent_seeding_profile(mem_mib, storage, link_mbps)["[BitTorrent]"].items()}

    def point(keys: list[str], why: str) -> str:
        lines = ["Set in [BitTorrent]:", *(f"Session\\{k}={wanted[k]}" for k in keys), *why.split("\n")]
        return "   - " + "\n     ".join(lines)

    points: list[str] = []
    cache = _qbt_int(current.get("DiskCacheSize"))
    # A missing DiskIO*Mode is qBittorrent's default, EnableOSCache. A missing
    # or negative (Auto) DiskCacheSize lets the cache grow with the RAM.
    if ("DisableOSCache" in (current.get("DiskIOReadMode"), current.get("DiskIOWriteMode"))
            or cache is None or not 0 < cache <= 1024):
        points.append(point(["DiskIOReadMode", "DiskIOWriteMode", "DiskCacheSize", "DiskCacheTTL"],
                            "A large or Auto disk cache is swapped to disk by Debian 13's kernel (MGLRU);\n"
                            "the system's cache uses free RAM without swapping (limits: 63-sbox-vm.conf)."))
    if current.get("CoalesceReadWrite", "").lower() != "true":
        points.append(point(["CoalesceReadWrite"], "Small reads and writes are joined into fewer, larger ones."))
    queue = _qbt_int(current.get("DiskQueueSize"))
    if queue is None or queue < 16 * 1024 * 1024:
        points.append(point(["DiskQueueSize"],
                            "Room for data waiting to be written; a small queue slows downloads."))
    if storage in ("hdd", "hdd-raid"):
        unlimited = [k for k in ("MaxConnections", "MaxConnectionsPerTorrent", "MaxUploads", "MaxUploadsPerTorrent")
                     if _qbt_int(current.get(k)) == -1]
        if unlimited:
            points.append(point(unlimited, "Without a limit, busy swarms keep hard disks seeking all the time."))
    if not points:
        return ""
    return "\n".join([
        "qBittorrent: ~/docker/qbittorrent/qBittorrent/qBittorrent.conf",
        *points,
        "   Change these in qBittorrent's WebUI (Tools > Options > Connection / Advanced),",
        "   or stop it first (cd ~/docker && docker compose stop qbittorrent), edit",
        "   qBittorrent.conf and start it again (docker compose start qbittorrent):",
        "   qBittorrent overwrites qBittorrent.conf when it stops.",
    ])


def syncthing_setup(text: str, home: str, first: bool = False) -> tuple[str, bool]:
    """Configure Syncthing for sbox-pack; returns (text, changed).

    Always removes Syncthing's own GUI login (nginx handles authentication).

    When first=True (initial setup only, tracked by adjusted.txt):
    - sets <insecureAdminAccess>true to hide the no-password warning;
    - sets default folder path to HOME/sync (since ~ resolves to /config).
    """
    root = ET.fromstring(text)
    gui = root.find("gui")
    if gui is None:
        raise SystemExit("applogin: config.xml has no <gui> section")
    changed = False
    for tag in ("user", "password"):
        for node in gui.findall(tag):
            gui.remove(node)
            changed = True
    if first:
        node = gui.find("insecureAdminAccess")
        if node is None:
            node = ET.SubElement(gui, "insecureAdminAccess")
        if node.text != "true":
            node.text = "true"
            changed = True
        folder = root.find("defaults/folder")
        want = f"{home.rstrip('/')}/sync"
        if folder is not None and folder.get("path") != want:
            folder.set("path", want)
            changed = True
    if not changed:
        return text, False
    return ET.tostring(root, encoding="unicode") + "\n", True


def syncthing_folders_under(text: str, prefix: str) -> list[tuple[str, str]]:
    """Return (label_or_id, norm_path) for every Syncthing <folder> pointing to
    PREFIX or anywhere inside it. Invalid XML returns an empty list."""
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        return []
    target = os.path.normpath(prefix)
    found: list[tuple[str, str]] = []
    for folder in root.findall("folder"):
        raw = (folder.get("path") or "").strip()
        if not raw.startswith("/"):
            continue
        norm = os.path.normpath(raw)
        if norm == target or norm.startswith(target + "/"):
            label = " ".join((folder.get("label") or folder.get("id") or "").split())
            found.append((label, norm))
    return found


def qbittorrent_bypass(text: str, cidr: str) -> str:
    """[WebUI] bypass of qBittorrent's login for CIDR only (the Docker
    gateway nginx's requests arrive from); every other key stays."""
    lines = text.splitlines()
    ours = ["AuthSubnetWhitelistEnabled=true", f"AuthSubnetWhitelist={cidr}"]
    drop = ("AuthSubnetWhitelistEnabled=", "AuthSubnetWhitelist=")
    out: list[str] = []
    section = None
    placed = False
    for line in lines:
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            section = st
            out.append(line)
            if section == "[WebUI]" and not placed:
                out.extend(ours)
                placed = True
            continue
        if section == "[WebUI]" and st.startswith(drop):
            continue
        out.append(line)
    if not placed:
        out.extend(["", "[WebUI]", *ours])
    return "\n".join(out) + "\n"


def sftpgo_loaddata(user: str, password: str | None = None) -> str:
    """Render a temporary SFTPGo loaddata JSON for `sftpgo initprovider
    --loaddata-mode 0 --loaddata-clean`: USER's records only (mode 0 adds or
    updates them in sftpgo.db and leaves shares and everything else intact).
    SFTPGo signs users in through Authelia (OpenID Connect), which needs the
    user record to exist but no password; PASSWORD defaults to a random one
    nobody ever sees, so the password form cannot open it (a record from
    before OpenID Connect gets its old password replaced). An admin record
    must exist as well, or SFTPGo redirects every page to its first-admin
    setup; WebAdmin and the REST API are off, and its password is random too.
    filters.web_client hides what Authelia replaces (SFTPGo's own 2FA,
    password change/reset, SSH key, TLS certificate and API key auth: SFTP,
    FTP, WebDAV and the REST API are off). SFTPGo refuses mfa-disabled while
    the user has its own TOTP on, so totp_config.enabled is set false first
    (the same loaddata run updates both)."""
    payload = {
        "admins": [{
            "username": user,
            "password": secrets.token_urlsafe(48),
            "status": 1,
            "permissions": ["*"],
        }],
        "users": [{
            "username": user,
            "password": password if password is not None else secrets.token_urlsafe(48),
            "status": 1,
            "home_dir": "/srv/home",
            "permissions": {"/": ["*"]},
            "filters": {
                "totp_config": {"enabled": False},
                "web_client": [
                    "mfa-disabled",
                    "password-change-disabled",
                    "password-reset-disabled",
                    "publickey-change-disabled",
                    "tls-cert-change-disabled",
                    "api-key-auth-change-disabled",
                ],
            },
        }],
    }
    return json.dumps(payload) + "\n"


def sftpgo_login(base: str, user: str, password: str) -> int:
    """Verify SFTPGo WebClient accepts USER + password via its CSRF login form.
    Returns 0 when POST /web/client/login redirects to .../files, else 1."""
    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
            return None

    jar = CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), _NoRedirect())
    login_url = base.rstrip("/") + "/web/client/login"
    try:
        with opener.open(login_url, timeout=30) as resp:
            html = resp.read().decode("utf-8", errors="replace")
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, OSError) as exc:
        print(f"applogin: SFTPGo login page request failed: {exc}", file=sys.stderr)
        return 1
    match = re.search(r'name="_form_token"\s+value="([^"]+)"', html)
    if not match:
        print("applogin: SFTPGo login page has no _form_token", file=sys.stderr)
        return 1
    body = urllib.parse.urlencode({
        "_form_token": match.group(1),
        "username": user,
        "password": password,
    }).encode("utf-8")
    req = urllib.request.Request(
        login_url,
        method="POST",
        data=body,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    try:
        with opener.open(req, timeout=30):
            print("applogin: SFTPGo rejected the login (no redirect)", file=sys.stderr)
            return 1
    except urllib.error.HTTPError as exc:
        loc = exc.headers.get("Location", "") if exc.headers else ""
        code = exc.code
        exc.close()
        if code in (302, 303) and loc.rstrip("/").endswith("/web/client/files"):
            return 0
        print(f"applogin: SFTPGo answered {code} (Location: {loc})", file=sys.stderr)
        return 1
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        print(f"applogin: SFTPGo login POST failed: {exc}", file=sys.stderr)
        return 1


def http(method: str, url: str, body: Any = None, headers: dict[str, str] | None = None,
         timeout: int = 30) -> tuple[int, Any]:
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, method=method, data=data,
                                 headers={"Content-Type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            try:
                return resp.status, json.loads(raw) if raw.strip() else None
            except ValueError:
                return resp.status, None
    except urllib.error.HTTPError as exc:
        return exc.code, None
    except (urllib.error.URLError, TimeoutError, OSError):
        return 0, None


def arr_key(config_xml: Path) -> dict[str, str]:
    """The API key header of a Sonarr/Prowlarr, from its config.xml."""
    found = re.search(r"<ApiKey>([^<]+)</ApiKey>", config_xml.read_text(encoding="utf-8"))
    if not found:
        raise SystemExit(f"applogin: no API key in {config_xml}")
    return {"X-Api-Key": found.group(1)}


def arr_external(base: str, config_xml: Path, ver: str) -> None:
    """Sonarr/Prowlarr trust the login of the proxy in front of them
    ("External"); their API still needs the API key."""
    key = arr_key(config_xml)
    code, host = http("GET", f"{base}/api/{ver}/config/host", headers=key)
    if code != 200 or not isinstance(host, dict):
        raise SystemExit(f"applogin: GET config/host answered {code}")
    host.update(authenticationMethod="external", authenticationRequired="enabled")
    for k in ("password", "passwordConfirmation"):
        host.pop(k, None)
    code, new = http("PUT", f"{base}/api/{ver}/config/host/{host['id']}", host, headers=key)
    if code not in (200, 202) or not isinstance(new, dict) or str(new.get("authenticationMethod")).lower() != "external":
        raise SystemExit(f"applogin: PUT config/host answered {code}")


def arr_rootfolder(base: str, config_xml: Path, ver: str, path: str) -> int:
    """Add PATH to Sonarr's root folders (Settings > Media Management); 3 if it is there."""
    key = arr_key(config_xml)
    code, folders = http("GET", f"{base}/api/{ver}/rootfolder", headers=key)
    if code != 200 or not isinstance(folders, list):
        raise SystemExit(f"applogin: GET rootfolder answered {code}")
    want = path.rstrip("/")
    if any(isinstance(f, dict) and str(f.get("path", "")).rstrip("/") == want for f in folders):
        return 3
    code, new = http("POST", f"{base}/api/{ver}/rootfolder", {"path": want}, headers=key)
    if code not in (200, 201) or not isinstance(new, dict):
        raise SystemExit(f"applogin: POST rootfolder {want} answered {code}")
    return 0


def arr_clients_password(base: str, config_xml: Path, ver: str, user: str, password: str) -> int:
    """Sonarr/Prowlarr: PASSWORD for the download clients that log in to
    this server's qBittorrent or rTorrent as USER. Saved with forceSave
    (without the app's connection test: the client may just be restarting).
    Prints the clients' names; 3 when there is none."""
    key = arr_key(config_xml)
    code, clients = http("GET", f"{base}/api/{ver}/downloadclient", headers=key)
    if code != 200 or not isinstance(clients, list):
        raise SystemExit(f"applogin: GET downloadclient answered {code}")
    changed = 0
    for client in clients:
        if not isinstance(client, dict):
            continue
        fields = {f.get("name"): f for f in client.get("fields", []) if isinstance(f, dict)}
        host = str(fields.get("host", {}).get("value") or "").strip().lower()
        if host not in MASTER_CLIENT_HOSTS or fields.get("username", {}).get("value") != user or "password" not in fields:
            continue
        fields["password"]["value"] = password
        code, _ = http("PUT", f"{base}/api/{ver}/downloadclient/{client['id']}?forceSave=true", client, headers=key)
        if code not in (200, 202):
            raise SystemExit(f"applogin: PUT downloadclient {client.get('name')!r} answered {code}")
        print(client.get("name"))
        changed += 1
    return 0 if changed else 3


def nzbget_cache_mb(mem_mib: int) -> int:
    """NZBGet's ArticleCache and ParBuffer (MB each) for a server with
    mem_mib MiB of RAM. The limits sit a little under 10 and 4 GB: MemTotal is
    less than the installed RAM (firmware and kernel reservations)."""
    if mem_mib >= 9800:
        return 500
    if mem_mib >= 3800:
        return 250
    return 100


def _nzbget_option(line: str) -> tuple[str, str] | None:
    """(option name in lowercase, value) of an nzbget.conf line; None for a
    comment or any other line."""
    found = re.match(r"\s*([^#=\s][^=]*?)\s*=(.*)$", line)
    return (found.group(1).lower(), found.group(2).strip()) if found else None


def nzbget_setup(text: str, home: str, first_mem_mib: int | None = None) -> tuple[str, bool]:
    """nzbget.conf (Option=value lines) for sbox-pack; returns (text, changed).

    - ControlUsername and ControlPassword empty: NZBGet then asks for no login
      (Authelia guards /nzbget/; Sonarr and Prowlarr reach it on the Compose
      network). A missing line would mean NZBGet's built-in default login;
    - NZBGET_FOLDERS under HOME/usenet/nzbget, only where still a default (a
      missing line is NZBGet's default as well). MainDir stays /config, so the
      queue, scripts and logs stay in ~/docker/nzbget;
    - the categories sonarr and prowlarr when missing, numbered after the
      highest one there and placed behind it;
    - only with first_mem_mib (a new install; later the values are the
      user's): WriteBuffer, ArticleCache and ParBuffer (nzbget_cache_mb),
      DirectUnpack, ContinuePartial=no and AppendCategoryDir=no. DirectRename
      keeps NZBGet's default.
    Comments and every other line stay. Option names are case-insensitive,
    and the last line of an option counts, as NZBGet reads the file."""
    lines = text.splitlines()
    current = dict(o for o in map(_nzbget_option, lines) if o)
    wanted = {"ControlUsername": "", "ControlPassword": ""}
    for name, sub, defaults in NZBGET_FOLDERS:
        value = current.get(name.lower())
        if value is None or value.rstrip("/") in defaults:
            wanted[name] = f"{home.rstrip('/')}/usenet/nzbget/{sub}"
    if first_mem_mib is not None:
        cache = str(nzbget_cache_mb(first_mem_mib))
        wanted.update(WriteBuffer="1024", ArticleCache=cache, ParBuffer=cache,
                      DirectUnpack="yes", ContinuePartial="no", AppendCategoryDir="no")
    todo = {name.lower(): f"{name}={value}" for name, value in wanted.items() if current.get(name.lower()) != value}

    out: list[str] = []
    placed: set[str] = set()
    names: set[str] = set()
    highest = 0  # the highest category number
    behind = 0  # where the new categories go: behind the last category line
    for line in lines:
        opt = _nzbget_option(line)
        if opt and opt[0] in todo:
            if opt[0] not in placed:
                out.append(todo[opt[0]])
                placed.add(opt[0])
            continue
        out.append(line)
        category = re.fullmatch(r"category(\d+)\.(\w+)", opt[0]) if opt else None
        if opt and category:
            behind = len(out)
            highest = max(highest, int(category.group(1)))
            if category.group(2) == "name":
                names.add(opt[1].lower())
    out.extend(line for key, line in todo.items() if key not in placed)

    new: list[str] = []
    for cat in USENET_CATEGORIES:
        if cat not in names:
            highest += 1
            new += [f"Category{highest}.Name={cat}", f"Category{highest}.DestDir=", f"Category{highest}.Unpack=yes",
                    f"Category{highest}.Extensions=", f"Category{highest}.Aliases="]
    if not todo and not new:
        return text, False
    behind = behind or len(out)
    return "\n".join([*out[:behind], *new, *out[behind:]]) + "\n", True


def nzbget_extension_url_ok(url: str) -> bool:
    """True for a plain download URL below NZBGET_EXT_URL_PREFIX. No "." or
    ".." segments, escapes or query: they could lead out of nzbgetcom."""
    if not url.startswith(NZBGET_EXT_URL_PREFIX):
        return False
    parts = url[len(NZBGET_EXT_URL_PREFIX):].split("/")
    return all(re.fullmatch(r"[A-Za-z0-9._+-]+", part) and part not in (".", "..") for part in parts)


def nzbget_catalog(url: str) -> dict[str, str]:
    """Name and download URL of the extensions in the catalog at url."""
    try:
        with urllib.request.urlopen(url, timeout=20) as resp:
            entries = json.loads(resp.read(1_000_000))
    except (OSError, HTTPException, ValueError) as exc:
        raise SystemExit(f"applogin: could not read NZBGet's extension catalog {url}: {exc}") from None
    if not isinstance(entries, list):
        raise SystemExit(f"applogin: NZBGet's extension catalog {url} is not a list")
    return {str(e.get("name")): str(e.get("url")) for e in entries if isinstance(e, dict)}


def nzbget_extensions_install(base: str, catalog_url: str, names: list[str]) -> int:
    """Have the running NZBGet at base download and unpack the extensions
    (its downloadextension method, as the Extension Manager's button does), so
    the files are the container user's. Prints each installed name; 1 when one
    of them is missing."""
    catalog = nzbget_catalog(catalog_url)

    def rpc(method: str, *params: Any) -> Any:
        """The method's result; else NZBGet's error, or the HTTP status."""
        # A download takes a while on a slow line.
        code, data = http("POST", f"{base}/jsonrpc", {"method": method, "params": list(params)}, timeout=120)
        if code != 200 or not isinstance(data, dict):
            return f"HTTP {code}"
        return data.get("error") or data.get("result")

    installed = 0
    for name in names:
        url = catalog.get(name)
        if url is None:
            print(f"applogin: NZBGet: {name} is not in the extension catalog", file=sys.stderr)
        elif not nzbget_extension_url_ok(url):
            print(f"applogin: NZBGet: {name}: refused the download URL {url!r} (not {NZBGET_EXT_URL_PREFIX})",
                  file=sys.stderr)
        else:
            result = rpc("downloadextension", url, name)
            if result is True:
                print(name, flush=True)
                installed += 1
            else:
                print(f"applogin: NZBGet could not install {name}: {result}", file=sys.stderr)
    if installed:
        rpc("loadextensions", True)
    return 0 if installed == len(names) else 1


def nzbget_option_defaults(manifest: Path) -> list[tuple[str, str]]:
    """The options of an extension's manifest.json with their defaults, as
    nzbget.conf writes them."""
    try:
        options = json.loads(manifest.read_text(encoding="utf-8"))["options"]
        out: list[tuple[str, str]] = []
        for option in options:
            name, value = option["name"], option["value"]
            if isinstance(value, float) and value.is_integer():
                value = int(value)
            # A line break would add a line of its own to nzbget.conf.
            if (not re.fullmatch(r"\w+", name) or not isinstance(value, (str, int, float))
                    or len(str(value).splitlines()) > 1 or str(value).endswith(("\n", "\r"))):
                raise ValueError(f"bad option {name!r}")
            out.append((name, str(value)))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise SystemExit(f"applogin: could not read {manifest}: {exc}") from None
    return out


def nzbget_enable_extensions(text: str, names: list[str],
                             defaults: dict[str, list[tuple[str, str]]] | None = None) -> tuple[str, bool]:
    """nzbget.conf with the extensions enabled; returns (text, changed).

    - Extensions lists names after those already there (no duplicates; the
      last Extensions line counts, as for every option);
    - defaults (extension: option, value): NAME:Option=value for each option
      the file lacks, as the web UI's "Save all changes" writes them. NZBGet
      passes an extension only the options in nzbget.conf, none of the
      manifest's defaults (ExtendedUnpacker then fails every download)."""
    lines = text.splitlines()
    current = dict(o for o in map(_nzbget_option, lines) if o)
    enabled = [n.strip() for n in re.split(r"[,;]", current.get("extensions", "")) if n.strip()]
    have = {n.lower() for n in enabled}
    missing: list[str] = []
    for name in names:
        if name.lower() not in have:
            have.add(name.lower())
            missing.append(name)
    add = [f"{ext}:{option}={value}" for ext, options in (defaults or {}).items()
           for option, value in options if f"{ext}:{option}".lower() not in current]
    if not missing and not add:
        return text, False
    if missing:
        line_new = f"Extensions={', '.join(enabled + missing)}"
        out: list[str] = []
        placed = False
        for line in lines:
            opt = _nzbget_option(line)
            if opt and opt[0] == "extensions":
                if not placed:
                    out.append(line_new)
                    placed = True
                continue
            out.append(line)
        if not placed:
            out.append(line_new)
        lines = out
    return "\n".join([*lines, *add]) + "\n", True


def sabnzbd_folders(misc: dict[str, Any], home: str) -> dict[str, str]:
    """The folder settings to change (setting: new path): each one still at
    the image's default or at sbox-pack's earlier HOME/Downloads/<sub>. Any
    other path is the user's choice and stays."""
    home = home.rstrip("/")
    return {key: f"{home}/usenet/sabnzbd/{sub}" for key, default, sub in SABNZBD_FOLDERS
            if str(misc.get(key) or "").rstrip("/") in (default, f"{home}/Downloads/{sub}")}


def sabnzbd_arr(base: str, ini: Path, home: str = "") -> int:
    """Configure SABnzbd for Sonarr and Prowlarr (host sabnzbd:8080,
    categories sonarr and prowlarr); returns 3 if already configured. Three steps:
    - with HOME: its folders under HOME/usenet/sabnzbd (incomplete, complete,
      and import as the watched folder) instead of the image's defaults under
      /config, which Sonarr cannot see ("download client SABnzbd places
      downloads in /config/Downloads/complete but this directory does not
      appear to exist inside the container"). Only a folder still at the
      image's default or at sbox-pack's earlier HOME/Downloads changes
      (sabnzbd_folders); the temporary one not while downloads are queued
      (SABnzbd allows that only with an empty queue);
    - SABnzbd refuses a request whose Host is a name not on its
      host_whitelist (against DNS rebinding; an address is always fine), so
      "sabnzbd" goes on the list next to the names already there;
    - a fresh SABnzbd holds its default categories (movies, tv, ...) only in
      memory until something lists them (mode=get_cats), and its get_config,
      which Sonarr's "Test" reads, shows none before: Sonarr then says
      "Category does not exist". get_cats saves them; then "sonarr" and
      "prowlarr" are created when missing (folders and settings: SABnzbd's
      defaults), each with the next free order number. That number is not
      only for the list: SABnzbd writes sabnzbd.ini only when an option
      changed, and a category given just a name changes none (ConfigCat
      leaves CFG_MODIFIED alone), so it lived in memory only and was gone
      after the next restart (seen on a fresh server: install, reboot,
      no sonarr/prowlarr). A category the API lists but sabnzbd.ini lacks
      (from that) gets a new order number too, which saves it."""
    found = re.search(r"^api_key\s*=\s*([0-9A-Za-z]{16,64})\s*$", ini.read_text(encoding="utf-8"), re.M)
    if not found:
        raise SystemExit(f"applogin: no API key in {ini}")

    def call(mode: str, **params: str) -> Any:
        query = urllib.parse.urlencode({"mode": mode, **params, "output": "json", "apikey": found.group(1)})
        try:
            code, data = http("GET", f"{base}/api?{query}")
        except ValueError:  # "API Key Incorrect" and other plain-text refusals
            code, data = 0, None
        if code != 200 or not isinstance(data, dict):
            raise SystemExit(f"applogin: SABnzbd {mode} answered {code}")
        return data

    def whitelist(mode: str, **params: str) -> list[str]:
        names = call(mode, section="misc", keyword="host_whitelist", **params).get("config", {}).get("misc", {})
        names = names.get("host_whitelist") if isinstance(names, dict) else None
        if not isinstance(names, list):
            raise SystemExit(f"applogin: SABnzbd {mode} host_whitelist: no list")
        return [str(n).strip().lower() for n in names if str(n).strip()]

    def categories() -> list[dict[str, Any]]:
        cats = call("get_config", section="categories").get("config", {}).get("categories")
        return [c for c in cats if isinstance(c, dict)] if isinstance(cats, list) else []

    def saved_categories() -> list[str]:
        return [str(c.get("name")) for c in categories()]

    def written_categories() -> set[str]:
        # The [[name]] subsections of [categories] in sabnzbd.ini (ConfigObj
        # format), lowercase as SABnzbd writes them.
        names: set[str] = set()
        inside = False
        for line in ini.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line.startswith("[[") and line.endswith("]]"):
                if inside:
                    names.add(line[2:-2].strip().lower())
            elif line.startswith("[") and line.endswith("]"):
                inside = line == "[categories]"
        return names

    ready = True
    if home:
        misc = call("get_config", section="misc").get("config", {}).get("misc", {})
        queued = int(call("queue", limit="1").get("queue", {}).get("noofslots_total") or 0)
        for key, want in sabnzbd_folders(misc, home).items():
            if key == "download_dir" and queued:
                print(f"applogin: SABnzbd: {key} stays {misc.get(key)!r} while downloads are queued; once the queue"
                      f" is empty, set it to {want} (Config > Folders)", file=sys.stderr)
                continue
            ready = False
            call("set_config", section="misc", keyword=key, value=want)
            got = call("get_config", section="misc", keyword=key).get("config", {}).get("misc", {}).get(key)
            if str(got).rstrip("/") != want:
                raise SystemExit(f"applogin: SABnzbd did not keep {key} = {want} ({got!r})")
    names = whitelist("get_config")
    if "sabnzbd" not in names:
        ready = False
        if "sabnzbd" not in whitelist("set_config", value=",".join([*names, "sabnzbd"])):
            raise SystemExit("applogin: SABnzbd did not keep sabnzbd on its host_whitelist")
    saved = saved_categories()
    if not saved:
        ready = False
        call("get_cats")
        saved = saved_categories()
    written = written_categories()
    for cat in USENET_CATEGORIES:
        if cat not in saved or cat not in written:
            ready = False
            # Max over all categories, this one included: always a change.
            order = max((int(c.get("order") or 0) for c in categories()), default=0) + 1
            call("set_config", section="categories", keyword=cat, name=cat, order=str(order))
    written = written_categories()
    missing = [c for c in USENET_CATEGORIES if c not in saved_categories() or c not in written]
    if missing:
        raise SystemExit(f"applogin: SABnzbd did not keep (or did not save to {ini.name}) the categories {missing}")
    return 3 if ready else 0


def jellyfin_wizard(base: str, user: str, password: str) -> int:
    code, info = http("GET", f"{base}/System/Info/Public")
    if code != 200 or not isinstance(info, dict):
        raise SystemExit(f"applogin: Jellyfin answered {code}")
    if info.get("StartupWizardCompleted"):
        return 3
    # The order matters: completing the wizard without the user step would
    # leave Jellyfin's default user without a password.
    steps: list[tuple[str, str, Any]] = [
        ("GET", "Startup/User", None),
        ("POST", "Startup/User", {"Name": user, "Password": password}),
        ("POST", "Startup/RemoteAccess", {"EnableRemoteAccess": True, "EnableAutomaticPortMapping": False}),
    ]
    for method, path, body in steps:
        code, _ = http(method, f"{base}/{path}", body)
        if code not in (200, 204):
            raise SystemExit(f"applogin: Jellyfin {method} {path} answered {code}; the wizard is not finished")
    code, _ = http("POST", f"{base}/Startup/Complete")
    if code not in (200, 204):
        raise SystemExit(f"applogin: Jellyfin Startup/Complete answered {code}")
    return 0


def _valid_ipv4_host_cidr(text: str) -> bool:
    try:
        net = ipaddress.IPv4Network(text, strict=True)
    except ValueError:
        return False
    return "/" in text and net.prefixlen == 32


def _nzbget_options(rest: list[str]) -> tuple[int | None, bool] | None:
    """nzbget-setup's [--first MEM_MIB] [--check] as (MEM_MIB or None,
    check); None for anything else."""
    check = rest[-1:] == ["--check"]
    if check:
        rest = rest[:-1]
    if not rest:
        return None, check
    if len(rest) == 2 and rest[0] == "--first" and re.fullmatch(r"[0-9]+", rest[1]):
        return int(rest[1]), check
    return None


def _qbt_hardware(rest: list[str]) -> dict[str, Any] | None:
    """[--mem-mib N] [--storage hdd|hdd-raid|ssd] [--link-mbps N] as keyword arguments
    of qbittorrent_seeding_profile; None for anything else."""
    options: dict[str, Any] = {}
    if len(rest) % 2:
        return None
    for flag, value in zip(rest[::2], rest[1::2]):
        if flag == "--storage" and value in ("hdd", "hdd-raid", "ssd"):
            options["storage"] = value
        elif flag in ("--mem-mib", "--link-mbps") and re.fullmatch(r"[1-9][0-9]*", value):
            options["mem_mib" if flag == "--mem-mib" else "link_mbps"] = int(value)
        else:
            return None
    return options


def _extension_names(names: list[str]) -> bool:
    """True for one or more names that are safe as a folder of ScriptDir."""
    return bool(names) and all(re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]*", name) for name in names)


def main(argv: list[str]) -> int:
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, args = argv[0], argv[1:]
    if cmd == "qbittorrent-conf" and len(args) == 2:
        conf = Path(args[0])
        text = conf.read_text(encoding="utf-8") if conf.exists() else ""
        write_atomic(conf, qbittorrent_conf(text, args[1], qbt_hash(secret_from_stdin())))
    elif cmd == "qbittorrent-savepath" and len(args) in (2, 3) and args[2:] in ([], ["--check"]):
        conf = Path(args[0])
        text = conf.read_text(encoding="utf-8") if conf.exists() else ""
        new_text, changed = qbittorrent_save_path(text, args[1])
        if args[2:] == ["--check"]:
            return 0 if changed else 3
        if changed:
            write_atomic(conf, new_text)
    elif cmd == "qbittorrent-seeding" and args and (hardware := _qbt_hardware(args[1:])) is not None:
        conf = Path(args[0])
        write_atomic(conf, qbittorrent_seeding(conf.read_text(encoding="utf-8"), **hardware))
    elif cmd == "qbittorrent-recommend" and args and (hardware := _qbt_hardware(args[1:])) is not None:
        text = qbittorrent_recommend(Path(args[0]).read_text(encoding="utf-8", errors="replace"), **hardware)
        if text:
            print(text)
    elif cmd == "sftpgo-loaddata" and len(args) == 2:
        write_atomic(Path(args[0]), sftpgo_loaddata(args[1]))
    elif cmd == "sftpgo-login" and len(args) == 2:
        return sftpgo_login(args[0], args[1], secret_from_stdin())
    elif cmd == "syncthing-setup" and len(args) >= 2 and set(args[2:]) <= {"--first", "--check"}:
        conf = Path(args[0])
        new_text, changed = syncthing_setup(conf.read_text(encoding="utf-8"), args[1], "--first" in args[2:])
        if "--check" in args[2:]:
            return 0 if changed else 3
        if changed:
            write_atomic(conf, new_text)
    elif cmd == "syncthing-folders" and len(args) == 2 and args[1].startswith("/"):
        conf = Path(args[0])
        matches = syncthing_folders_under(conf.read_text(encoding="utf-8"), args[1]) if conf.exists() else []
        if not matches:
            return 3
        for label, path in matches:
            print(f"{label}\t{path}")
    elif cmd == "qbittorrent-bypass" and len(args) == 2 and _valid_ipv4_host_cidr(args[1]):
        conf = Path(args[0])
        write_atomic(conf, qbittorrent_bypass(conf.read_text(encoding="utf-8"), args[1]))
    elif cmd == "arr-external" and len(args) == 3:
        arr_external(args[0], Path(args[1]), args[2])
    elif cmd == "arr-rootfolder" and len(args) == 4 and args[3].startswith("/"):
        return arr_rootfolder(args[0], Path(args[1]), args[2], args[3])
    elif cmd == "sabnzbd-arr" and len(args) in (2, 3) and (len(args) == 2 or args[2].startswith("/")):
        return sabnzbd_arr(args[0], Path(args[1]), *args[2:])
    elif (cmd == "nzbget-setup" and len(args) >= 2 and args[1].startswith("/")
          and (options := _nzbget_options(args[2:])) is not None):
        conf = Path(args[0])
        first_mem_mib, check = options
        new_text, changed = nzbget_setup(conf.read_text(encoding="utf-8"), args[1], first_mem_mib)
        if not changed:
            return 3
        if not check:
            write_atomic(conf, new_text)
    elif cmd == "nzbget-extensions-install" and len(args) >= 2:
        base, rest = args[0], args[1:]
        catalog_url = NZBGET_EXT_CATALOG
        if rest[0] == "--catalog" and len(rest) >= 2:
            catalog_url, rest = rest[1], rest[2:]
        if not _extension_names(rest):
            print(__doc__, file=sys.stderr)
            return 2
        return nzbget_extensions_install(base, catalog_url, rest)
    elif cmd == "nzbget-enable-extensions" and len(args) >= 2 and _extension_names(args[1:]):
        conf = Path(args[0])
        # ScriptDir is ${MainDir}/scripts on a new config, next to nzbget.conf.
        defaults = {name: nzbget_option_defaults(conf.parent / "scripts" / name / "manifest.json") for name in args[1:]}
        new_text, changed = nzbget_enable_extensions(conf.read_text(encoding="utf-8"), args[1:], defaults)
        if not changed:
            return 3
        write_atomic(conf, new_text)
    elif cmd == "arr-clients-password" and len(args) == 4:
        return arr_clients_password(args[0], Path(args[1]), args[2], args[3], secret_from_stdin())
    elif cmd == "jellyfin-wizard" and len(args) == 2:
        return jellyfin_wizard(args[0], args[1], secret_from_stdin())
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
