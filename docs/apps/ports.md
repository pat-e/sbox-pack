# Public ports

The firewall (`nftables` app) opens only these ports on the host, and only
for apps that are installed. A new public port needs a line here and the
maintainer's OK.

| Port | Proto | App | Notes |
|---|---|---|---|
| SSH port (`SBOX_SSH_PORT`) | tcp | base | the port sshd uses now, plus the one being switched to |
| 80, 443 | tcp | nginx | 80 only serves the ACME challenge and redirects |
| 21, 40000–40100 | tcp | vsftpd | control and passive range |
| 51000 (`SBOX_WG_PORT`) | udp | wireguard | |
| 61963 | tcp | rtorrent | peers; published by Docker, not through this firewall's input chain. Above Linux's ephemeral range (32768–60999). No UDP: DHT is on only for public torrents ("auto") and works outbound only |
| 42181 | tcp, udp | qbittorrent | published by Docker, not through this firewall's input chain |
| 22000 | tcp, udp | syncthing | published by Docker, as above |
| ICMP, ICMPv6 | – | – | ping, path MTU, IPv6 neighbour discovery |

Not opened: Jellyfin 7359/udp, Syncthing 21027/udp (LAN discovery), and every
service bound to 127.0.0.1.

Docker-published ports are DNAT'd before the input hook and pass Docker's
own forward chains; that is why every container port except the P2P/sync
ports binds to 127.0.0.1. Between the containers, Docker networks decide
who reaches whom ([network.md](network.md)); that changes none of the ports
here.

**IPv6.** On a server with a public IPv6 address the containers use IPv6
too (`SBOX_DOCKER_IPV6=yes` in `/etc/sbox-pack/sbox.conf`, decided at the
docker app's install or by migration 0014; maintainer's OK 2026-12-03). The
three Docker rows above (61963, 42181, 22000) are then reachable over IPv6
as well, by the same Docker rules; nothing else changes: ports bound to
127.0.0.1 have no IPv6 side. Without `yes` they are IPv4-only.
