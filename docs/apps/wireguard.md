# WireGuard Exit Node

The `wireguard` app configures the host as an IPv4 WireGuard exit node (`wg-quick@wg1000.service`), forwarding and masquerading peer traffic out the server's WAN interface.

| Setting | Default | Override (answers / env) |
|---|---|---|
| Interface & unit | `wg1000` / `wg-quick@wg1000.service` | Fixed |
| Listen port | `51000/udp` | `SBOX_WG_PORT` |
| Tunnel subnet | `10.100.0.0/24` (server `.1`, first peer `.2`) | `SBOX_WG_SUBNET` |
| WAN interface | Interface from `ip route get 1.1.1.1` | `SBOX_WG_WAN` |
| Client endpoint | WAN interface's IPv4 address | `SBOX_WG_ENDPOINT` |
| Client DNS | `1.1.1.1` | `SBOX_WG_DNS` or `peer add --dns` |

The interface name and subnet match Swizzin's defaults so existing peer configs can migrate cleanly.

## Files

| Path | Mode | Contents |
|---|---|---|
| `/etc/wireguard/wg1000.key` | `0600 root` | Server private key |
| `/etc/wireguard/wg1000.conf` | `0600 root` | Rendered whole on every change (`SaveConfig = false`, no `PostUp`/`PostDown`) |
| `/etc/sbox-pack/wireguard/peers/<name>.peer`, `.psk` | `0600 root` | Peer public key, tunnel IP, and preshared key |
| `/etc/sbox-pack/wireguard/<name>.conf` | `0600 root` | Full WireGuard client config (includes peer private key) |
| `/etc/sbox-pack/wireguard/<name>.vpn-client.env` | `0600 root` | Same credentials formatted for custom WireGuard VPN containers (`VPN_SERVICE_PROVIDER=custom`, `WIREGUARD_*`) |
| `~/.wireguard/<name>.conf`, `<name>.vpn-client.env`, `qr.sh`, `README.txt` | `0600`/`0700` master | Master user's readable copies of client configs plus QR helper (never the server key) |
| `/etc/sbox-pack/nftables.d/wireguard.nft` | `0644` | Forward chain, MSS clamping, and NAT masquerade in `table inet sbox` |
| `/etc/sysctl.d/90-sbox-forward.conf` | `0644` | `net.ipv4.ip_forward = 1` |

Private keys are never printed to stdout or passed on command lines. Client copies in `~/.wireguard/` can be downloaded over SCP/SFTP without `sudo` or displayed as QR codes via `~/.wireguard/qr.sh <name>` (or `sudo sbox wg peer show <name> --qr`).

## Forwarding and NAT

`wg-quick` only manages the interface. Routing, filtering, and NAT live in `/etc/sbox-pack/nftables.d/wireguard.nft` (loaded atomically with `table inet sbox`):

- **`forward` chain (policy `drop`):** allows `established,related`, tunnel traffic from `<subnet>` on `wg1000` out `<wan>`, and Docker bridge traffic (`docker0`, `br-*`). Drops peer-to-peer, peer-to-container, and container-to-peer forwarding (`iifname "wg1000" drop`, `oifname "wg1000" drop`).
- **TCP MSS clamping:** adjusts MSS to route MTU on `wg1000` so 1420-byte tunnel packets don't stall.
- **`postrouting` NAT:** masquerades `<subnet>` leaving `<wan>`.

Inbound traffic from peers to the host itself follows the same `input` rules as the internet.

**Docker interaction:** forwarded packets must pass both nftables and Docker's `ip filter FORWARD` chain. Because `/etc/docker/daemon.json` sets `"ip-forward-no-drop": true`, Docker leaves `FORWARD` policy at `ACCEPT` so `table inet sbox` stays authoritative. `sudo sbox wg --status` warns if `FORWARD` is set to `DROP`.

## Managing peers

```bash
sudo sbox wg peer add <name> [--dns IP]   # allocate next IP, generate keypair + PSK
sudo sbox wg peer list                    # show IPs, last handshake, transfer stats
sudo sbox wg peer show <name> [--qr]      # print file paths (--qr displays client QR code)
sudo sbox wg peer remove <name>           # revoke peer and delete ~/.wireguard copies
sudo sbox wg peer sync                    # regenerate ~/.wireguard client copies
sudo sbox wg --status                     # check interface, peers, forwarding, NAT, Docker
```

Changes apply live via `wg syncconf` without dropping active sessions.

## Importing an existing config

`install.sh --import <dir>` reads `<dir>/wireguard/wg1000.conf` and extracts the server private key, `ListenPort`, subnet (a bare `Address = 10.100.0.1` defaults to `/24`), and each `[Peer]` section (`PublicKey`, `PresharedKey`, single `/32` `AllowedIPs`). `PostUp`/`PostDown` hooks are dropped. Peer names are taken from `# Name = ...` comments when present; otherwise the first peer defaults to the master username.

Re-runs and `sbox remove wireguard` preserve keys and peers; `--purge` deletes them.
