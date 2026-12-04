# vpn-setup

One script that turns a fresh Debian 13 VPS into the VPN server described in `ref/VPN-AGENT-GUIDE.md`:

- **VLESS + Reality** (3x-ui v3.8.5, Xray) on TCP/443, hidden behind a decoy website with a Let's Encrypt certificate
- **AmneziaWG 3.1** on a UDP port of your choice (random 40000-59999 by default) as a second entrance (one shared client config)
- Russian destinations blocked on both entrances
- SSH moved to a random port, key only, no root login, fail2ban; ufw; automatic security updates with a 03:00 Moscow reboot window
- BBR, swap, daily database backup, optional Telegram bot for panel alerts

The decoy is **Ente Photos' sign-in page**, ported to static HTML/CSS from the Ente web sources (AGPL-3.0, license
served at `/LICENSE.txt`). Ente itself is not installed. Its login API is mocked by nginx: any email "exists", and
every password attempt answers `401 incorrect password` after about a second. The page never sends the password (only
random SRP proof values, like the real client), and the mock endpoints have no access log.

## Use

On the new server, logged in as root on port 22 with your SSH key:

```bash
curl -fsSLO <where you host vpn-setup.sh>     # or scp it over
bash vpn-setup.sh
```

It asks for the domain, the admin user name, the admin's SSH public key (or reuses root's), a sudo password (or
generates one), the AmneziaWG UDP port (or picks a random one) and the optional Telegram bot, shows
the DNS records to create, and runs. Before it closes port 22 it proves the new SSH port three ways (a fresh key login
over the public address, an outside TCP probe, and you logging in from a second terminal), with a 15-minute automatic
revert armed in case something is off. No questions at all:

```bash
bash vpn-setup.sh --domain vpn.example.com --admin-user alice --admin-key "$(cat ~/.ssh/id_ed25519.pub)" --yes
```

All options: `bash vpn-setup.sh help`.

**Resumable.** If anything stops it (an error, the post-upgrade reboot, a dropped SSH session), run the same command
again; finished steps are skipped. After port 22 is closed: `ssh -p <new port> <admin>@<server>` and `sudo vpn-setup`.

**Results** land in `/home/<admin>/vpn-secrets/`: `subscription-url.txt` (Reality clients: v2rayN, v2rayNG, Hiddify,
Streisand), `awg-client.conf` (Amnezia VPN app 5.0.1.5+, one device at a time) and `sudo.pass` if it was generated.
Copy them off and delete them on the server (the script prints the exact `scp` command).

Later: `sudo vpn-setup verify` re-runs every check (do it after a reboot), `sudo vpn-setup status` shows the AmneziaWG peer.

## Requirements

Debian 13 amd64 (standard or cloud kernel), KVM, its own public IPv4 on the NIC, 900 MB RAM, 5 GB disk, nothing on
TCP 80/443 or the AmneziaWG UDP port. A domain whose A record you can point at the server (no AAAA). If the provider has a network
firewall, allow tcp 80, tcp 443, the AmneziaWG UDP port and the new SSH port (all shown before the build starts).

## What it checks

- Pre-flight: hard preconditions, 40 popular services fetched from the server, the Roskomnadzor registry, mail DNSBLs,
  TCP from Russian vantage points (check-host.net). NO-GO stops (override: `--force`); CAUTION asks.
  Not covered: the network path from *your* location, which the guide measured from the workstation.
- After the build: `90-verify` (≈100 checks), an end-to-end Reality client test, an AmneziaWG loopback client test,
  and external probes of the open and closed ports.

## Repository layout

| Path | What |
|---|---|
| `vpn-setup.sh` | the built, self-contained script (commit it after `./build.sh`) |
| `src/main.sh` | the driver: questions, state, SSH proofs, order of steps, report |
| `src/steps/*.sh` | the runbook's scripts, adapted to run locally; embedded as `body_<name>` functions |
| `src/decoy/` | the Ente sign-in page port, its images, fonts (OFL) and Ente's license |
| `build.sh` | assembles `vpn-setup.sh` |
| `ref/VPN-AGENT-GUIDE.md` | the runbook this was converted from |

Differences from the runbook: it runs on the server instead of from a workstation, so the admin gets the keys from
the key you paste (`--admin-key`, `--admin-key-file`, or root's `authorized_keys`), SSH proofs use a temporary key over the public address plus
check-host.net, the client config is handed over in the admin's home instead of fetched over SSH, systemd-resolved's
LLMNR (port 5355, open on some cloud images) is switched off, the decoy is the Ente page, and the subscription URL
lives under an Ente-like `/api/files/<random>/<id>` path.

## Testing

Tested end to end on CubePath `gp.nano` (Debian 13, cloud kernel), both `--yes` and interactive, including the reboot
test and a browser run of the decoy login. Not tested: the Telegram bot step (no bot token was available). Use `<ip-with-dashes>.sslip.io` as a throwaway domain.
