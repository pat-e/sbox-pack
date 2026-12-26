# Public Ports

The `nftables` app opens only the ports below, and only for apps that are installed.

| Port | Protocol | App | Notes |
|---|---|---|---|
| `SBOX_SSH_PORT` | TCP | `base` | Current SSH port (plus pending port during a switch) |
| `80`, `443` | TCP | `nginx` | Port 80 serves ACME challenges and redirects to HTTPS |
| `21`, `40000–40100` | TCP | `vsftpd` | FTP control and passive data range |
| `51000` (`SBOX_WG_PORT`) | UDP | `wireguard` | WireGuard tunnel endpoint |
| `61963` | TCP | `rtorrent` | Peer port; published by Docker (above Linux ephemeral range `32768–60999`; DHT outbound-only) |
| `42181` | TCP, UDP | `qbittorrent` | Peer port; published by Docker |
| `22000` | TCP, UDP | `syncthing` | Sync port; published by Docker |
| `50000–50020` | TCP | `webircchat` | Passive (Reverse) DCC transfers; published by Docker |
| ICMP, ICMPv6 | — | `nftables` | Echo/MTU/unreachable (IPv4) and ICMPv6 (neighbour discovery, PMTU) |

Intentionally closed: Jellyfin `7359/udp`, Syncthing `21027/udp` (LAN discovery), and all services bound to `127.0.0.1`.

## Ephemeral port reservations

Linux's default ephemeral outbound port range (`32768–60999`) overlaps `vsftpd` (`40000–40100`), `qbittorrent` (`42181`), `webircchat` (`50000–50020`), and `wireguard` (`51000`). The `base` app installs `/etc/sysctl.d/62-sbox-reserved-ports.conf` (`net.ipv4.ip_local_reserved_ports = 40000-40100,42181,50000-50020,51000`, covering IPv4/IPv6 and TCP/UDP) so outbound host traffic never claims one of those ports during a container or service restart while still allowing explicit binds. A later drop-in such as `/etc/sysctl.d/99-local.conf` overrides the whole list (keep these ports in it if you add more).

## Docker DNAT & IPv6

Docker publishes container ports via DNAT rules that run before the host's `input` hook, bypassing host input filtering. That is why every container UI binds strictly to `127.0.0.1`, leaving only the explicit P2P/sync/DCC ports above exposed publicly (and only while each app's Compose profile is enabled). Container-to-container traffic is controlled separately by Docker networks ([network.md](network.md)).

When the host has a public IPv6 address and default route, `SBOX_DOCKER_IPV6=yes` is recorded in `/etc/sbox-pack/sbox.conf`. Docker then enables IPv6 on the Compose networks and exposes those same public container ports (`61963`, `42181`, `22000`, `50000–50020`) over IPv6 as well. Ports bound to `127.0.0.1` remain IPv4-loopback only.
