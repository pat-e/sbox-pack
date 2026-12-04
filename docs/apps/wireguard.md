# WireGuard: the server as an internet exit

The `wireguard` app makes this server an exit node: a peer (for example
another server, a VPN client container, or a phone) sends all its traffic through the tunnel, and
the server forwards it to the internet under its own address.

| Default | Value | Override (answers file or environment) |
|---|---|---|
| Interface, unit | `wg1000`, `wg-quick@wg1000.service` | fixed |
| Port | 51000/udp | `SBOX_WG_PORT` |
| Subnet | `10.100.0.0/24`, server `10.100.0.1`, first peer `10.100.0.2` | `SBOX_WG_SUBNET` |
| WAN interface | the one `ip route get 1.1.1.1` uses | `SBOX_WG_WAN` |
| Endpoint (what peers connect to) | the WAN interface's IPv4 address | `SBOX_WG_ENDPOINT` |
| DNS in new client configs | `1.1.1.1` | `SBOX_WG_DNS`, or `peer add --dns` |

The defaults use Swizzin's names, so a peer set up against a Swizzin server
can keep its config. The exit is IPv4-only.

## Files

| Path | Mode | What |
|---|---|---|
| `/etc/wireguard/wg1000.key` | 0600 root | the server's private key |
| `/etc/wireguard/wg1000.conf` | 0600 root | written whole from the key and the peer files on every change. `SaveConfig = false`, no `PostUp`/`PostDown` |
| `/etc/sbox-pack/wireguard/peers/<name>.peer`, `.psk` | 0600 root | a peer's public key and address; its preshared key |
| `/etc/sbox-pack/wireguard/<name>.conf` | 0600 root | the peer's client config (holds the peer's private key) |
| `/etc/sbox-pack/wireguard/<name>.vpn-client.env` | 0600 root | the same as environment variables for a VPN client container with a custom WireGuard provider (`VPN_SERVICE_PROVIDER=custom`, `WIREGUARD_*`) |
| `~/.wireguard/<name>.conf`, `<name>.vpn-client.env` | 0600 master (dir 0700) | the master user's own copies of the two files above, as Swizzin keeps them (never the server key) |
| `/etc/sbox-pack/nftables.d/wireguard.nft` | 0644 | forward chain and NAT, part of the firewall's `table inet sbox` |
| `/etc/sysctl.d/90-sbox-forward.conf` | 0644 | `net.ipv4.ip_forward = 1` |

No key is ever printed or passed as a command argument. Your own copies in
`~/.wireguard/` need no sudo: copy a client config off the server (scp, SFTP),
or show it as a QR code with `~/.wireguard/qr.sh <name>`
(or `sudo sbox wg peer show <name> --qr`; both leave the comment lines out). The copies are written as the master
user; `peer add`/`remove` keep them in step, `sudo sbox wg peer sync` re-creates
them. The server's private key stays in `/etc/wireguard` (root only).

## Forwarding and NAT

wg-quick only brings the interface up. Forwarding and NAT are in the firewall
fragment, which the `nftables` app loads together with its input rules:

- a `forward` chain with policy **drop**: replies (`established,related`),
  peers to the WAN (`iifname wg1000 oifname <wan> ip saddr <subnet>`), and
  Docker's bridges (`docker0`, `br-*`; Docker's own chains filter those);
- MSS clamping for tunnelled TCP;
- `masquerade` for the subnet out of the WAN interface.

Peers cannot reach each other or the containers. Inbound, the tunnel is
subject to the same input rules as the internet (only the open ports).

**Docker:** a forwarded packet must pass every forward chain, Docker's
`ip filter FORWARD` too. When Docker switches forwarding on itself it sets
that chain's policy to DROP, unless `/etc/docker/daemon.json` has
`"ip-forward-no-drop": true`. The `docker` app's `daemon.json` has it, so
the chain above decides. `sudo sbox wg --status` warns if the policy is DROP.

## Commands

```
sudo sbox wg peer add <name> [--dns IP]   # next free address, new keys + preshared key
sudo sbox wg peer list                    # address, last handshake, transfer
sudo sbox wg peer show <name> [--qr]      # file paths; --qr prints the client config as a QR code
sudo sbox wg peer remove <name>           # also its copies in ~/.wireguard
sudo sbox wg peer sync                    # re-create the copies in ~/.wireguard
sudo sbox wg --status                     # interface, peers, forwarding, NAT, Docker
```

A running interface is updated in place (`wg syncconf`), so connected peers
stay connected.

## Importing an existing server

`install.sh --import <dir>` imports `<dir>/wireguard/wg1000.conf`, a copy of
the old server's `/etc/wireguard/wg1000.conf`. sbox-pack takes from it the
server key, `ListenPort`, the subnet (a bare `Address = 10.100.0.1` counts as
a /24) and each `[Peer]` (public key, preshared key, its single address in
`AllowedIPs`). `PostUp`/`PostDown` and everything else are dropped. The first
imported peer is named after the master user. Existing peers need no change,
as long as the endpoint address stays the same.

A re-run, and `sbox remove wireguard` without `--purge`, keep the key and
the peers. `--purge` deletes them.
