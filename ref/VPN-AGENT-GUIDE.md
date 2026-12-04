# VPN build runbook for an AI agent

Input: an empty VPS reachable over SSH with a key. Output, identical every run: a hardened host, **VLESS + Reality** (3x-ui) hidden behind a real decoy website with a Let's Encrypt certificate, **AmneziaWG 3.1** on UDP/443 as a second entrance, Russian destinations blocked on both, daily backup, optional Telegram bot. This file is everything you need: prose (§0-§10, read these) and every script (the appendix: do not read it, §3 extracts it; open a script only when it fails). Follow it literally.

## 0. Rules

1. Run phases A → D in order. No skipping, reordering, extras or "improvements". The constants (§1) never change.
2. Ask the user in two rounds only (§2). After their "go", work autonomously. Stop and ask only when: the pre-flight verdict is NO-GO (§4); a step fails twice after a fix; something happens that this file does not cover.
3. Secrets (sudo password, client configs, subscription URL, Telegram token) live only in `$W/secrets` (mode 700, outside any git repository). Never print them, commit them, put them on a command line or paste them into the chat. Scripts take secrets on stdin or from files. Show paths, not contents, unless the user asks.
4. A step passed only if the script exited 0 and printed its marker (helpers `rs`/`rr` check this). On `ABORT`, `FAIL` or a missing marker: stop, read the log, fix the cause (§9), rerun **that script only**. Scripts refuse to overwrite existing state: do not delete state to force a rerun unless §9 says so.
5. Never test failed logins against the live SSH port: fail2ban would ban the workstation. Prove every new access path with a **fresh** connection before the old one is removed.
6. If the harness blocks a remote action, hand the user the exact command and ask them to run it. Do not work around the block.
7. One `run_root` at a time (they share `~/.stage.sh`).
8. Do not ask what the VPN is for and do not write it down.
9. Talk to the user tersely: facts and numbers, in the formats of §4 and §8.
10. Resume after an interruption: `cat "$W/run.log"`, continue after the last `OK` line, never rerun a finished step unless §9 says so (if it ends with `OK 02-ssh-fw` but not `OK new-port-login`, redo the login check of B3 first). Tool calls time out after 10 minutes: make each of A1, the three other A commands, B5, each `rs` line of B7 (the `WAN=` line and `52` are one call) and C4 its own tool call, and if one may take over 8 minutes (`pre-local.sh`, `reach.sh`, `50-awg-install`, `55-awg-selftest`) use the tool's background option and poll `$W/run.log` for `OK <step>` or `FAIL <step>` (written when the step ends). On "Could not get lock" from apt (first-boot services): wait 2 minutes, rerun that script.

## 1. Fixed constants

| Item | Value |
|---|---|
| Target | Debian 13 (trixie) amd64 with the standard `+deb13-amd64` kernel (the cloud flavour is accepted with a warning, not validated), systemd, KVM-class VM, public IPv4 configured on the NIC, 900 MB RAM / 5 GB disk minimum, empty (no nginx, docker, x-ui) |
| SSH | random port 20000-31999 (below the ephemeral range 32768+), key only, no root, `AllowUsers`, `MaxAuthTries 3`, `LoginGraceTime 20`, fail2ban (1 h bans, escalating), port 22 closed |
| Admin | one sudo user (name asked); sudo needs the password |
| Updates | unattended security upgrades; reboot at 03:00 `Europe/Moscow` only if `/run/reboot-required` exists (systemd timer, not unattended-upgrades) |
| Host | BBR + `fq`, 1 GiB swapfile, swappiness 10 |
| Decoy | nginx; port 80 = ACME + redirect; a static login page that always says "user not found" on `127.0.0.1:8443` (TLS 1.2/1.3, h2); Let's Encrypt HTTP-01 certificate for `DOMAIN`, ECDSA, no contact email, CAA `letsencrypt.org`, no AAAA |
| 3x-ui | official release **v3.8.5** (Xray 26.9.9 bundled), installed by hand with three checksum sources, never the panel updater; panel and subscription server on loopback, random ports (20000-31999) and paths, credentials only in `/etc/x-ui/panel-credentials.env` |
| Reality | one inbound: VLESS, tcp, flow `xtls-rprx-vision`, port 443, target `127.0.0.1:8443`, SNI = `DOMAIN`, uTLS fingerprint **`firefox`** (`chrome` is frozen on mobile networks after parallel bursts), one client `main`, fresh keys per server |
| Subscription | served by nginx on 443 under a random 24-character path inside the decoy vhost; unknown paths give the decoy's own 404; API token deleted after setup |
| Xray RU block | `geosite:tld-ru`, `geosite:category-ru`, `geoip:ru` → `blocked`, `domainStrategy IPIfNonMatch` |
| AmneziaWG | version 3.1 from Amnezia's package repo (kernel module via DKMS; versions at build time: module and tools `3.1.20260812`; a newer 3.1.x is accepted only if the self-test passes). Interface `awg0`, `10.89.37.1/24`, **one shared peer** `10.89.37.2` (one device at a time), **UDP/443 only**, MTU 1280, client DNS `1.1.1.1, 9.9.9.9`, `AllowedIPs 0.0.0.0/0, ::/0`, random obfuscation parameters, `HeaderProtectionKey` on, **`RandomTrailers` never** (loses 22-48 % of packets). IPv4 forwarding on, IPv6 forwarding off |
| AWG block | own nftables table `inet awg` (never enable `nftables.service`: its stock file flushes ufw): IPv6 from the tunnel dropped, TCP reset + ICMP reject for private and Russian IPv4 ranges (from 3x-ui's `geoip.dat`), masquerade; fail-closed drop-in for `awg-quick@awg0`; daily refresh timer. Not covered: names, BitTorrent |
| ufw | default deny in; allow: SSH port/tcp, 80/tcp, 443/tcp (v4+v6), `<SERVER_IP> 443/udp` (v4 only), one route rule for the tunnel subnet: exactly 8 `ALLOW` lines |
| Backup | daily 04:30 server time, `sqlite3 .backup` of the 3x-ui database, newest 7 kept, root only; Telegram database backups stay off (the database holds the Reality key) |

## 2. Ask the user

**Round 1, before anything else** (needed for the pre-flight):
1. `SERVER_IP` and the path of the private SSH key file that logs in as `root` on port 22: OpenSSH format, **no passphrase** (a passphrase-protected or agent-only key does not work with this runbook; if that is all the user has, ask them to add a new passphrase-less key to root first). On Windows give a Git-Bash path such as `/c/Users/<name>/.ssh/<key>`.
2. Their country and ISP, and confirmation that this computer is at the place where the VPN will be used with **every VPN and proxy off**. Otherwise the measurements describe the wrong path.

**Round 2, after the pre-flight report** (§4), in one message:
1. `DOMAIN` that the user controls (they will create DNS records, §5 step B5).
2. `ADMIN_USER` (lowercase, 3-31 characters): the only login after the build; root login is closed.
3. The admin/sudo password (this replaces "root password"). Either 12+ characters typed in the chat without spaces (tell them it is then visible there and should be changed later), or "generate" (you make 24 random characters, store them in `$W/secrets/sudo.pass`, and give the user that path; show the value only if they ask).
4. Telegram bot, optional, for panel alerts: token from `@BotFather` (`/newbot`, then press **Start** in the new bot) and the numeric chat id from `@userinfobot`; or "skip".
5. Confirm: (a) they can open the provider's web console (the way back if SSH breaks); (b) a provider snapshot exists (recommended); (c) **go** for the full build, including sshd and firewall changes and up to two reboots; (d) on a CAUTION verdict: continue anyway; (e) if the provider has a network firewall or security group, it must allow tcp 80, tcp 443, udp 443 and the future SSH port from `$W/newport` (tell them the number).

Generated, never asked: SSH port, panel and subscription ports and paths, Reality keys, client id, AmneziaWG keys and parameters.

## 3. Workstation setup (once)

Needs bash (Linux, or Git Bash on Windows), OpenSSH client (`ssh`, `ssh-keyscan`, `ssh-keygen`), `curl`, `awk`, `timeout`, `shuf`, `sha256sum`, `openssl`, `ping`, `traceroute` (Windows: `tracert`). Set `GUIDE` to the path of this file and `SERVER_IP`, `SSH_KEY` to the round-1 answers. Do not write the password anywhere yet.

```bash
export W="$HOME/vpn-run" GUIDE=<path to this file> SERVER_IP=<ip> SSH_KEY=<absolute key path>
mkdir -p "$W/s" "$W/secrets" "$W/log" && chmod 700 "$W/secrets"
# extract every script embedded in this file (blocks whose fence carries file=NAME)
awk -v d="$W/s" '{ sub(/\r$/, "") } /^```/ { if (f != "") { close(f); f = ""; next } if (match($0, /file=[^ ]+/)) { f = d "/" substr($0, RSTART + 5, RLENGTH - 5); next } } f != "" { print > f }' "$GUIDE"
ls "$W/s" | wc -l                                  # expected: 28
{ printf 'SERVER_IP=%q\n' "$SERVER_IP"; printf 'SSH_KEY=%q\n' "$SSH_KEY"; echo 'SSH_PORT=22'; } > "$W/vars.env"
[ -s "$W/newport" ] || shuf -i 20000-31999 -n 1 > "$W/newport"; echo "future SSH port: $(cat "$W/newport")"     # tell the user in round 2
# pin the host key (trust on first use; ask the user to compare with the provider panel if it shows a fingerprint)
ssh-keyscan -t ed25519 -p 22 "$SERVER_IP" 2>/dev/null | awk '$1 !~ /^#/ { print "vps", $2, $3 }' > "$W/known_hosts"
ssh-keygen -lf "$W/known_hosts"                    # print the SHA256 fingerprint
. "$W/s/lib.sh"
ssh_root 'echo root login OK; hostnamectl | grep -E "Operating System|Virtualization"'
```

Every later shell call starts with `export W="$HOME/vpn-run"; . "$W/s/lib.sh"` (shell state does not persist between calls).

## 4. Phase A: pre-flight (read-only) and report

Changes nothing on the server except refreshing apt lists, installing `curl` and writing `/etc/apt/apt.conf.d/80-lock-timeout`. Run A1 alone and let it finish (the other three would load the link and distort its speed numbers), then A2-A4 in any order. Keep the outputs:

```bash
export W="$HOME/vpn-run"; . "$W/s/lib.sh"
bash "$W/s/pre-local.sh" 20 2>&1 | tee "$W/log/A1-path.log"                 # workstation -> server: path and SSH throughput, ~5 min
rr pre-server 'RESULT: preconditions met' "$SERVER_IP"                      # facts, hard preconditions, the server's own uplink
ssh_root "bash -s -- $SERVER_IP" < "$W/s/reach.sh" 2>&1 | tee "$W/log/A3-reach.log"   # 20 social + 20 developer sites, fetched FROM the server
bash "$W/s/blocklists.sh" "$SERVER_IP" 22 2>&1 | tee "$W/log/A4-blocklists.log"       # RKN registry, DNSBLs, Russian vantage points
```

Wrong-path rule: if section 1 of `pre-local.sh` shows a country or ISP other than the user's, or a hosting or VPN organisation, stop: ask the user to disconnect every VPN and proxy, rerun A1, and never report numbers from a wrong path. If section 5 prints `SKIPPED`, root key login does not work: fix that first, nothing else can run. `reach.sh` exits non-zero when any site is BLOCK, FAIL or ODD; that is information, not an error: read its `summary:` line. Verdicts: `OK` 2xx/3xx/401/404/405; `CHALL` Cloudflare browser challenge; `BLOCK` 403/429/451/999 or a captcha page; `FAIL` no HTTP answer; `ODD` other 4xx/5xx. One or two `BLOCK`/`CHALL` at anti-bot sites (Reddit, Stack Overflow, ChatGPT) are normal for hosting addresses; several `FAIL` or `BLOCK` at unrelated big services mean the address is refused.

**Print this report to the user**, filled from the logs:

```
PRE-FLIGHT REPORT  <UTC date>
Server        <IP>, Debian 13, <n> vCPU, <RAM> MB, <disk> GB free, virt <kvm...>, NIC <name>
Your network  <ISP / country from section 1, IP masked>; VPNs off (user confirmed)
Path          loss <x>%, RTT <min/avg/max> ms, TCP <n>/10 with SSH banner, <hops> hops
Speed (SSH)   download <4 windows> Mbit/s | upload <4 windows> Mbit/s | server uplink <down>/<up> Mbit/s
Registry      ip.lst <not listed|LISTED>, subnet.lst <...>, other listed addresses in the /24: <n>
DNSBLs        <n> of 5 clean, <listed names>, <unknown names: the list refused the resolver>
From Russia   TCP 22: <ok>/<nodes>, ping: <ok>/<nodes>
Services      <OK> OK, <CHALL> CHALL, <BLOCK> BLOCK, <FAIL> FAIL, <ODD> ODD of 40; not OK: <names>
VERDICT       GO | CAUTION | NO-GO, reasons
```

Verdict (rules of thumb, the first match wins). Anti-bot sites = Reddit, Stack Overflow, ChatGPT. A Russian node "ok" = TCP connected, or at least 1 of 4 ping replies. 100 % ICMP loss only means ICMP is filtered: note it, do not count it.

| Verdict | When |
|---|---|
| **NO-GO** | any `pre-server` FAIL; address or its subnet LISTED in the registry; fewer than 10/10 TCP samples or no SSH banner; any speed window at 0; TCP to port 22 fails from 2 or more Russian nodes; 5 or more `FAIL` or `BLOCK` among the 40 services, not counting the anti-bot sites |
| **CAUTION** | download or upload under 10 Mbit/s, or a later window under a quarter of the first; ping loss of 2 or more of 100 packets (unless all are lost); average RTT over 200 ms; any DNSBL listing; one or more other listed addresses in the same /24; 1-4 `FAIL` or `BLOCK` outside the anti-bot sites; any `NOT CHECKED` or `NO RESULT` line in A4; NTP not synchronized |
| **GO** | none of the above |

NO-GO: stop and tell the user to ask the provider for another address or choose another provider. CAUTION: show the report and let the user decide in round 2. GO: continue to round 2.

## 5. Phase B: build

Run in order. `rs` / `rr` print the script's output, save it in `$W/log/`, and fail unless the script exited 0 and printed the marker. **Stop at the first failure.** Prefix of every call: `export W="$HOME/vpn-run"; . "$W/s/lib.sh"`.

**B0. Secrets and state.** Write the password (typed, or 24 random `A-Za-z0-9`) with mode 600 (a quoted heredoc: the value is never expanded and never reaches a process list); record the other answers:

```bash
umask 077
cat > "$W/secrets/sudo.pass" <<'PW'
<typed password>
PW
# a generated password instead of the typed one:
# { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 24; echo; } > "$W/secrets/sudo.pass"
setvar ADMIN_USER "<admin user>"; setvar DOMAIN "<domain>"; . "$W/vars.env"
# only if Telegram was given:
printf 'TG_TOKEN=%s\nTG_CHAT_ID=%s\n' "<token>" "<chat id>" > "$W/secrets/telegram.env"
```

**B1. Admin user, upgrade.** (Root over port 22.) If the output says `REBOOT-NEEDED`, reboot and wait.

```bash
ssh-keygen -y -f "$SSH_KEY" | tr -d '\r' | ssh_root 'cat > /root/.admin_key.pub'
rr 01-user '01-user OK' "$ADMIN_USER" || exit 1
printf '%s:%s\n' "$ADMIN_USER" "$(cat "$W/secrets/sudo.pass")" | ssh_root chpasswd
if grep -q REBOOT-NEEDED "$W/log/01-user.log"; then
  old=$(ssh_admin 'cat /proc/sys/kernel/random/boot_id'); ssh_root reboot || true; sleep 15; wait_boot "$old" && step "rebooted after upgrade"
fi
```

**B2. Prove the admin works** (fresh connection; do not go on until both print what is expected):

```bash
ssh_admin 'id'                                   # groups include sudo
printf 'id -u\n' > "$W/t.sh"; run_root "$W/t.sh"  # prints 0
```

**B3. Firewall and sshd on the new port.** After this, root login is refused; a 15-minute dead-man's switch undoes the sshd change by itself if the new path is not proven.

```bash
P=$(cat "$W/newport")                                      # chosen in section 3; a rerun reuses it
rr 02-ssh-fw '02-ssh-fw OK' "$P" || exit 1
SSH_PORT=$P ssh_admin 'echo login on the new port OK' || exit 1     # fresh connection on the new port; never go on without it
setvar SSH_PORT "$P"; . "$W/vars.env"; step "OK new-port-login $P"
```

If the login on the new port fails, go to §9 "new SSH port unreachable".

**B4. Close port 22, fail2ban, updates, reboot timer, then the extra sshd limits.**

```bash
rs 03-lockdown '03-lockdown OK' "$ADMIN_USER" "$SSH_PORT" || exit 1
ssh_admin 'echo login OK'
timeout 8 bash -c "</dev/tcp/$SERVER_IP/22" 2>/dev/null && echo "FAIL: port 22 still open" || echo "port 22 closed"
rs 04-limits 'applied: prove' "$ADMIN_USER" apply || exit 1                 # arms a 3-minute switch
ssh_admin 'echo fresh login OK' && rs 04-limits 'limits kept' "$ADMIN_USER" cancel   # only if the fresh login worked
rs 05-host '05-host OK' || exit 1
```

**B5. DNS** (give the user the records now if not done yet; they can do it in parallel with B1-B4): at the registrar for `DOMAIN`: `A @ <SERVER_IP>` (TTL 300) and `CAA 0 issue "letsencrypt.org"`; delete AAAA, `www` and parking records. Wait for it:

```bash
for i in $(seq 1 15); do doh "$DOMAIN" A | grep -q "\"data\":\"$SERVER_IP\"" && break; sleep 30; done     # reissue the call until it passes
doh "$DOMAIN" A | grep -oE '"data":"[0-9.]+"'; echo "AAAA records: $(doh "$DOMAIN" AAAA | grep -oE '"data":"[0-9a-fA-F:.]*:[0-9a-fA-F:.]*"' | wc -l)"    # the IP; 0
doh "$DOMAIN" CAA | grep -oE '"data":"([^"\\]|\\.)*"'                                                          # 0 issue \"letsencrypt.org\"
```

**B6. Decoy site, certificate, 3x-ui, Reality, backup, Xray RU block.** (The backup unit must exist before `31` and `41`, which start it first.)

```bash
rs 10-web '10-web OK' "$DOMAIN" || exit 1
rs 20-xui '20-xui OK' "$DOMAIN" "$SSH_PORT" || exit 1
rs 30-inbound '30-inbound OK' "$DOMAIN" "$SSH_PORT" || exit 1
rs 40-backup '40-backup OK' || exit 1
rs 31-ru-block 'PASS Xray restarted, listens on 443' || exit 1             # Xray restarts: connections drop for seconds
```

**B7. AmneziaWG 3.1.** The self-test makes the server busy for about a minute (both tunnel ends run on its vCPUs); run it before the Telegram bot is enabled.

```bash
rs 50-awg-install 'amneziawg-tools v3\.1\.[0-9]' || exit 1
rs 51-awg-genconf 'UDP port: 443' "$SERVER_IP" || exit 1
WAN=$(wan_if); echo "WAN_IF=$WAN"; [ -n "$WAN" ] || { echo "no WAN interface found"; exit 1; }      # same tool call as the next line
rs 52-awg-block 'awg-block: loaded table inet awg' awg0 "$WAN" 10.89.37.0/24 443 || exit 1
rs 53-awg-firewall 'ufw rules mentioning amneziawg: 2' "$SERVER_IP" || exit 1
rs 54-awg-start 'listen-port as configured: yes' || exit 1
rs 55-awg-selftest 'result: [0-9]+ passed, 0 failed' "$SERVER_IP" || exit 1
```

**B8. Fetch the shared client config, then destroy the server copy** (only if the checksum matches):

```bash
run_root "$W/s/56-awg-client-file.sh" show > "$W/secrets/awg-client.conf"
a=$(sha256sum "$W/secrets/awg-client.conf" | cut -c1-12); b=$(grep -o 'first 12): [0-9a-f]*' "$W/log/51-awg-genconf.log" | awk '{print $NF}')
if [ -n "$a" ] && [ "$a" = "$b" ]; then rs 56-awg-client-file 'server copy destroyed: gone' shred; else echo "MISMATCH: keep the server copy and refetch"; fi
```

**B9. Telegram bot** (only if given; the panel's built-in bot makes outbound calls only):

```bash
ssh_admin 'umask 077; cat > ~/.tg.env' < <(tr -d '\r' < "$W/secrets/telegram.env")
rs 41-telegram 'receiver started' || exit 1
```

**B10. Subscription URL** (a secret, written to a file):

```bash
run_root "$W/s/32-sub-url.sh" "$DOMAIN" > "$W/secrets/subscription-url.txt"
printf 'url = "%s"\n' "$(cat "$W/secrets/subscription-url.txt")" | curl -s -m 20 -o /dev/null -w 'subscription over the public 443: %{http_code}\n' -K -     # 200
```

## 6. Phase C: verify

All must pass; fix and rerun the owning script on failure (§9).

```bash
export W="$HOME/vpn-run"; . "$W/s/lib.sh"
rs 90-verify 'RESULT: ALL CHECKS PASSED' "$SSH_PORT" "$SERVER_IP"       # C1: host, VPN stack, AmneziaWG audit (no secrets printed)
rs 91-test-reality 'result: [0-9]+ passed, 0 failed' "$DOMAIN"          # C2: independent Reality client on the server: keys, flow, exit address, RU block, speed
bash "$W/s/92-ext-check.sh" 2>&1 | tee "$W/log/C3-ext.log"              # C3: what the outside world and Russian nodes see
```

**C4. Reboot test** (proves everything returns by itself; part of the user's "go"):

```bash
old=$(ssh_admin 'cat /proc/sys/kernel/random/boot_id')
printf 'touch /run/reboot-required && systemctl start --no-block reboot-if-required.service\n' > "$W/t.sh"; run_root "$W/t.sh" || true
sleep 20; wait_boot "$old" && sleep 60 && step "back after the scheduled-reboot path" || echo "FAIL: no SSH after the reboot (§9)"
rs 90-verify 'RESULT: ALL CHECKS PASSED' "$SSH_PORT" "$SERVER_IP" final     # C5: again, now also requires the handover to be complete
bash "$W/s/92-ext-check.sh" 2>&1 | tee "$W/log/C6-ext.log"
```

## 7. Phase D: handover and acceptance

Tell the user where the files are (paths only): `$W/secrets/subscription-url.txt`, `$W/secrets/awg-client.conf`, and `$W/secrets/sudo.pass` if it was generated (a typed password: delete `sudo.pass` last, after the user confirms the acceptance tests below and after `57-awg-status`, which needs it). Give these instructions and ask for the results:

- **Reality (main entrance, works on mobile data):** import the subscription URL into any Xray-core VLESS+Reality client (v2rayN, Hiddify, v2rayNG, Streisand, ...). The node must show fingerprint `firefox` (a profile edited by hand keeps its own value). Connect; an IP-check page must show `<SERVER_IP>`. Test on Wi-Fi and on mobile data.
- **AmneziaWG (second entrance, full tunnel, UDP/443):** Amnezia VPN app **5.0.1.5 or newer**; import `awg-client.conf` as a file. **One device at a time** (one shared key; two devices at once knock each other off). Connect; the IP-check page must show `<SERVER_IP>`; no IPv6 address may appear; a DNS-leak test must not show the ISP's resolver; a Russian site must fail within a second; a speed test with and without the tunnel, upload too (report the numbers). UDP is often blocked on mobile networks: use Reality there.
- **Telegram (if set up):** send `/start` to the bot (it answers its menu); a panel login produces a notice.
- **Panel (optional, loopback only):** as the admin user `sudo cat /etc/x-ui/panel-credentials.env` (port, path, login), then `ssh -i <key> -p <SSH_PORT> -N -L 18080:127.0.0.1:<PANEL_PORT> <ADMIN_USER>@<SERVER_IP>` and open `http://127.0.0.1:18080/<PANEL_PATH>/`.
- Rules for the user: no torrents through either tunnel (abuse reports can get the VPS suspended); replace the sudo password if it was typed in the chat; keep a copy of the secrets files off this computer.

After the user connects over AmneziaWG, confirm on the server: `rs 57-awg-status 'service: active'` shows a handshake a few seconds or minutes old and non-zero traffic. Record each user-side result (works / fails, which app, which network) in the final report; do not claim a result the user did not report.

## 8. Final report

```
BUILD REPORT  <UTC date>
Server     <IP>, SSH <port>, user <ADMIN_USER>, domain <DOMAIN>
Pre-flight <verdict>, key numbers (speed, loss, registry/DNSBL result, services N OK of 40)
Built      host hardening, decoy + certificate (expires <date>), 3x-ui v3.8.5 / Xray <ver>, Reality inbound (fp firefox), Xray RU block,
           AmneziaWG <ver> on UDP/443 (nftables RU block), backup timer, Telegram <on|skipped>
Checks     90-verify: <n> PASS, 0 FAIL (before and after the reboot); 91-test-reality: <n> passed; 55 self-test: <n> passed;
           external: ports, decoy, certificate, Russian nodes <ok>/<n>; reboot test: back in <s> s
Files      <paths of the secrets files>; logs in $W/log
User side  Reality: <result|not reported>; AmneziaWG: <result|not reported>; Telegram: <result|not reported>
Open       <anything that failed, was skipped or was not verified, with the reason>
Notes      sudo password: <typed by the user | generated, in $W/secrets/sudo.pass>; Amnezia packages and 3x-ui are not auto-updated; one AWG device at a time
```

## 9. Failure playbook

| Symptom | Action |
|---|---|
| `pre-server` FAIL | Unsupported or non-empty VPS (needs Debian 13 amd64 with the `+deb13-amd64` or `+deb13-cloud-amd64` kernel, KVM, own public IPv4, sshd on port 22, nothing on TCP 80/443 or UDP 443). Stop and tell the user. A cloud-flavour kernel only gives a WARN: say in the report that this flavour was not validated. If the FAIL line names apt (first-boot services holding the lock), wait 2 minutes and rerun A2: that is not a NO-GO. |
| New SSH port unreachable after B3 | Do nothing for 15 minutes: the dead-man's switch removes `00-hardening.conf`, port 22 and root key login return (the ufw rules stay). Likely cause: a provider-side firewall that does not allow the port in `$W/newport`: ask the user to open it. After the switch has fired, rerun B3 with the **same** port (the ufw rule is still there; never pick a second port: a stale rule would fail the 8-line ufw check). Locked out sooner: provider console, `rm /etc/ssh/sshd_config.d/00-hardening.conf; systemctl reload ssh`. |
| `04-limits` fresh login fails, or `cancel` came after the 3 minutes | Do not cancel a failing apply: after 3 minutes the switch removes `10-limits.conf` by itself. Find the cause (`sshd -T -C user=<admin>,host=client,addr=203.0.113.9`), rerun `apply`, prove a fresh login, then `cancel`. A `cancel` that finds no timer: rerun `apply` first. |
| Banned by fail2ban | Provider console: `fail2ban-client set sshd unbanip <workstation ip>`. |
| `10-web` aborts on DNS | Records missing or still propagating: rerun B5, then `10-web`. Certbot failure: port 80 filtered at the provider, or the name does not resolve to this server. `10-web` can be rerun until the certificate exists. |
| `20-xui` fails at the GitHub API call (curl exit 22, or "no sha256 digest") | Rate limit or GitHub unreachable from the server: wait and rerun; if it persists, report. Never skip the checksum. |
| `20-xui` `CHECKSUM MISMATCH` | Rerun once (it wipes its download directory). Persistent: stop and report, do not install. |
| `20-xui` "/usr/local/x-ui exists", or "already patched" | Only before `30-inbound` has run: `systemctl disable --now x-ui; rm -rf /usr/local/x-ui /etc/x-ui /etc/systemd/system/x-ui.service /usr/bin/x-ui; systemctl daemon-reload`; if `/root/20-decoy.conf.bak.step7` exists, `cp` it over `/etc/nginx/conf.d/20-decoy.conf` and `nginx -t && systemctl reload nginx`; rerun. After `30-inbound`: stop and report. |
| `30-inbound` `success: False` | Read the message in the log. If the inbound or client already exists, do not recreate: report. |
| `31-ru-block` "template is not the expected stock one" | The panel's default routing changed: stop and report; do not edit. It rolls back by itself if Xray does not come back. |
| `50-awg-install`: module did not load / DKMS error | Kernel not supported by the module or headers missing. Stop and report `uname -r` and `dkms status`: this runbook has no workaround. |
| `50-awg-install` installs but the marker is missing (the version is not 3.1.x) | Stop; report `apt-cache policy amneziawg amneziawg-tools`. Only 3.1.x was validated: do not continue. |
| `41-telegram` FAIL | Nothing was changed before its test passed. Ask the user to press **Start** in the bot and re-check the chat id, rewrite `telegram.env`, rerun B9. |
| `51-awg-genconf` aborts "exists" / "listens" | Before `54-awg-start` only: remove `/etc/amnezia/amneziawg/awg0.conf` and `/root/awg-client.conf`, rerun. Never after the tunnel carried a client (rerunning rotates every key). |
| `55`/`91` FAIL on one external site (speed.cloudflare.com, api.ipify.org, a news or telegram URL) | Fetch the same URL with `curl` directly on the server (`run_root`): if that fails too, the site refuses this address. Note it in the report, rerun once, do not edit the script. |
| `55-awg-selftest` FAIL | Do not hand over. Run `57-awg-status`; usual causes: the route rule of `53` missing, `awg-block` not loaded, a `RandomTrailers` line in the config (must never exist). Fix, rerun `55`. |
| `90-verify` FAIL | Fix the cause named in the FAIL line by rerunning the owning script, then rerun `90-verify`. A stale `/root/awg-client.conf` fails only the `final` run. |
| `91-test-reality` fails on the exit address | `journalctl -u x-ui -n 40`; check that 443 is served by Xray (`ss -tlnp`) and that `31-ru-block` finished. If the server cannot reach its own public name, report: the user's client test then decides. |
| Reboot test: SSH never returns | Provider console; check `systemctl --failed`. Report. |

Undo AmneziaWG (rollback, as root): `systemctl disable --now awg-quick@awg0 awg-block.service awg-block-refresh.timer`; `ufw --force delete allow proto udp from any to <SERVER_IP> port 443` and `ufw --force route delete allow in on awg0 out on <NIC> from 10.89.37.0/24`; `rm -f /etc/sysctl.d/92-awg.conf; sysctl net.ipv4.ip_forward=0`; `nft delete table inet awg`; remove `/etc/systemd/system/awg-block*`, `/etc/systemd/system/awg-quick@awg0.service.d`, `/usr/local/sbin/awg-block`, `/etc/awg`, `/etc/amnezia`; `apt-get purge amneziawg amneziawg-tools amneziawg-dkms`.

## 10. Operating notes (give to the user in one line each)

- Not covered by unattended-upgrades: 3x-ui (update by hand, read the release notes first, back up first) and the Amnezia packages (`apt list --upgradable` now and then; a kernel update needs the DKMS build to succeed).
- `geoip.dat` ages: refresh it through the panel now and then (Xray reads it at start); the AmneziaWG table reloads itself daily when the file changed.
- Backups live on the same disk: copy one off the server now and then. A restore was never exercised.
- If Reality stops working on some network, the next options are another uTLS fingerprint, XHTTP transport, another port, another address; none is part of this build. A flagged IP kills both entrances: the only real fix is a second server at another provider (rerun this runbook there).

## Appendix: scripts

Extracted in §3 into `$W/s`. Reuse `reach.sh`, `blocklists.sh`, `pre-*.sh` any time to re-check an address.

| File | Runs on | Purpose |
|---|---|---|
| `lib.sh` | workstation | helpers: pinned-host-key SSH, `run_root`, `rs`/`rr`, `wait_boot`, `setvar`, DNS over HTTPS |
| `pre-local.sh`, `blocklists.sh`, `92-ext-check.sh` | workstation | path and speed, blocklists and Russian vantage points, external checks |
| `pre-server.sh`, `reach.sh` | server (root) | preconditions and uplink; 40-service reachability |
| `01`-`05` | server | admin user, firewall and sshd, lockdown and updates, sshd limits, host tuning |
| `10`-`41` | server | decoy and certificate, 3x-ui, Reality inbound, Xray RU block, subscription URL, backup, Telegram |
| `50`-`57` | server | AmneziaWG: install, config, nftables block, firewall, start, self-test, client file, status |
| `90`-`91` | server | audit, Reality end-to-end test |

```bash file=lib.sh
#!/usr/bin/env bash
# Source in every shell call:   W=<work dir>; . "$W/s/lib.sh"
# Needs: bash, OpenSSH client, curl, timeout, awk (Linux, or Git Bash on Windows). Prints no secret.
# Git Bash gotcha: a remote command string that STARTS with "/" is rewritten as a Windows path before ssh sees it
# (start such commands with a word, e.g. `exec /usr/sbin/ip ...`).
W=${W:?set W to the work dir}
[ -f "$W/vars.env" ] && . "$W/vars.env"      # SERVER_IP SSH_KEY ADMIN_USER DOMAIN SSH_PORT
SSH_PORT=${SSH_PORT:-22}

_s() { # _s <user> <command...>: ssh to the server; the host key is pinned in $W/known_hosts
  local u=$1; shift
  ssh -i "$SSH_KEY" -p "$SSH_PORT" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 \
      -o ServerAliveInterval=15 -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$W/known_hosts" \
      -o HostKeyAlias=vps "$u@$SERVER_IP" "$@"
}
ssh_root()  { _s root "$@"; }                 # only until 02-ssh-fw.sh has run
ssh_admin() { _s "$ADMIN_USER" "$@"; }

run_root() { # run_root <local script> [plain args, no spaces]: run it as root through sudo; password from $W/secrets/sudo.pass
  local f=$1; shift
  ssh_admin 'cat > .stage.sh && chmod 600 .stage.sh' < "$f" || return 1
  ssh_admin "sudo -S -p '' bash .stage.sh $*; rc=\$?; rm -f .stage.sh; exit \$rc" < "$W/secrets/sudo.pass"
}                                             # never run two run_root at once (they share ~/.stage.sh)

wait_boot() { # wait_boot <old boot id>: 60 tries, 5 s apart (each can take up to 15 s to time out), until SSH answers with a different boot id
  local old=$1 n=0 new=
  while [ $n -lt 60 ]; do
    new=$(_s "${SSH_AS:-$ADMIN_USER}" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null) && [ -n "$new" ] && [ "$new" != "$old" ] && return 0
    n=$((n+1)); sleep 5
  done
  return 1
}

_chk() { # _chk <name> <marker regex> <exit code>: a step passed only if it exited 0 and printed its marker
  if [ "$3" != 0 ] || ! grep -Eq "$2" "$W/log/$1.log"; then step "FAIL $1 (exit $3, expected marker: $2)"; return 1; fi
  step "OK $1"
}
rs() { # rs <script name without .sh> <marker regex> [args]: run_root + log + marker check
  local n=$1 m=$2; shift 2; mkdir -p "$W/log"
  run_root "$W/s/$n.sh" "$@" 2>&1 | tee "$W/log/$n.log"; _chk "$n" "$m" "${PIPESTATUS[0]}"
}
rr() { # rr <script name> <marker regex> [args]: same as root over SSH, only until 02-ssh-fw.sh has run
  local n=$1 m=$2; shift 2; mkdir -p "$W/log"
  { ssh_root 'cat > /root/.stage.sh' < "$W/s/$n.sh"     && ssh_root "bash /root/.stage.sh $*; rc=\$?; rm -f /root/.stage.sh; exit \$rc" < /dev/null; } 2>&1 | tee "$W/log/$n.log"
  _chk "$n" "$m" "${PIPESTATUS[0]}"
}

doh() { curl -s -m 10 "https://dns.google/resolve?name=$1&type=$2"; }     # DNS over HTTPS: UDP/53 may be blocked here
setvar() { grep -v "^$1=" "$W/vars.env" > "$W/vars.tmp"; printf '%s=%q\n' "$1" "$2" >> "$W/vars.tmp"; mv "$W/vars.tmp" "$W/vars.env"; }
wan_if() { ssh_admin "exec /usr/sbin/ip -4 route show default" | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'; }
step() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$W/run.log"; }
```

```bash file=pre-local.sh
#!/usr/bin/env bash
# Network test from THIS machine to the VPS. Run it at the place where the VPN will be used, with every VPN/proxy OFF.
# Needs root key login on port 22 (vars.env: SERVER_IP, SSH_KEY). Changes nothing on the server.
#   bash pre-local.sh [seconds per direction, default 20]
. "$W/s/lib.sh"
SEC=${1:-20}; WIN=$((SEC / 4))
mbit() { awk -v b="$1" -v s="$2" 'BEGIN { printf "%.1f", b * 8 / s / 1e6 }'; }
win_loop() { # stdin: a byte stream. Prints Mbit/s of 4 consecutive windows.
  local out="" n w
  head -c 1000000 > /dev/null                  # let the stream start (SSH handshake, first segment)
  for w in 1 2 3 4; do n=$(timeout "$WIN" head -c 100000000000 | wc -c); out="$out $(mbit "$n" "$WIN")"; done
  echo "$out"
}

echo "== 1. Path: who the internet sees (IP masked)"
j=$(curl -s -m 10 https://ipinfo.io/json)
if [ -n "$j" ]; then
  printf '%s\n' "$j" | grep -oE '"(ip|org|city|country)": *"[^"]*"' | sed -E 's/("ip": *"[0-9]+\.[0-9]+\.[0-9]+\.)[0-9]+/\1x/'
else echo "lookup failed"; fi
echo "-> must be the user's real ISP and country. A VPN provider here makes every number below meaningless."

echo; echo "== 2. ICMP (a block is not fatal; TCP below matters more)"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ping -n 100 "$SERVER_IP" | tail -4 ;;
  *) ping -c 100 -i 0.2 -q "$SERVER_IP" | tail -2 ;;
esac

echo; echo "== 3. TCP connect + SSH banner on port $SSH_PORT, 10 samples"
okn=0
for i in 1 2 3 4 5 6 7 8 9 10; do
  s=$(date +%s%N)
  b=$(timeout 8 bash -c 'exec 3<>/dev/tcp/$0/$1 && IFS= read -r -t 6 l <&3; printf "%s" "$l"' "$SERVER_IP" "$SSH_PORT" 2>/dev/null)
  e=$(date +%s%N); b=${b//$'\r'/}
  case "$b" in SSH-2.0-*) okn=$((okn + 1));; esac
  printf 'sample %2d: %5d ms  %s\n' "$i" $(( (e - s) / 1000000 )) "${b:0:40}"
  sleep 0.5
done
echo "tcp_ok=$okn/10"

echo; echo "== 4. Route (no DNS, max 20 hops; '*' hops are normal, a dead end is not)"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) tracert -d -h 20 -w 1500 "$SERVER_IP" | tail -25 ;;
  *) timeout 90 traceroute -n -m 20 -w 2 "$SERVER_IP" 2>&1 | tail -25 ;;
esac

echo; echo "== 5. Throughput over SSH, ${SEC}s each way, four ${WIN}s windows (Mbit/s)"
if ! _s root true 2>/dev/null; then echo "SKIPPED: root key login failed"; exit 0; fi
echo "server sees this client as: $(_s root 'echo ${SSH_CLIENT%% *}' | sed -E 's/[0-9]+$/x/')"
echo -n "download (server -> here):"
_s root 'dd if=/dev/zero bs=1M count=100000 2>/dev/null' | win_loop
echo -n "upload (here -> server):  "
dd if=/dev/zero bs=1M count=100000 2>/dev/null \
  | _s root "head -c 1000000 > /dev/null; for w in 1 2 3 4; do timeout $WIN head -c 100000000000 | wc -c; done" \
  | awk -v s="$WIN" '{ printf " %.1f", $1 * 8 / s / 1e6 } END { print "" }'
echo "(a window near 0, or windows collapsing after the first, means the network throttles long flows to this address)"
```

```bash file=pre-server.sh
#!/usr/bin/env bash
# Facts and hard preconditions of the VPS, as root, before anything is built. Only refreshes apt lists, installs
# curl + ca-certificates and writes /etc/apt/apt.conf.d/80-lock-timeout. Usage: bash pre-server.sh <SERVER_IP>        (exit status 1 = a precondition failed)
set -u
export DEBIAN_FRONTEND=noninteractive
IP=${1:?SERVER_IP}
fail=0
ok()   { echo "OK    $*"; }
bad()  { echo "FAIL  $*"; fail=1; }
warn() { echo "WARN  $*"; }
. /etc/os-release
[ "$ID" = debian ] && [ "$VERSION_ID" = 13 ] && ok "Debian 13 ($PRETTY_NAME)" || bad "Debian 13 required, found: $PRETTY_NAME"
[ "$(dpkg --print-architecture)" = amd64 ] && ok "amd64" || bad "amd64 required"
[ -d /run/systemd/system ] && ok "systemd" || bad "systemd required"
[ "$(systemctl is-active ssh.socket 2>/dev/null)" = active ] && bad "ssh.socket is active (a port change would need the socket unit: unsupported)" || ok "ssh.socket not active"
[ "$(sshd -T 2>/dev/null | grep -c '^port ')" = 1 ] && sshd -T 2>/dev/null | grep -qx 'port 22' && ok "sshd listens on port 22 only" || bad "sshd must listen on port 22 only (the runbook starts from there)"
virt=$(systemd-detect-virt 2>/dev/null)
case "$virt" in openvz|lxc|lxc-libvirt|docker|systemd-nspawn|podman|container-other) bad "container ($virt): kernel modules cannot be built or loaded";; *) ok "virtualisation: ${virt:-none}";; esac
ip -4 addr show | grep -qw "$IP" && ok "$IP is configured on an interface" || bad "$IP is not on any interface (NATed address: the firewall rules of this runbook would not match)"
WAN=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
[ -n "$WAN" ] && ok "default route via interface $WAN" || bad "no IPv4 default route"
ram=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo); cpu=$(nproc); disk=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
[ "$ram" -ge 900 ] && ok "RAM ${ram} MB, ${cpu} vCPU" || bad "RAM ${ram} MB (900 MB minimum)"
[ "$ram" -lt 1800 ] && warn "RAM under 1.8 GB: the build is tight, swap is added in 05-host.sh"
[ "$disk" -ge 5 ] && ok "free disk ${disk} GB" || bad "free disk ${disk} GB (5 GB minimum)"
ip route | grep -qE '^10\.89\.37\.' && bad "10.89.37.0/24 is already routed here (tunnel subnet clash)" || ok "tunnel subnet 10.89.37.0/24 is free"
for p in 80 443; do ss -tlnH | awk '{print $4}' | grep -Eq "(^|:)$p\$" && bad "TCP $p is already in use" || ok "TCP $p is free"; done
ss -ulnH | awk '{print $4}' | grep -Eq '(^|:)443$' && bad "UDP 443 is already in use" || ok "UDP 443 is free"
{ command -v nginx || command -v docker || [ -e /usr/local/x-ui ]; } >/dev/null 2>&1 && bad "the VPS is not empty (nginx, docker or x-ui present)" || ok "no nginx, docker or x-ui"
[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] && ok "clock synchronized" || warn "clock not synchronized (Reality needs a correct clock)"
ip -6 addr show scope global | grep -q inet6 && echo "INFO  global IPv6 address present (stays unused by the tunnel)" || echo "INFO  no global IPv6"
echo "INFO  kernel $(uname -r)"

echo 'DPkg::Lock::Timeout "300";' > /etc/apt/apt.conf.d/80-lock-timeout      # first-boot cloud-init/apt-daily may hold the dpkg lock
{ apt-get update -qq < /dev/null && apt-get install -y -qq curl ca-certificates < /dev/null; } \
  || bad "apt-get update/install failed (first-boot apt lock? wait 2 minutes and rerun A2: not a verdict on the VPS)"
case "$(uname -r)" in
  *+deb13-amd64) ok "standard Debian kernel $(uname -r) (the validated one)";;
  *+deb13-cloud-amd64) warn "cloud-flavour kernel $(uname -r): the module is built against linux-headers-cloud-amd64; this flavour was not validated";;
  *) bad "kernel $(uname -r) is neither the standard nor the cloud amd64 flavour (the AmneziaWG module could not be built)";;
esac
FL=$(uname -r | sed 's/^[^-]*-//')
c=$(apt-cache policy "linux-headers-$FL" | awk '/Candidate/ {print $2}')
[ -n "$c" ] && [ "$c" != "(none)" ] && ok "kernel headers package linux-headers-$FL available ($c)" || bad "linux-headers-$FL not available (the AmneziaWG module cannot be built)"
seen=$(curl -4 -s -m 10 https://api.ipify.org)
[ "$seen" = "$IP" ] && ok "outbound traffic leaves as $IP" || warn "outbound address is '${seen:-unknown}', not $IP"

echo; echo "== server uplink (control for the workstation test)"
d=$(curl -4 -s -m 25 -o /dev/null -w '%{speed_download}' https://fsn1-speed.hetzner.com/100MB.bin)
u=$(head -c 25000000 /dev/zero | curl -4 -s -m 30 -o /dev/null -w '%{speed_upload}' -X POST --data-binary @- https://speed.cloudflare.com/__up)
awk -v d="${d:-0}" -v u="${u:-0}" 'BEGIN { printf "server download %.0f Mbit/s, upload %.0f Mbit/s\n", d * 8 / 1e6, u * 8 / 1e6 }'
echo; [ "$fail" = 0 ] && echo "RESULT: preconditions met" || echo "RESULT: preconditions FAILED"
exit "$fail"
```

```bash file=reach.sh
#!/usr/bin/env bash
# Is this server's address welcome at popular services? Sends one GET per target FROM THE SERVER (IPv4, browser
# headers, redirects followed) and sorts each answer into OK / CHALL / BLOCK / FAIL / ODD. Read-only, needs no root.
#
#   bash reach.sh <SERVER_IP>     # exit 0: nothing to look at; 1: BLOCK, FAIL or ODD seen
#
# OK     answered with 2xx, 3xx, 401, 404 or 405 (401/404/405: the service is there, the endpoint wants a login)
# CHALL  a Cloudflare "Just a moment" challenge: it wants a browser and does not refuse the address by itself
# BLOCK  403, 429, 451 or 999; a captcha or "sorry" page; YouTube's bot check
# FAIL   no HTTP answer at all (DNS failure, timeout, reset): the address or the name is cut off
# ODD    any other 4xx or a 5xx: the service is unhappy; try again later
# CHALL and BLOCK are leads, not verdicts: some sites turn plain-curl clients away from clean addresses. Compare with
# a control (the same request from another address, or a real browser through the VPN) before blaming the address.

shopt -s nocasematch   # the [[ =~ ]] tests below ignore case
UA='Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0'
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# class;name;url;extra regex (case-insensitive, searched in the body; a match means BLOCK)
TARGETS='
social;YouTube (watch page);https://www.youtube.com/watch?v=dQw4w9WgXcQ;"playabilityStatus":\{"status":"(LOGIN_REQUIRED|UNPLAYABLE)"
social;Google Search;https://www.google.com/search?q=weather&hl=en;
social;Instagram;https://www.instagram.com/;
social;Facebook;https://www.facebook.com/;
social;X (Twitter);https://x.com/;
social;TikTok;https://www.tiktok.com/;
social;Telegram (t.me);https://t.me/telegram;
social;WhatsApp Web;https://web.whatsapp.com/;
social;Reddit;https://www.reddit.com/;
social;LinkedIn;https://www.linkedin.com/;
social;Pinterest;https://www.pinterest.com/;
social;Discord;https://discord.com/;
social;Twitch;https://www.twitch.tv/;
social;Netflix;https://www.netflix.com/;
social;Spotify (web player);https://open.spotify.com/;
social;Wikipedia;https://en.wikipedia.org/wiki/Main_Page;
social;Snapchat;https://www.snapchat.com/;
social;Threads;https://www.threads.com/;
social;Bluesky;https://bsky.app/;
social;ChatGPT;https://chatgpt.com/;
dev;GitHub;https://github.com/;
dev;GitHub API;https://api.github.com/;
dev;GitHub raw;https://raw.githubusercontent.com/torvalds/linux/master/README;
dev;GitLab;https://gitlab.com/;
dev;Bitbucket;https://bitbucket.org/;
dev;npm registry;https://registry.npmjs.org/left-pad;
dev;PyPI;https://pypi.org/simple/pip/;
dev;Docker Hub registry;https://registry-1.docker.io/v2/;
dev;GitHub container registry;https://ghcr.io/v2/;
dev;crates.io index;https://index.crates.io/config.json;
dev;Go module proxy;https://proxy.golang.org/github.com/gin-gonic/gin/@v/list;
dev;Maven Central;https://repo.maven.apache.org/maven2/junit/junit/maven-metadata.xml;
dev;Stack Overflow;https://stackoverflow.com/;
dev;Hugging Face;https://huggingface.co/;
dev;Cloudflare;https://www.cloudflare.com/;
dev;AWS;https://aws.amazon.com/;
dev;Microsoft Learn;https://learn.microsoft.com/;
dev;ACME (letsencrypt.org);https://acme-v02.api.letsencrypt.org/directory;
dev;OpenAI API;https://api.openai.com/v1/models;
dev;Anthropic API;https://api.anthropic.com/;
'

BAD_TITLE='attention required|access denied|forbidden|blocked|captcha|robot|unusual traffic|verify you|security check|are you human'

ip=$(curl -4 -s --max-time 8 https://api.ipify.org)
echo "egress address seen from outside: ${ip:-unknown}"
if [ -n "$1" ] && [ "$ip" != "$1" ]; then
  echo "WARNING: expected $1; this test describes another address"
fi
echo

n_ok=0; n_chall=0; n_block=0; n_fail=0; n_odd=0
while IFS=';' read -r class name url extra; do
  [ -n "$url" ] || continue
  out=$(curl -4 -sS -L --max-redirs 5 --connect-timeout 8 --max-time 20 --compressed -A "$UA" \
    -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
    -H 'Accept-Language: en-US,en;q=0.5' -H 'Upgrade-Insecure-Requests: 1' \
    -H 'Sec-Fetch-Dest: document' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Site: none' \
    -D "$TMP/h" -o "$TMP/b" -w '%{http_code} %{time_total} %{url_effective}' "$url" 2>"$TMP/e")
  rc=$?
  read -r code secs eff <<<"$out"
  title=$(grep -aioP '<title[^>]*>\K[^<]{0,70}' "$TMP/b" 2>/dev/null | head -1 | tr -d '\r\n')
  # what the page says, for the report: the title, else the first visible words
  note=${title:-$(perl -0pe 's/<(style|script|svg)\b.*?<\/\1>//gis; s/<[^>]+>/ /g; s/\s+/ /g' "$TMP/b" 2>/dev/null | head -c 80)}
  if [ "$code" = 000 ]; then
    v=FAIL; note="curl $rc: $(head -c 100 "$TMP/e" | tr -d '\r\n')"
  elif grep -aqi '^cf-mitigated: challenge' "$TMP/h" 2>/dev/null || [[ $title == 'Just a moment'* ]]; then
    v=CHALL; note='Cloudflare challenge (needs a browser)'
  elif [[ $code =~ ^(403|429|451|999)$ ]]; then
    v=BLOCK
  elif [[ $eff =~ /sorry/|captcha|/challenge|/blocked ]]; then
    v=BLOCK; note="redirected to $eff"
  elif [[ -n $title && $title =~ ($BAD_TITLE) ]]; then
    v=BLOCK
  elif [ -n "$extra" ] && grep -aqiE "$extra" "$TMP/b"; then
    v=BLOCK; note='the page matches this target'"'"'s bot-check pattern'
  elif [[ $code -ge 400 && ! $code =~ ^(401|404|405)$ ]]; then
    v=ODD
  else
    v=OK; note=
  fi
  case $v in OK) ((n_ok++));; CHALL) ((n_chall++));; BLOCK) ((n_block++));; FAIL) ((n_fail++));; ODD) ((n_odd++));; esac
  printf '%-5s %-6s %-26s %3s %5.2fs %s\n' "$v" "$class" "$name" "$code" "$secs" "$note"
done <<<"$TARGETS"

echo
echo "summary: $n_ok OK, $n_chall CHALL, $n_block BLOCK, $n_fail FAIL, $n_odd ODD (of $((n_ok + n_chall + n_block + n_fail + n_odd)))"
[ $((n_block + n_fail + n_odd)) -eq 0 ]
```

```bash file=blocklists.sh
#!/usr/bin/env bash
# Is the address on a blocklist, and do Russian vantage points reach it? Runs on the workstation (curl + awk), no login.
# Usage: bash blocklists.sh <IP> [TCP port to probe from Russia, default 22]
# Third-party data (antifilter.download mirrors Roskomnadzor's registry; check-host.net probes): indicative, not proof.
IP=${1:?IP}; PORT=${2:-22}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

echo "== 1. Roskomnadzor registry (antifilter.download): exact address and listed subnets"
AWKP='function n(s, a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
BEGIN { t = n(T); split(T, q, "."); pfx = q[1] "." q[2] "." q[3] "." }
{ split($1, p, "/"); b = n(p[1]); m = (p[2] == "" ? 32 : p[2]); z = 2 ^ (32 - m); lo = int(b / z) * z
  if (t >= lo && t < lo + z) hit = hit " " $1
  if (index($1, pfx) == 1) nb++ }
END { print "match:" hit; print "same-/24 entries:" nb + 0 }'
for f in ip subnet; do
  code=$(curl -s -m 40 -o "$T/$f.lst" -w '%{http_code}' "https://antifilter.download/list/$f.lst")
  if [ "$code" != 200 ] || [ ! -s "$T/$f.lst" ]; then echo "$f.lst: NOT CHECKED (http $code)"; continue; fi
  r=$(awk -v T="$IP" "$AWKP" "$T/$f.lst"); m=$(printf '%s\n' "$r" | sed -n 's/^match://p'); nb=$(printf '%s\n' "$r" | sed -n 's/^same-\/24 entries://p')
  [ -z "${m# }" ] && v="not listed" || v="LISTED ($m)"
  echo "$f.lst ($(wc -l < "$T/$f.lst") lines): $v; other entries in the same /24: $nb"
done
echo "-> LISTED = no-go. Neighbours in the /24 are a warning (the range is being watched), not a verdict."

echo; echo "== 2. Mail/abuse DNS blocklists (DNS over HTTPS; 'unknown' = the list refused the resolver)"
rev=$(echo "$IP" | awk -F. '{print $4 "." $3 "." $2 "." $1}')
for z in zen.spamhaus.org bl.spamcop.net b.barracudacentral.org dnsbl.dronebl.org all.s5h.net; do
  r=$(curl -s -m 10 "https://dns.google/resolve?name=$rev.$z&type=A")
  a=$(printf '%s' "$r" | grep -oE '"data":"127\.[0-9.]+"' | head -1 | cut -d'"' -f4)
  case "$a" in
    "") s=$(printf '%s' "$r" | grep -oE '"Status":[0-9]+' | cut -d: -f2); [ "$s" = 3 ] && v="not listed" || v="unknown (DoH status ${s:-none})";;
    127.255.255.*) v="unknown (resolver refused)";;
    *) v="LISTED ($a)";;
  esac
  printf '%-24s %s\n' "$z" "$v"
done

echo; echo "== 3. Reachability from Russian vantage points (check-host.net), TCP $PORT and ping"
nodes=$(curl -s -m 20 -H 'Accept: application/json' https://check-host.net/nodes/hosts | grep -oE '"ru[0-9]+\.node\.check-host\.net"' | tr -d '"')
N=""; for x in $nodes; do N="$N&node=$x"; done
[ -n "$N" ] || { echo "check-host.net unavailable: NOT CHECKED"; exit 0; }
ch() { # ch <check-tcp|check-ping|check-http> <host>: raw JSON result
  local id r=""
  id=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/$1?host=$2$N" | grep -oE '"request_id":"[^"]+"' | cut -d'"' -f4)
  [ -n "$id" ] || { echo '{"check-host.node":null}'; return; }
  for i in 1 2 3 4 5 6 7 8; do
    sleep 4; r=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    case "$r" in *null*|"") ;; *) break;; esac
  done
  [ -n "$r" ] || r='{"check-host.node":null}'
  printf '%s' "$r"
}
show() { # show <tcp|ping|http>: one line per node from the JSON on stdin
  sed -e 's/^[[:space:]]*{[[:space:]]*//' -e 's/[[:space:]]*}[[:space:]]*$//' -e 's/\(\]\|null\)[[:space:]]*,[[:space:]]*"ru/\1\n"ru/g' | while IFS= read -r l || [ -n "$l" ]; do
    n=${l#\"}; n=${n%%.node*}
    case $1 in
      tcp)  case $l in *null) v="NO RESULT";; *'"time"'*) v=OK;; *) v="FAIL $(printf '%s' "$l" | grep -oE '"error": *"[^"]*"' | head -1)";; esac;;
      ping) case $l in *null) v="NO RESULT";; *) v="$(printf '%s' "$l" | grep -o '"OK"' | wc -l)/4 replies";; esac;;
      http) case $l in *null) v="NO RESULT";; *'"OK","200"'*) v=OK;; *) v="FAIL $l";; esac;;
    esac
    echo "  $n: $v"
  done
}
echo "TCP $PORT:"; ch check-tcp "$IP:$PORT" | show tcp
echo "ping:";      ch check-ping "$IP" | show ping
[ -n "${HTTPS_URL:-}" ] && { echo "HTTPS $HTTPS_URL:"; ch check-http "$HTTPS_URL" | show http; }
echo "-> TCP FAIL from most Russian nodes on a fresh VPS (port 22 open) = the range is cut off from Russia: no-go."
```

```bash file=01-user.sh
#!/usr/bin/env bash
# As root over the initial SSH session (port 22). Usage: bash 01-user.sh <ADMIN_USER>
# Needs /root/.admin_key.pub (the workstation's public key), written by the caller first. Prints REBOOT-NEEDED if so.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}
export DEBIAN_FRONTEND=noninteractive
. /etc/os-release
[ "$ID" = debian ] && [ "$VERSION_ID" = 13 ] || { echo "ABORT: Debian 13 required, found $PRETTY_NAME"; exit 1; }
[[ "$ADMIN" =~ ^[a-z][a-z0-9_-]{2,30}$ ]] || { echo "ABORT: bad user name"; exit 1; }
! id "$ADMIN" >/dev/null 2>&1 || { echo "ABORT: user $ADMIN already exists"; exit 1; }
[ -s /root/.admin_key.pub ] || { echo "ABORT: /root/.admin_key.pub missing"; exit 1; }

echo 'DPkg::Lock::Timeout "300";' > /etc/apt/apt.conf.d/80-lock-timeout      # first-boot cloud-init/apt-daily may hold the dpkg lock
apt-get update -qq < /dev/null
apt-get -y -qq -o Dpkg::Options::=--force-confold dist-upgrade < /dev/null
apt-get install -y -qq sudo ufw curl ca-certificates python3 sqlite3 openssl iproute2 iputils-ping nftables < /dev/null

useradd -m -s /bin/bash -G sudo "$ADMIN"
install -d -m 700 -o "$ADMIN" -g "$ADMIN" "/home/$ADMIN/.ssh"
install -m 600 -o "$ADMIN" -g "$ADMIN" /root/.admin_key.pub "/home/$ADMIN/.ssh/authorized_keys"
rm -f /root/.admin_key.pub
ssh-keygen -lf "/home/$ADMIN/.ssh/authorized_keys"

# `sudo: unable to resolve host` otherwise
if ! getent hosts "$(hostname)" > /dev/null; then
  cp -a /etc/hosts /etc/hosts.bak.pre-hardening
  if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $(hostname)/" /etc/hosts
  else echo "127.0.1.1 $(hostname)" >> /etc/hosts; fi
fi
grep -rqs manage_etc_hosts /etc/cloud/ && echo "WARN: cloud-init may rewrite /etc/hosts at boot"

newest=$(ls /boot/vmlinuz-* | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)
if [ -e /run/reboot-required ] || [ "$newest" != "$(uname -r)" ]; then echo "REBOOT-NEEDED (running $(uname -r), newest $newest)"; else echo "reboot not needed"; fi
echo "01-user OK"
```

```bash file=02-ssh-fw.sh
#!/usr/bin/env bash
# As root over the initial SSH session (port 22). Usage: bash 02-ssh-fw.sh <SSH_PORT>
# Firewall on (22 + SSH_PORT open), sshd on both ports, no root login, no passwords. Arms a 15-minute dead-man's switch
# that undoes the sshd change (not the firewall rules) unless 03-lockdown.sh cancels it after the new path is proven.
set -euo pipefail
SSH_PORT=${1:?SSH_PORT}
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 20000 ] && [ "$SSH_PORT" -le 31999 ] || { echo "ABORT: SSH_PORT must be 20000-31999"; exit 1; }
other=$(ss -tlnpH | awk -v p=":${SSH_PORT}\$" '$4 ~ p && $0 !~ /sshd/' || true)      # sshd's own listener (a rerun) is fine
[ -z "$other" ] || { echo "ABORT: port $SSH_PORT is used by another process"; exit 1; }

ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'ssh (temporary, remove after migration)'
ufw allow "${SSH_PORT}/tcp" comment 'ssh'
ufw --force enable

systemctl stop ssh-harden-revert.timer 2>/dev/null || true       # a switch left over from an aborted earlier run
systemd-run --quiet --unit=ssh-harden-revert --on-active=900 \
  /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/00-hardening.conf && systemctl reload ssh'
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
# Managed by the vpn runbook. Drop-ins are read before sshd_config; first value wins.
Port 22
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
chmod 644 /etc/ssh/sshd_config.d/00-hardening.conf
sshd -t && echo "sshd -t OK"
sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication)'
systemctl reload ssh
ss -tlnp | grep sshd
ufw status verbose | head -12
echo "02-ssh-fw OK: prove the admin login on port $SSH_PORT within 15 minutes"
```

```bash file=03-lockdown.sh
#!/usr/bin/env bash
# As root through sudo (admin user, new SSH port). Usage: bash 03-lockdown.sh <ADMIN_USER> <SSH_PORT>
# Cancels the dead-man's switch of 02, closes port 22, then fail2ban, automatic security updates, scheduled reboot.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}; SSH_PORT=${2:?SSH_PORT}
export DEBIAN_FRONTEND=noninteractive

# the caller proved the new path; refuse to close port 22 unless sshd and ufw really serve the new port
[ "$SSH_PORT" != 22 ] || { echo "ABORT: SSH_PORT is 22: run the port migration (02-ssh-fw) first"; exit 1; }
ss -tlnH | awk '{print $4}' | grep -E ":${SSH_PORT}\$" > /dev/null || { echo "ABORT: sshd does not listen on $SSH_PORT"; exit 1; }
ufw status | grep -E "^${SSH_PORT}/tcp +ALLOW" > /dev/null || { echo "ABORT: no ufw rule for $SSH_PORT"; exit 1; }
systemctl stop ssh-harden-revert.timer 2>/dev/null || true
sed -i '/^Port 22$/d' /etc/ssh/sshd_config.d/00-hardening.conf
sshd -t && systemctl reload ssh
ufw --force delete allow 22/tcp                 # removes the v4 and v6 rules
ss -tlnp | grep sshd

# fail2ban last on purpose: its default jail on port 22 would ban the workstation during the port migration
apt-get install -y -qq fail2ban < /dev/null
cat > /etc/fail2ban/jail.d/sshd-hardening.local <<EOF
# Managed by the vpn runbook.
[sshd]
enabled  = true
port     = ${SSH_PORT}
maxretry = 5
findtime = 10m
bantime  = 1h
bantime.increment = true
bantime.maxtime   = 1w
EOF
fail2ban-client -t
systemctl restart fail2ban
systemctl is-active fail2ban; systemctl is-enabled fail2ban
for i in $(seq 1 30); do fail2ban-client status sshd > /dev/null 2>&1 && break; sleep 1; done
fail2ban-client status sshd
fail2ban-client set sshd banip 192.0.2.1      # documentation address: cannot affect anyone
for i in $(seq 1 10); do nft list table inet f2b-table 2> /dev/null | grep dport > /dev/null && break; sleep 1; done
nft list table inet f2b-table | grep dport
fail2ban-client set sshd unbanip 192.0.2.1

apt-get install -y -qq unattended-upgrades < /dev/null
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
// Managed by the vpn runbook.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52unattended-upgrades-local <<'EOF'
// Managed by the vpn runbook. Read after 50unattended-upgrades, so it overrides it.
// unattended-upgrades itself never reboots. Reboots are done by reboot-if-required.timer
// (03:00 Moscow time, only when /run/reboot-required exists).
Unattended-Upgrade::Automatic-Reboot "false";
EOF
apt-config dump | grep -E 'APT::Periodic::(Update-Package-Lists|Unattended-Upgrade)|Unattended-Upgrade::Automatic-Reboot '
systemctl start apt-daily.service apt-daily-upgrade.service
[ "$(systemctl show -p Result --value apt-daily-upgrade.service)" = success ] || { echo "FAIL: apt-daily-upgrade did not succeed"; exit 1; }
systemctl list-timers 'apt-daily*' --no-pager

cat > /etc/systemd/system/reboot-if-required.service <<'EOF'
# Managed by the vpn runbook.
[Unit]
Description=Reboot if a package update requires it
# Only reboot when an update asked for it; otherwise this unit is skipped.
ConditionPathExists=/run/reboot-required

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
EOF
cat > /etc/systemd/system/reboot-if-required.timer <<'EOF'
# Managed by the vpn runbook.
[Unit]
Description=Reboot if required, daily at 03:00 Moscow time

[Timer]
# systemd evaluates the zone suffix itself, so this stays 03:00 Moscow time
# regardless of the server's own timezone or its DST changes.
OnCalendar=*-*-* 03:00:00 Europe/Moscow
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
chmod 644 /etc/systemd/system/reboot-if-required.{service,timer}
systemd-analyze verify /etc/systemd/system/reboot-if-required.service /etc/systemd/system/reboot-if-required.timer
systemctl daemon-reload
systemctl enable --now reboot-if-required.timer
systemctl is-enabled reboot-if-required.timer; systemctl is-active reboot-if-required.timer
echo "03-lockdown OK: port 22 closed, fail2ban, updates, reboot timer"
```

```bash file=04-limits.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 04-limits.sh <ADMIN_USER> apply|cancel
# apply: arms a 3-minute dead-man's switch, writes the extra sshd limits, reloads sshd. The caller must then prove a
# FRESH admin login and run `cancel` (stops the switch). If nothing is done, the old config returns by itself.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}
case "${2:?apply|cancel}" in
  apply)
    systemctl stop sshd-limits-revert.timer 2>/dev/null || true     # a switch left over from an earlier apply
    systemd-run --quiet --unit=sshd-limits-revert --on-active=180 \
      /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/10-limits.conf && systemctl reload ssh'
    cat > /etc/ssh/sshd_config.d/10-limits.conf <<EOF
# Managed by the vpn runbook. Extra sshd limits; first value wins, so this beats sshd_config.
AllowUsers $ADMIN
MaxAuthTries 3
LoginGraceTime 20
X11Forwarding no
EOF
    chmod 644 /etc/ssh/sshd_config.d/10-limits.conf
    sshd -t && echo "sshd -t OK"
    sshd -T -C user="$ADMIN",host=client,addr=203.0.113.9 | grep -E '^(allowusers|maxauthtries|logingracetime|x11forwarding|allowtcpforwarding)'
    systemctl reload ssh
    echo "applied: prove a fresh login within 3 minutes, then run cancel" ;;
  cancel)
    systemctl stop sshd-limits-revert.timer
    systemctl is-active sshd-limits-revert.timer || true
    test -f /etc/ssh/sshd_config.d/10-limits.conf && echo "limits kept" ;;
  *) echo "usage: apply|cancel"; exit 2 ;;
esac
```

```bash file=05-host.sh
#!/usr/bin/env bash
# As root through sudo: BBR with fq, a 1 GiB swapfile, swappiness 10. Usage: bash 05-host.sh
set -euo pipefail
[ "$(findmnt -no FSTYPE /)" != btrfs ] || { echo "ABORT: btrfs root: fallocate swapfile is unsafe"; exit 1; }
echo tcp_bbr > /etc/modules-load.d/bbr.conf
modprobe tcp_bbr
cat > /etc/sysctl.d/90-bbr.conf <<'EOT'
# Managed by the vpn runbook.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOT
cat > /etc/sysctl.d/91-swap.conf <<'EOT'
# Managed by the vpn runbook.
vm.swappiness = 10
EOT
if [ ! -e /swapfile ]; then fallocate -l 1G /swapfile; chmod 600 /swapfile; mkswap /swapfile; fi
swapon --show=NAME | grep -qx /swapfile || swapon /swapfile
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
/usr/sbin/sysctl --system >/dev/null
echo "cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control) qdisc=$(cat /proc/sys/net/core/default_qdisc) swappiness=$(cat /proc/sys/vm/swappiness)"
/usr/sbin/swapon --show; free -m | sed -n 1,3p
[ "$(cat /proc/sys/net/ipv4/tcp_congestion_control)" = bbr ] && [ "$(cat /proc/sys/net/core/default_qdisc)" = fq ] || { echo "FAIL: bbr/fq not active"; exit 1; }
echo "05-host OK"
```

```bash file=10-web.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 10-web.sh <DOMAIN>
# nginx (port 80: ACME + redirect), Let's Encrypt certificate (HTTP-01, no contact email), the decoy site on 127.0.0.1:8443.
# The domain must already resolve to this server (A record, no AAAA).
set -euo pipefail
DOMAIN=${1:?DOMAIN}
PUB=$(curl -4 -s -m 10 https://api.ipify.org)
A=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=A" | grep -oE '"data":"[0-9.]+"' | cut -d'"' -f4 | tr '\n' ' ' || true)
AAAA=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=AAAA" | grep -oE '"data":"[0-9a-fA-F:.]*:[0-9a-fA-F:.]*"' | wc -l || true)
[ "${A% }" = "$PUB" ] || { echo "ABORT: $DOMAIN resolves to '${A% }', this server is $PUB"; exit 1; }
[ "$AAAA" = 0 ] || { echo "ABORT: $DOMAIN has an AAAA record: remove it (HTTP-01 would be validated over IPv6)"; exit 1; }
echo "DNS OK: $DOMAIN -> $PUB, no AAAA"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq < /dev/null
apt-get install -y -qq nginx certbot curl sqlite3 < /dev/null
mkdir -p /var/www/acme
cat > /etc/nginx/conf.d/10-http.conf <<EOT
# Managed by the vpn runbook. Port 80: ACME challenges and a redirect to https, nothing else.
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ { root /var/www/acme; default_type text/plain; }
    location / { return 301 https://$DOMAIN\$request_uri; }
}
EOT
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx
ufw allow 80/tcp

install -d /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/nginx-reload.sh <<'EOT'
#!/bin/sh
# Managed by the vpn runbook.
systemctl reload nginx
EOT
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/nginx-reload.sh
# staging first, so a mistake does not cost a rate-limited real order
certbot certonly --dry-run --webroot -w /var/www/acme -d "$DOMAIN" --register-unsafely-without-email --agree-tos --non-interactive
certbot certonly --webroot -w /var/www/acme -d "$DOMAIN" --register-unsafely-without-email --agree-tos --non-interactive
certbot certificates
certbot renew --dry-run --no-random-sleep-on-renew
systemctl list-timers certbot.timer --no-pager

install -d -m 755 /var/www/decoy
cat > /var/www/decoy/index.html <<'EOT'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Sign in</title>
<link rel="icon" href="data:,">
<style>
  :root { color-scheme: light dark; }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center; font: 16px/1.4 system-ui, sans-serif; background: #f3f4f6; color: #1f2937; }
  main { width: min(22rem, 90vw); padding: 2rem; background: #fff; border-radius: 12px; box-shadow: 0 2px 12px rgba(0,0,0,.08); }
  h1 { margin: 0 0 1.25rem; font-size: 1.35rem; font-weight: 600; }
  label { display: block; margin: .75rem 0 .25rem; font-size: .85rem; color: #4b5563; }
  input { box-sizing: border-box; width: 100%; padding: .55rem .7rem; font: inherit; border: 1px solid #d1d5db; border-radius: 8px; }
  button { margin-top: 1.25rem; width: 100%; padding: .6rem; font: inherit; color: #fff; background: #2563eb; border: 0; border-radius: 8px; cursor: pointer; }
  #err { min-height: 1.2rem; margin: .75rem 0 0; font-size: .85rem; color: #b91c1c; }
  @media (prefers-color-scheme: dark) {
    body { background: #111827; color: #e5e7eb; }
    main { background: #1f2937; box-shadow: none; }
    label { color: #9ca3af; }
    input { background: #111827; color: inherit; border-color: #374151; }
  }
</style>
</head>
<body>
<main>
  <h1>Sign in to your cloud</h1>
  <form id="f" autocomplete="on">
    <label for="u">Username</label>
    <input id="u" name="username" autocomplete="username" required>
    <label for="p">Password</label>
    <input id="p" name="password" type="password" autocomplete="current-password" required>
    <button type="submit">Sign in</button>
    <p id="err" role="alert"></p>
  </form>
</main>
<script>
document.getElementById('f').addEventListener('submit', function (e) {
  e.preventDefault();
  var err = document.getElementById('err');
  err.textContent = '';
  fetch('/api/login', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: this.username.value, password: this.password.value })
  }).then(function (r) { return r.json(); })
    .then(function (d) { err.textContent = d.error === 'user not found' ? 'User not found.' : 'Sign-in failed.'; })
    .catch(function () { err.textContent = 'Network error. Try again.'; });
});
</script>
</body>
</html>
EOT
chmod 644 /var/www/decoy/index.html
cat > /etc/nginx/conf.d/20-decoy.conf <<EOT
# Managed by the vpn runbook. Decoy site on loopback; Reality's "target" points here.
server {
    listen 127.0.0.1:8443 ssl default_server;
    http2 on;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:decoy:2m;
    ssl_session_timeout 1h;
    ssl_session_tickets off;

    root /var/www/decoy;

    location = / { try_files /index.html =404; }
    location = /api/login { default_type application/json; return 401 '{"error":"user not found"}'; }
    location / { return 404; }
}
EOT
nginx -t
systemctl reload nginx

H="--resolve $DOMAIN:8443:127.0.0.1"
[ "$(curl -sk $H -o /dev/null -w '%{http_code} h%{http_version}' https://$DOMAIN:8443/)" = "200 h2" ] || { echo "FAIL: decoy page is not 200/h2"; exit 1; }
[ "$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code}' https://$DOMAIN:8443/api/login)" = 401 ] || { echo "FAIL: decoy login is not 401"; exit 1; }
[ "$(curl -sk $H -o /dev/null -w '%{http_code}' https://$DOMAIN:8443/nope)" = 404 ] || { echo "FAIL: unknown path is not 404"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://$DOMAIN/x")" = 301 ] || { echo "FAIL: port 80 does not redirect"; exit 1; }
echo | openssl s_client -connect 127.0.0.1:8443 -servername "$DOMAIN" 2>/dev/null | grep -E 'subject=|issuer=|Verification'
echo "10-web OK"
```

```bash file=20-xui.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 20-xui.sh <DOMAIN> <SSH_PORT>
# 3x-ui v3.8.5 from the official release (three checksum sources), loopback-only panel and subscription server with random
# ports and paths, the systemd service, and the subscription proxy block inside the decoy vhost. Secrets go to
# /etc/x-ui/panel-credentials.env (root 600); nothing secret is printed.
set -euo pipefail
DOMAIN=${1:?DOMAIN}; SSH_PORT=${2:?SSH_PORT}
VER=v3.8.5
GH_DIGEST=$(curl -fsS --retry 3 --connect-timeout 15 https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/$VER \
  | python3 -c 'import sys, json; d = json.load(sys.stdin); print([a["digest"] for a in d["assets"] if a["name"] == "x-ui-linux-amd64.tar.gz"][0].split(":", 1)[-1])') || GH_DIGEST=
[ ${#GH_DIGEST} -eq 64 ] || { echo "ABORT: no sha256 digest from the GitHub API"; exit 1; }
BASE=https://github.com/MHSanaei/3x-ui/releases/download/$VER
D=/root/xui-dl; rm -rf $D; install -d -m 700 $D; cd $D
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz $BASE/x-ui-linux-amd64.tar.gz
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz.sha256 $BASE/x-ui-linux-amd64.tar.gz.sha256
file_sum=$(awk 'NR==1{print $1}' x-ui.tgz.sha256); actual=$(sha256sum x-ui.tgz | awk '{print $1}')
[ "$actual" = "$file_sum" ] && [ "$actual" = "$GH_DIGEST" ] && echo CHECKSUMS MATCH || { echo CHECKSUM MISMATCH; exit 1; }
[ "$(tar tzf x-ui.tgz | grep -cE '^/|(^|/)\.\./' || true)" = 0 ] || { echo "ABORT: the tarball has absolute or .. paths"; exit 1; }

test ! -e /usr/local/x-ui || { echo "/usr/local/x-ui exists, stop"; exit 1; }
tar -C /usr/local -xzf /root/xui-dl/x-ui.tgz
chown -R root:root /usr/local/x-ui && chmod -R go-w /usr/local/x-ui
chmod +x /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh /usr/local/x-ui/bin/xray-linux-amd64
install -m 755 /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
install -d -m 755 /var/log/x-ui
install -d -m 700 /etc/x-ui
/usr/local/x-ui/bin/xray-linux-amd64 version | sed -n 1p        # Xray 26.9.9 ...

rnd() { local s=""; while [ ${#s} -lt $1 ]; do s="$s$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"; done; printf '%s' "${s:0:$1}"; }
port() { shuf -i 20000-31999 -n 1; }
PANEL_PORT=$(port); SUB_PORT=$(port)
while [ "$SUB_PORT" = "$PANEL_PORT" ] || [ "$PANEL_PORT" = $SSH_PORT ] || [ "$SUB_PORT" = $SSH_PORT ]; do PANEL_PORT=$(port); SUB_PORT=$(port); done
PANEL_PATH=$(rnd 18); PANEL_USER=$(rnd 10); PANEL_PASS=$(rnd 20); SUB_PATH=$(rnd 24)
X=/usr/local/x-ui/x-ui
$X setting -username "$PANEL_USER" -password "$PANEL_PASS" -port "$PANEL_PORT" -webBasePath "$PANEL_PATH" >/dev/null
$X setting -listenIP 127.0.0.1 >/dev/null
umask 077
cat > /etc/x-ui/panel-credentials.env <<EOT
# Root-only. Written by 20-xui.sh. Never copy it into a repository or a chat.
PANEL_USER=$PANEL_USER
PANEL_PASS=$PANEL_PASS
PANEL_PORT=$PANEL_PORT
PANEL_PATH=$PANEL_PATH
SUB_PORT=$SUB_PORT
SUB_PATH=$SUB_PATH
EOT
chmod 600 /etc/x-ui/panel-credentials.env
# subscription settings, written before the first start so the sub server never binds a public address
DB=/etc/x-ui/x-ui.db
set_s() { if [ "$(sqlite3 $DB "select count(*) from settings where key='$1'")" = 0 ]; then
            sqlite3 $DB "insert into settings(key,value) values('$1','$2')"
          else sqlite3 $DB "update settings set value='$2' where key='$1'"; fi; }
set_s subEnable true
set_s subListen 127.0.0.1
set_s subPort "$SUB_PORT"
set_s subPath "/$SUB_PATH/"
set_s subURI "https://$DOMAIN/$SUB_PATH/"
set_s subJsonEnable false
set_s subClashEnable false
$X setting -show true | sed -E 's/(username|password|apiToken|webBasePath): .*/\1: <masked>/'

install -m 644 /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
systemctl daemon-reload
systemctl enable --now x-ui
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/" && break; sleep 1; done      # first start can be slow on one vCPU
systemctl is-enabled x-ui; systemctl is-active x-ui                      # enabled / active
ss -tlnpH | awk '{print $4, $6}' | sort
. /etc/x-ui/panel-credentials.env
curl -s -o /dev/null -w 'panel base path: %{http_code}\n' "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/"      # 200
curl -s -o /dev/null -w 'panel root     : %{http_code}\n' "http://127.0.0.1:$PANEL_PORT/"                  # 404
curl -s -o /dev/null -w 'sub unknown id : %{http_code}\n' "http://127.0.0.1:$SUB_PORT/$SUB_PATH/doesnotexist1234"   # 404
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/")" = 200 ] || { echo "FAIL: the panel does not answer on its base path"; exit 1; }
[ "$(systemctl is-active x-ui)" = active ] || { echo "FAIL: x-ui is not active"; exit 1; }

. /etc/x-ui/panel-credentials.env
DB=/etc/x-ui/x-ui.db
if [ "$(sqlite3 $DB "select count(*) from settings where key='subDomain'")" = 0 ]; then
  sqlite3 $DB "insert into settings(key,value) values('subDomain','$DOMAIN')"
else sqlite3 $DB "update settings set value='$DOMAIN' where key='subDomain'"; fi
if [ -e /root/20-decoy.conf.bak.step7 ]; then cp -a /root/20-decoy.conf.bak.step7 /etc/nginx/conf.d/20-decoy.conf; else cp -a /etc/nginx/conf.d/20-decoy.conf /root/20-decoy.conf.bak.step7; fi
python3 - "$SUB_PATH" "$SUB_PORT" "$DOMAIN" <<'PY'
import sys
sub_path, sub_port, domain = sys.argv[1:4]
p = '/etc/nginx/conf.d/20-decoy.conf'
s = open(p).read()
assert 'location ~' not in s, 'already patched'
block = f'''    # Subscription: one id per client, proxied to the panel's sub server on loopback.
    location ~ "^/{sub_path}/[A-Za-z0-9_-]{{8,64}}$" {{
        access_log off;
        proxy_pass http://127.0.0.1:{sub_port};
        proxy_http_version 1.1;
        proxy_set_header Host {domain};
        proxy_set_header Connection "";
        proxy_read_timeout 30s;
        proxy_intercept_errors on;
        error_page 400 403 404 405 500 502 503 504 =404 @decoy404;
    }}
    location @decoy404 {{ return 404; }}

'''
marker = '    location / { return 404; }'
assert marker in s
open(p, 'w').write(s.replace(marker, block + marker))
PY
nginx -t
systemctl restart x-ui
systemctl reload nginx
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$SUB_PORT/" && break; sleep 1; done      # the sub server needs a moment after the restart

. /etc/x-ui/panel-credentials.env; DOMAIN=$DOMAIN; H="--resolve $DOMAIN:8443:127.0.0.1"
curl -sk $H -o /tmp/b1 -w "%{http_code} %{size_download}\n" "https://$DOMAIN:8443/$SUB_PATH/doesnotexist1234"   # 404 146
curl -sk $H -o /tmp/b2 -w "%{http_code} %{size_download}\n" "https://$DOMAIN:8443/nope"                      # 404 146
cmp /tmp/b1 /tmp/b2 && echo identical || { echo "FAIL: an unknown subscription id differs from the decoy 404"; exit 1; }                                                                   # identical
curl -sk $H -o /dev/null -w '%{http_code}\n' "https://$DOMAIN:8443/$SUB_PATH/abc"                # 404 (id too short)
curl -sk $H -o /dev/null -w '%{http_code}\n' "https://$DOMAIN:8443/sub/doesnotexist1234"         # 404 (upstream default path)
[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "http://127.0.0.1:$SUB_PORT/$SUB_PATH/x1234567")" = 403 ] || { echo "FAIL: subDomain is not enforced"; exit 1; }   # 403 (subDomain enforced)
rm -f /tmp/b1 /tmp/b2
echo "20-xui OK"
```

```bash file=30-inbound.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 30-inbound.sh <DOMAIN> <SSH_PORT>
# VLESS + Reality inbound on 443 (target = the decoy, uTLS fingerprint firefox), the one client `main`, a check of the served
# share link, ufw 443/tcp, and removal of the panel API token. Keys and ids are generated here and never printed.
set -euo pipefail
umask 077
trap 'rm -f /tmp/inbound.json /tmp/client.json /tmp/body' EXIT
DOMAIN=${1:?DOMAIN}; SSH_PORT=${2:?SSH_PORT}
. /etc/x-ui/panel-credentials.env
X=/usr/local/x-ui
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/" && break; sleep 1; done
TOKEN=$($X/x-ui setting -getApiToken 2>/dev/null | grep -Eo 'apiToken: .+' | awk '{print $2}')
B="http://127.0.0.1:$PANEL_PORT/$PANEL_PATH"
auth="Authorization: Bearer $TOKEN"
KEYS=$($X/bin/xray-linux-amd64 x25519)
PRIV=$(printf '%s\n' "$KEYS" | awk -F': *' '/^PrivateKey/{print $2}')
PUB=$(printf '%s\n' "$KEYS" | awk -F': *' '/^(Password|PublicKey)/{print $2; exit}')
SID=$(openssl rand -hex 8)
SUBID=$(openssl rand -base64 48 | tr -dc 'a-z0-9' | head -c 24)
[ ${#PRIV} -ge 40 ] && [ ${#PUB} -ge 40 ] && [ ${#SUBID} -eq 24 ] || { echo "key generation failed"; exit 1; }
python3 - "$DOMAIN" "$PRIV" "$PUB" "$SID" > /tmp/inbound.json <<'PY'
import json, sys
domain, priv, pub, sid = sys.argv[1:5]
settings = {"clients": [], "decryption": "none", "fallbacks": []}
stream = {
  "network": "tcp", "security": "reality", "externalProxy": [],
  "realitySettings": {
    "show": False, "xver": 0, "target": "127.0.0.1:8443", "serverNames": [domain],
    "privateKey": priv, "minClientVer": "", "maxClientVer": "", "maxTimediff": 0,
    "shortIds": [sid],
    "settings": {"publicKey": pub, "fingerprint": "firefox", "serverName": "", "spiderX": "/", "mldsa65Verify": ""}
  },
  "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}}
}
sniffing = {"enabled": True, "destOverride": ["http", "tls", "quic"], "metadataOnly": False, "routeOnly": False}
print(json.dumps({
  "enable": True, "remark": "reality-443", "listen": "", "port": 443, "protocol": "vless",
  "expiryTime": 0, "total": 0, "tag": "in-443-tcp",
  "settings": json.dumps(settings), "streamSettings": json.dumps(stream), "sniffing": json.dumps(sniffing)
}))
PY
curl -s -H "$auth" -H 'Content-Type: application/json' -d @/tmp/inbound.json "$B/panel/api/inbounds/add" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("success:", d.get("success"), "|", d.get("msg")); sys.exit(0 if d.get("success") else 1)'
rm -f /tmp/inbound.json
IID=$(curl -s -H "$auth" "$B/panel/api/inbounds/list" | python3 -c 'import sys,json; d=json.load(sys.stdin); print([i["id"] for i in d["obj"] if i["port"]==443][0])')
python3 - "$SUBID" "$IID" > /tmp/client.json <<'PY'
import json, sys
print(json.dumps({"client": {"email": "main", "subId": sys.argv[1], "flow": "xtls-rprx-vision", "enable": True,
  "limitIp": 0, "totalGB": 0, "expiryTime": 0, "tgId": 0, "comment": ""}, "inboundIds": [int(sys.argv[2])]}))
PY
curl -s -H "$auth" -H 'Content-Type: application/json' -d @/tmp/client.json "$B/panel/api/clients/add" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("success:", d.get("success"), "|", d.get("msg")); sys.exit(0 if d.get("success") else 1)'
rm -f /tmp/client.json
printf 'SUB_ID=%s\n' "$SUBID" >> /etc/x-ui/panel-credentials.env          # appending keeps the file's mode 0600

sleep 15
ss -tlnpH | awk '{print $4, $6}' | sort | grep -E '(^|:)443 '

. /etc/x-ui/panel-credentials.env
curl -sk --resolve $DOMAIN:8443:127.0.0.1 -D - -o /tmp/body "https://$DOMAIN:8443/$SUB_PATH/$SUB_ID" | grep -iE '^(HTTP|content-type|profile-update-interval)'
python3 - <<'PY'
import base64, re, urllib.parse
txt = base64.b64decode(open('/tmp/body','rb').read()).decode().split()[0]
m = re.match(r'(\w+)://([^@]+)@([^:]+):(\d+)\?(.*?)(#.*)?$', txt)
scheme, uid, host, port, q, _ = m.groups(); p = dict(urllib.parse.parse_qsl(q))
print(scheme, host, port, {k: (p[k] if k in ('type','security','flow','sni','fp') else 'len %d' % len(p[k])) for k in ('type','security','flow','sni','fp','pbk','sid')})
PY
rm -f /tmp/body
ufw allow 443/tcp

echo | openssl s_client -connect 127.0.0.1:443 -servername $DOMAIN 2>/dev/null | grep -E 'subject=|issuer=|Verification'   # CN=$DOMAIN, Let's Encrypt, OK
curl -sk --resolve $DOMAIN:443:127.0.0.1 -o /dev/null -w '%{http_code} h%{http_version}\n' https://$DOMAIN/                # 200 h2
curl -sk --resolve $DOMAIN:443:127.0.0.1 -X POST -d '{}' -w ' %{http_code}\n' https://$DOMAIN/api/login                   # ... 401

sqlite3 /etc/x-ui/x-ui.db "delete from api_tokens"; sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens"   # 0
[ "$(sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens")" = 0 ] || { echo "FAIL: API tokens remain"; exit 1; }
echo "30-inbound OK"
```

```bash file=31-ru-block.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 31-ru-block.sh
# Xray routing: geosite:tld-ru, geosite:category-ru and geoip:ru go to `blocked`, domainStrategy IPIfNonMatch. Backs the
# database up, lets Xray test the candidate config, saves it through the panel API, restarts Xray (connections drop for a
# few seconds) and rolls back by itself if Xray does not return on 443. Refuses to run on a non-stock routing template.
set -u
umask 077
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
. /etc/x-ui/panel-credentials.env
P="${PANEL_PATH#/}"; P="${P%/}"; B="http://127.0.0.1:$PANEL_PORT${P:+/$P}"
J="$W/jar"
csrf() { curl -s -c "$J" -b "$J" "$B/csrf-token" | grep -o '"obj":"[^"]*"' | cut -d'"' -f4; }
api() { # api <path> [curl args]: POST with a fresh CSRF token on the logged-in session
  local p="$1"; shift
  curl -s -m 40 -c "$J" -b "$J" -X POST -H "X-CSRF-Token: $(csrf)" "$@" "$B/$p"
}
code="$(curl -s -c "$J" -b "$J" -o /dev/null -w '%{http_code}' -H "X-CSRF-Token: $(csrf)" \
  --data-urlencode "username=$PANEL_USER" --data-urlencode "password=$PANEL_PASS" "$B/login")"
unset PANEL_USER PANEL_PASS
[ "$code" = 200 ] || { echo "FAIL panel login http $code"; exit 1; }
systemctl start x-ui-backup.service || { echo "FAIL: no backup; nothing was changed"; exit 1; }
echo "backup: $(ls -1t /var/backups/x-ui/x-ui-*.db | head -1)"
api panel/api/xray/ > "$W/cur.json"
python3 - "$W" <<'PY' || exit 1
import json, sys
W = sys.argv[1]
d = json.load(open(W + "/cur.json"))
assert d["success"], d
o = json.loads(d["obj"]) if isinstance(d["obj"], str) else d["obj"]
x = o["xraySetting"]
if isinstance(x, str): x = json.loads(x)
open(W + "/orig.json", "w").write(json.dumps(x, indent=2))
open(W + "/url.txt", "w").write(o["outboundTestUrl"])
r = x["routing"]
assert r["domainStrategy"] == "AsIs" and len(r["rules"]) == 3, "template is not the expected stock one: " + json.dumps(r)
r["domainStrategy"] = "IPIfNonMatch"
r["rules"] += [{"type": "field", "domain": ["geosite:tld-ru", "geosite:category-ru"], "outboundTag": "blocked"},
               {"type": "field", "ip": ["geoip:ru"], "outboundTag": "blocked"}]
open(W + "/new.json", "w").write(json.dumps(x, indent=2))
print("new routing:", json.dumps(r))
PY
# Xray tests the candidate (the live config with the new routing) without touching the running instance
python3 - "$W" <<'PY' || exit 1
import json, sys
W = sys.argv[1]
c = json.load(open("/usr/local/x-ui/bin/config.json"))
c["routing"] = json.load(open(W + "/new.json"))["routing"]
json.dump(c, open(W + "/cand.json", "w"))
PY
out="$(XRAY_LOCATION_ASSET=/usr/local/x-ui/bin /usr/local/x-ui/bin/xray-linux-amd64 run -test -c "$W/cand.json" 2>&1)"; rc=$?
echo "$out" | tail -2
[ "$rc" = 0 ] || { echo "FAIL xray -test; nothing was applied"; exit 1; }
r="$(api panel/api/xray/update --data-urlencode "xraySetting@$W/new.json" --data-urlencode "outboundTestUrl@$W/url.txt")"
printf '%s' "$r" | grep -q '"success":true' || { echo "FAIL update: $r; nothing was applied"; exit 1; }
restart_and_wait() {
  api panel/api/server/restartXrayService > /dev/null
  for i in $(seq 1 25); do
    sleep 1
    ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && pgrep -f 'bin/xray-linux-amd64' > /dev/null \
      && grep -q 'geoip:ru' /usr/local/x-ui/bin/config.json && return 0
  done
  return 1
}
if restart_and_wait; then echo "PASS Xray restarted, listens on 443, live config has the RU rules"; else
  echo "FAIL Xray did not come back with the new rules: rolling back to the original template"
  api panel/api/xray/update --data-urlencode "xraySetting@$W/orig.json" --data-urlencode "outboundTestUrl@$W/url.txt"; echo
  api panel/api/server/restartXrayService > /dev/null; sleep 5
  ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && echo "rollback: 443 listening again" || echo "ROLLBACK FAILED"
  exit 1
fi
python3 -c 'import json; print(json.dumps(json.load(open("/usr/local/x-ui/bin/config.json"))["routing"]))'
```

```bash file=32-sub-url.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 32-sub-url.sh <DOMAIN>   -> prints the subscription URL (a SECRET: redirect it into a file)
set -eu
. /etc/x-ui/panel-credentials.env
printf 'https://%s/%s/%s\n' "${1:?DOMAIN}" "$SUB_PATH" "$SUB_ID"
```

```bash file=40-backup.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 40-backup.sh
# Daily consistent copy of the 3x-ui database at 04:30 server time, newest 7 kept, root only.
set -euo pipefail
cat > /usr/local/sbin/x-ui-backup.sh <<'EOT'
#!/bin/sh
# Managed by the vpn runbook. Daily consistent copy of the 3x-ui database, keep the newest 7.
set -eu
d=/var/backups/x-ui
install -d -m 700 "$d"
f="$d/x-ui-$(date +%Y%m%d-%H%M%S).db"
sqlite3 /etc/x-ui/x-ui.db ".backup '$f'"
chmod 600 "$f"
ls -1t "$d"/x-ui-*.db | tail -n +8 | xargs -r rm -f
EOT
chmod 755 /usr/local/sbin/x-ui-backup.sh
cat > /etc/systemd/system/x-ui-backup.service <<'EOT'
# Managed by the vpn runbook.
[Unit]
Description=Back up the 3x-ui database

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/x-ui-backup.sh
EOT
cat > /etc/systemd/system/x-ui-backup.timer <<'EOT'
# Managed by the vpn runbook. 04:30 server time, after the 03:00 Moscow reboot window.
[Unit]
Description=Daily 3x-ui database backup

[Timer]
OnCalendar=*-*-* 04:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOT
systemctl daemon-reload
systemctl enable --now x-ui-backup.timer
systemctl start x-ui-backup.service

systemctl is-enabled x-ui-backup.timer; systemctl is-active x-ui-backup.timer
systemctl show x-ui-backup.service -p Result
f=$(ls -1t /var/backups/x-ui/x-ui-*.db | head -1); sqlite3 "$f" 'pragma integrity_check'
for t in inbounds clients users settings; do echo "$t live=$(sqlite3 /etc/x-ui/x-ui.db "select count(*) from $t") backup=$(sqlite3 "$f" "select count(*) from $t")"; done
echo "40-backup OK"
```

```bash file=41-telegram.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 41-telegram.sh
# Needs ~/.tg.env of the admin user (two lines: TG_TOKEN=..., TG_CHAT_ID=..., mode 600); the script deletes it on exit.
# Tests the token and the chat id before changing anything, configures the panel's bot, restarts x-ui (Xray restarts: a few seconds).
set -u
ENVF="$(getent passwd "$SUDO_USER" | cut -d: -f6)/.tg.env"
trap 'rm -f "$ENVF"' EXIT
tg() { # tg <method> [curl args]; the token goes in through a curl config on stdin, not argv
  local m="$1"; shift
  printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TG_TOKEN" "$m" | curl -sS -m 20 -K - "$@"
}
# 1. the file must hold exactly the two lines, in the expected format
[ "$(grep -Ec '^(TG_TOKEN=[0-9]+:[A-Za-z0-9_-]+|TG_CHAT_ID=-?[0-9]+)$' "$ENVF")" = 2 ] || { echo "FAIL bad format"; exit 1; }
. "$ENVF"
# 2. token valid?
tg getMe | grep -q '"ok":true' || { echo "FAIL token rejected"; exit 1; }
# 3. chat id valid and the bot started? Nothing is changed before this passes.
tg sendMessage -d "chat_id=$TG_CHAT_ID" --data-urlencode "text=3x-ui setup: connectivity test. No action needed." \
  | grep -q '"ok":true' || { echo "FAIL sendMessage: wrong chat id, or the user never pressed Start in the bot; nothing was changed"; exit 1; }
# 4. fresh database backup
systemctl start x-ui-backup.service || { echo "FAIL: no backup; nothing was changed"; exit 1; }
# 5. configure; flags come BEFORE any positional argument
/usr/local/x-ui/x-ui setting -tgbottoken "$TG_TOKEN" -tgbotchatid "$TG_CHAT_ID" -enabletgbot 2>&1 | sed "s/$TG_TOKEN/<token>/g"
# 6. restart (restarts Xray: connections drop for a few seconds; SSH is not affected)
systemctl restart x-ui
for i in $(seq 1 20); do systemctl is-active --quiet x-ui && ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && break; sleep 1; done
systemctl is-active x-ui; ss -tlnH | awk '{print $4}' | grep -E '(^|:)443$'
# 7. the bot loop started
sleep 3; journalctl -u x-ui --since '-1 min' --no-pager | grep -i 'telegram' | sed "s/$TG_TOKEN/<token>/g"
sqlite3 /etc/x-ui/x-ui.db "select key, case when key='tgBotToken' and value<>'' then '<set>' else value end from settings where key like 'tg%' order by key"
# expected: tgBotChatId|<TG_CHAT_ID>   tgBotEnable|true   tgBotToken|<set>
```

```bash file=50-awg-install.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 50-awg-install.sh
# Amnezia package repo, kernel headers, DKMS, amneziawg (kernel module) and amneziawg-tools. Opens no port, starts no service.
#
# Trust: the repo is Amnezia's Launchpad PPA, suite `focal` (the project's own instructions for Debian). Its signing key
# fingerprint was read from the Launchpad API and from keyserver.ubuntu.com and the two agree; the key below is that
# key (public). The apt Release signature is checked by apt itself in `apt-get update`.
set -eu
export DEBIAN_FRONTEND=noninteractive
FPR=75C9DD72C799870E310542E24166F2C257290828

install -d -m 755 /etc/apt/keyrings
cat > /etc/apt/keyrings/amnezia.asc <<'KEYEOF'
-----BEGIN PGP PUBLIC KEY BLOCK-----
Version: Hockeypuck 2.2
Comment: Hostname: 

xsFNBGV0UhsBEAC33rMndHSN/k+u7gcZbh9/FjgYfGltQAtVe2QDxzn7UV+k/ChX
OrYRw6Izw/DrhaapkNCThK2jwJE64e0NjboLH7UrrmSJLXMfOlDFbyGJVRA+1sTB
lo7kKHY0xiZ1CHDzjKNV3czbesu80A9nuTZYyWHEn9ax6wsqKG3N8SvzQkUrIOVD
2wZjh0p273CCEGkBnax1ghAV3MF8OrsPU6FRJ+ZakzKbu54g68xoV+2813YECme0
JKsWfUUe/1uEJOXCvuACURSxnYr0sihJd8QI/jHSGlfeq72e5MflFEOrnu5xaDSJ
r2W5lvUetG7EGSxtNKd7Jm/KhUV04g7arA0qydRjRToW3QqyzG7VB2nXKz3AOBYN
earWAuBcTkfPvRVchxbjiYonKZA5tIlVrpawMZsdxKvYwl6LVnpBcccFWPhpudfy
4TpCqCxRoAanOCvSirI3/y7TcZMBw643SaxXi1ifGeg6eyMzrLtP3CeonKBHGzrt
1eeKGtEw/PFN4RmwpBePxi+uj0CoTD6zjCQa3c8EeB4Qz7tt6PnpibxdtZE8sBdd
51wSA/fPGi2tFph8IVAsws7oxcQxZYl8CyncKDLcoR4dxVHYdFEDDf1GjRjoQ3Ai
nD7fxD5qYzExe50DBVpuUbWcAiGICNxfvzQtUSRRtMoSHDcvzsy03KC6VwARAQAB
zR5MYXVuY2hwYWQgUFBBIGZvciBJdXJpaSBFZ29yb3bCwY4EEwEKADgWIQR1yd1y
x5mHDjEFQuJBZvLCVykIKAUCZXRSGwIbAwULCQgHAgYVCgkICwIEFgIDAQIeAQIX
gAAKCRBBZvLCVykIKBu5D/9akmHCHlUqm2RTTBeTMbLNGc0l6YugpPaCM6vz0O9k
BFP5PfRaNSRzyF7wHFHNY3JUHcor28my1fD8AE4+C3PwXz8tVYLh57UUsp4wjqHY
+MTl/1ngDViPGD3PRjB8ZlO+19yerfplZv1Jaw7FZZv2BZOAXb+ddqUG4EmlzOnC
EhcSDdFrzEBB3RGthjIb3QkKWKGbELDiMfogmsO9BE139Raiw23blagDrbnWsG4j
ReZeu3atjG6AW8eL7m+i7bKKshD2CYVMznI5cYGLMKo9w7sb33uylPj1Vx9O7joP
2GFf2rTpCY8wgzk7i1RqsipJ80u1/DY91Xdizv3f2BBe6UY7qHKoK00O11J0y8yU
is2Asycy33Wy51pf6rCFUBLQu+c1fEypHF6jqANmQwaH7pPBliy4gGWvrVggzV4m
xv7SnRiMi4PFyVwjKWm8dmuMxi/B9s++VG/ed+5aYgJYL58MohG3MUI/L58eitSC
DDcQ1iAnBmawnGMKPqzMgRFB3OU3wDwfh7LNVvQqWpQ4q7pr4Cq1CvZvGoggXWDo
1/vylPsRmiiuNetfsoVYmrkgtj1om07m5Xp1v4SyXJH11c3dc/xfMmn/4RlMWIpq
86IsOjpr3avsw3FVUNCgD5Wf5+rHG+7gNmM6Cm/F8MDfAnnRmsw4h6hgvcJNQT5D
ig==
=OY2W
-----END PGP PUBLIC KEY BLOCK-----
KEYEOF
chmod 644 /etc/apt/keyrings/amnezia.asc
if command -v gpg >/dev/null; then
  got=$(gpg --show-keys --with-colons /etc/apt/keyrings/amnezia.asc 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}')
  [ "$got" = "$FPR" ] || { echo "ABORT: key fingerprint is $got, expected $FPR"; exit 1; }
  echo "key fingerprint OK: $got"
else
  echo "gpg not installed: the fingerprint was checked on the workstation; apt verifies the signed Release next"
fi

cat > /etc/apt/sources.list.d/amnezia.sources <<'EOF'
Types: deb
URIs: https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu
Suites: focal
Components: main
Architectures: amd64
Signed-By: /etc/apt/keyrings/amnezia.asc
EOF

echo "--- apt-get update"
apt-get update 2>&1 | grep -E 'amnezia|launchpad|^(E|W):|Err' || true
apt-cache policy amneziawg amneziawg-dkms amneziawg-tools | grep -E '^[a-z]|Candidate'

echo "--- simulation"
FL=$(uname -r | sed 's/^[^-]*-//')       # amd64, or cloud-amd64 on a cloud-kernel image: headers must match the RUNNING kernel flavour
case "$FL" in amd64|cloud-amd64) ;; *) echo "ABORT: unsupported kernel flavour $FL"; exit 1;; esac
PKGS="linux-headers-$FL dkms amneziawg amneziawg-tools"
sim=$(apt-get -s install --no-install-recommends $PKGS 2>&1)
n=$(printf '%s\n' "$sim" | grep -c '^Inst' || true)
echo "$n packages would be installed, $(printf '%s\n' "$sim" | grep -c '^Remv' || true) removed"
printf '%s\n' "$sim" | awk '/^Inst/ {print $2}' | tr '\n' ' '; echo
if printf '%s\n' "$sim" | grep -q '^Remv'; then echo "ABORT: the install would remove packages"; printf '%s\n' "$sim" | grep '^Remv'; exit 1; fi
if [ "$n" -gt 90 ]; then echo "ABORT: more packages than expected (45 expected with --no-install-recommends)"; exit 1; fi
printf '%s\n' "$sim" | grep -E 'resolvconf|openresolv|network-manager|ifupdown' && { echo "ABORT: network-related package in the list"; exit 1; }

echo "--- install"
apt-get install -y --no-install-recommends $PKGS 2>&1 | tail -25

echo "--- checks"
dkms status
modprobe amneziawg && lsmod | grep -E '^amneziawg' || { echo "FAIL: module did not load"; exit 1; }
modinfo -F filename amneziawg; modinfo -F version amneziawg 2>/dev/null || true
awg --version 2>&1 | head -2
dpkg -l amneziawg amneziawg-dkms amneziawg-tools | awk '/^ii/ {print $2, $3}'
echo "man pages: $(ls /usr/share/man/man8 2>/dev/null | grep -i awg | tr '\n' ' ')"
```

```bash file=51-awg-genconf.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 51-awg-genconf.sh <SERVER_IP> [<AWG_PORT, default 443>]
# Keys, random AmneziaWG 3.1 obfuscation parameters, the server config and ONE shared client config. Opens no port, starts
# nothing, prints no secret (keys and parameters go to files, mode 600). Before anything is written, the parameters are applied to a
# throwaway interface and read back, so a rejected or silently ignored key stops the run. Refuses to overwrite an existing server
# config (re-running would rotate every key).
# Result: /etc/amnezia/amneziawg/awg0.conf (server), /root/awg-client.conf (fetch with 56-awg-client-file.sh, then shred).
set -eu
umask 077
SERVER_IP=${1:?usage: bash 51-awg-genconf.sh <SERVER_IP> [<AWG_PORT>]}
AWG_PORT=${2:-443}
CONF=/etc/amnezia/amneziawg/awg0.conf
[ ! -e "$CONF" ] || { echo "ABORT: $CONF exists; move it away first (re-running rotates every key)"; exit 1; }
command -v awg >/dev/null && modprobe amneziawg
install -d -m 700 /etc/amnezia/amneziawg

python3 - "$SERVER_IP" "$AWG_PORT" <<'PY'
import os, random, subprocess, sys, tempfile

R = random.SystemRandom()
SERVER_IP, PORT = sys.argv[1], int(sys.argv[2])
IF, SUBNET, SERVER_ADDR, PEER_ADDR, MTU = "awg0", "10.89.37", "10.89.37.1/24", "10.89.37.2/32", 1280
CONF, CLIENT = "/etc/amnezia/amneziawg/awg0.conf", "/root/awg-client.conf"


def run(*a, inp=None):
    return subprocess.run(a, input=inp, capture_output=True, text=True, check=True).stdout.strip()


def listening_udp():
    ports = set()
    for line in run("ss", "-ulnH").splitlines():
        ports.add(int(line.split()[3].rsplit(":", 1)[1]))
    return ports


def pick_params():
    jc = R.randint(4, 8)
    jmin = R.randint(64, 128)
    jmax = R.randint(jmin + 200, 900)
    while True:  # message sizes: init 148+S1, response 92+S2, cookie 64+S3 must all differ; S1 + 56 != S2
        s1, s2, s3, s4 = R.randint(16, 150), R.randint(16, 150), R.randint(12, 60), R.randint(12, 32)
        if s1 + 56 != s2 and len({148 + s1, 92 + s2, 64 + s3}) == 3:
            break
    while True:  # four disjoint ranges above WireGuard's own type values 1-4
        v = sorted(R.sample(range(5, 2**32 - 1), 8))
        rs = [(v[0], v[1]), (v[2], v[3]), (v[4], v[5]), (v[6], v[7])]
        if all(b - a >= 2**16 for a, b in rs):
            break
    R.shuffle(rs)
    p = [("Jc", jc), ("Jmin", jmin), ("Jmax", jmax), ("S1", s1), ("S2", s2), ("S3", s3), ("S4", s4)]
    p += [(f"H{i + 1}", f"{a}-{b}") for i, (a, b) in enumerate(rs)]
    # RandomTrailers is left out on purpose: in a module-to-module test it lost 22% of the packets alone and 41-48% with
    # HeaderProtectionKey (module 4569c4c, tools v3.1.20260812); HeaderProtectionKey alone is clean (0%)
    p += [("HeaderProtectionKey", run("awg", "genpsk"))]
    return p


def gate(params):
    """Apply the parameters to a throwaway interface and read them back. Returns (ok, message without values)."""
    name = "awgtst0"
    text = "[Interface]\nPrivateKey = %s\n%s\n\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = 10.255.255.2/32\n" % (
        run("awg", "genkey"), "\n".join(f"{k} = {v}" for k, v in params),
        run("awg", "pubkey", inp=run("awg", "genkey")), run("awg", "genpsk"))
    with tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False) as f:
        f.write(text)
    run("ip", "link", "add", "dev", name, "type", "amneziawg")
    try:
        r = subprocess.run(["awg", "setconf", name, f.name], capture_output=True, text=True)
        if r.returncode:
            return False, "awg setconf rejected the parameters: " + (r.stderr.strip().splitlines() or ["?"])[0][:80]
        shown = run("awg", "showconf", name)
        have = {l.split("=")[0].strip().lower() for l in shown.splitlines() if "=" in l}
        missing = [k for k, _ in params if k.lower() not in have]
        if missing:
            return False, "read back without: " + ", ".join(missing) + " (names present: " + ", ".join(sorted(have)) + ")"
        return True, "applied to a throwaway interface and read back: " + ", ".join(k for k, _ in params)
    finally:
        subprocess.run(["ip", "link", "del", "dev", name], capture_output=True)
        os.unlink(f.name)


for attempt in range(1, 6):
    params = pick_params()
    ok, msg = gate(params)
    print(f"gate attempt {attempt}: {'OK' if ok else 'FAILED'}: {msg}")
    if ok:
        break
else:
    sys.exit("ABORT: no parameter set was accepted; nothing written")

port = PORT
if port in listening_udp():
    sys.exit(f"ABORT: something already listens on UDP/{port}; nothing written")
skey, ckey = run("awg", "genkey"), run("awg", "genkey")
spub, cpub, psk = run("awg", "pubkey", inp=skey), run("awg", "pubkey", inp=ckey), run("awg", "genpsk")
obf = "\n".join(f"{k} = {v}" for k, v in params)

server = f"""[Interface]
Address = {SERVER_ADDR}
ListenPort = {port}
PrivateKey = {skey}
MTU = {MTU}
{obf}

[Peer]
PublicKey = {cpub}
PresharedKey = {psk}
AllowedIPs = {PEER_ADDR}
"""
client = f"""[Interface]
PrivateKey = {ckey}
Address = {PEER_ADDR}
DNS = 1.1.1.1, 9.9.9.9
MTU = {MTU}
{obf}

[Peer]
PublicKey = {spub}
PresharedKey = {psk}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = {SERVER_IP}:{port}
PersistentKeepalive = 25
"""
for path, text in ((CONF, server), (CLIENT, client)):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
subprocess.run(["awg-quick", "strip", CONF], capture_output=True, check=True)   # the server file parses (output discarded)
print(f"UDP port: {port}")
print(f"server config: {CONF} (600); client config: {CLIENT} (600); one shared peer {PEER_ADDR}")
PY

ls -l /etc/amnezia/amneziawg/awg0.conf /root/awg-client.conf | awk '{print $1, $3, $4, $5, $9}'
echo "client config sha256 (first 12): $(sha256sum /root/awg-client.conf | cut -c1-12)"
ip link show awgtst0 >/dev/null 2>&1 && echo "WARNING: throwaway interface still present" || echo "throwaway interface gone"
```

```bash file=52-awg-block.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 52-awg-block.sh <AWG_IF> <WAN_IF> <AWG_SUBNET> <AWG_PORT>      (awg0 <nic> 10.89.37.0/24 443)
# The Russian-destination and private-range block plus NAT for the tunnel, as an own nftables table `inet awg`; installs
# /usr/local/sbin/awg-block, its units and the fail-closed drop-in for awg-quick, then loads the table. Opens no port, touches no
# ufw rule. Re-running is safe: it rewrites the files and reloads the table atomically.
set -eu
IF=${1:?AWG_IF}; WAN=${2:?WAN_IF}; SUBNET=${3:?AWG_SUBNET}; PORT=${4:?AWG_PORT}

install -d -m 755 /etc/awg
cat > /etc/awg/awg.env <<EOF
# Managed by the vpn runbook. Not secret.
AWG_IF=$IF
WAN_IF=$WAN
AWG_SUBNET=$SUBNET
AWG_PORT=$PORT
EOF
chmod 644 /etc/awg/awg.env

cat > /usr/local/sbin/awg-block <<'PYEOF'
#!/usr/bin/env python3
"""Build and load the nftables table `inet awg` for the AmneziaWG tunnel (python3 standard library only).

  awg-block apply [--refresh] [--env FILE] [--geoip FILE] [--out FILE] [--dry-run]

The table drops IPv6 from the tunnel, rejects forwarded traffic to private ranges and to the Russian IPv4 ranges (read
from the panel's geoip.dat, the list Xray's geoip:ru rule uses), masquerades the tunnel subnet. Only traffic forwarded from the tunnel interface is matched; the host's own traffic is untouched.
--refresh: do nothing when geoip.dat and the env file are unchanged and the table is loaded (the daily timer).
"""
import argparse, hashlib, ipaddress, os, re, subprocess, sys

PRIVATE = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
           "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15", "224.0.0.0/3"]
MIN_RANGES = 5000          # a list shorter than this is a broken download or a wrong file: refuse it


def varint(b, i):
    r = s = 0
    while True:
        x = b[i]; i += 1; r |= (x & 0x7F) << s; s += 7
        if x < 0x80:
            return r, i


def fields(buf):
    k = 0
    while k < len(buf):
        t, k = varint(buf, k); wt = t & 7; fn = t >> 3
        if wt == 2:
            n, k = varint(buf, k); yield fn, buf[k:k + n]; k += n
        elif wt == 0:
            v, k = varint(buf, k); yield fn, v
        else:
            return


def ru_ipv4(data):
    nets = []
    for _, entry in fields(data):
        if not isinstance(entry, bytes):
            continue
        code, cidrs = None, []
        for fn, v in fields(entry):
            if fn == 1 and code is None and isinstance(v, bytes):
                code = v.decode()
            elif fn == 2 and isinstance(v, bytes):
                cidrs.append(v)
        if code != "RU":
            continue
        for c in cidrs:
            d = dict(fields(c))
            ip = d.get(1, b"")
            if len(ip) == 4:
                nets.append(ipaddress.IPv4Network((int.from_bytes(ip, "big"), d.get(2, 0)), strict=False))
    return list(ipaddress.collapse_addresses(nets))


def read_env(path):
    env = {}
    for line in open(path):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1); env[k.strip()] = v.strip()
    iface = re.compile(r"^[A-Za-z0-9_.-]{1,15}$")
    for k in ("AWG_IF", "WAN_IF"):
        if not iface.match(env.get(k, "")):
            sys.exit(f"awg-block: bad {k} in {path}")
    ipaddress.IPv4Network(env.get("AWG_SUBNET", ""), strict=True)
    if not 1 <= int(env.get("AWG_PORT", "0")) <= 65535:
        sys.exit(f"awg-block: bad AWG_PORT in {path}")
    return env


def elements(nets):
    items = [str(n) for n in nets]
    return ",\n      ".join(", ".join(items[i:i + 6]) for i in range(0, len(items), 6))


def render(env, ru):
    i, w = env["AWG_IF"], env["WAN_IF"]
    rules = [f'iifname "{i}" meta nfproto ipv6 counter drop']
    for s in ("private4", "ru4"):
        rules.append(f'iifname "{i}" ip daddr @{s} meta l4proto tcp counter reject with tcp reset')
        rules.append(f'iifname "{i}" ip daddr @{s} counter reject with icmpx type admin-prohibited')
    out = [
        "# Generated by /usr/local/sbin/awg-block. Do not edit; run `awg-block apply`.",
        "table inet awg", "delete table inet awg", "table inet awg {",
        f"  # Russian IPv4 ranges from geoip.dat: {len(ru)} ranges, {sum(n.num_addresses for n in ru):,} addresses",
        "  set ru4 {", "    type ipv4_addr", "    flags interval", "    elements = {", "      " + elements(ru), "    }", "  }",
        "  set private4 {", "    type ipv4_addr", "    flags interval", "    elements = {",
        "      " + elements(ipaddress.collapse_addresses(map(ipaddress.IPv4Network, PRIVATE))), "    }", "  }",
        "  chain forward {", "    type filter hook forward priority -10; policy accept;",
        *("    " + r for r in rules), "  }",
        "  chain postrouting {", "    type nat hook postrouting priority srcnat; policy accept;",
        f'    ip saddr {env["AWG_SUBNET"]} oifname "{w}" counter masquerade', "  }",
    ]
    return "\n".join(out + ["}", ""])


def nft(*args):
    return subprocess.run(["nft", *args], capture_output=True, text=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["apply"])
    ap.add_argument("--refresh", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="write the table file only; do not call nft")
    ap.add_argument("--env", default="/etc/awg/awg.env")
    ap.add_argument("--geoip", default="/usr/local/x-ui/bin/geoip.dat")
    ap.add_argument("--out", default="/etc/awg/awg-table.nft")
    a = ap.parse_args()

    env = read_env(a.env)
    data = open(a.geoip, "rb").read()
    stamp = hashlib.sha256(data + open(a.env, "rb").read()).hexdigest()
    stamp_file = a.out + ".sha256"
    if a.refresh and not a.dry_run and os.path.exists(stamp_file) and open(stamp_file).read().strip() == stamp \
            and nft("list", "table", "inet", "awg").returncode == 0:
        print("awg-block: unchanged"); return
    ru = ru_ipv4(data)
    total = sum(n.num_addresses for n in ru)
    if len(ru) < MIN_RANGES or not 20_000_000 < total < 100_000_000:
        sys.exit(f"awg-block: refusing the list: {len(ru)} ranges, {total:,} addresses (geoip.dat damaged or wrong file?)")
    text = render(env, ru)
    new = a.out + ".new"
    with open(new, "w") as f:
        f.write(text)
    if a.dry_run:
        print(f"awg-block: dry run, {len(ru)} ranges, {total:,} addresses, written to {new}"); return
    for step in (["-c", "-f", new], ["-f", new]):      # check first; `nft -f` is one atomic transaction
        r = nft(*step)
        if r.returncode != 0:
            sys.exit(f"awg-block: nft {' '.join(step)} failed, the loaded table is unchanged:\n{r.stderr}")
    os.replace(new, a.out)
    open(stamp_file, "w").write(stamp + "\n")
    print(f"awg-block: loaded table inet awg: {len(ru)} Russian ranges, {total:,} addresses")


main()
PYEOF
chmod 755 /usr/local/sbin/awg-block

cat > /etc/systemd/system/awg-block.service <<'EOF'
[Unit]
Description=AmneziaWG: Russian and private destination block, NAT (nftables table inet awg)

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/awg-block apply
ExecStop=/usr/sbin/nft delete table inet awg

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/awg-block-refresh.service <<'EOF'
[Unit]
Description=AmneziaWG block: reload the table when geoip.dat or the settings changed
After=awg-block.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/awg-block apply --refresh
EOF

cat > /etc/systemd/system/awg-block-refresh.timer <<'EOF'
[Unit]
Description=Daily check of geoip.dat for the AmneziaWG block

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF

# fail closed: the tunnel does not start (and stops with it) unless the block is loaded
install -d -m 755 "/etc/systemd/system/awg-quick@$IF.service.d"
cat > "/etc/systemd/system/awg-quick@$IF.service.d/10-block.conf" <<'EOF'
[Unit]
Requires=awg-block.service
After=awg-block.service
EOF

systemctl daemon-reload
/usr/local/sbin/awg-block apply
systemctl enable --now awg-block.service awg-block-refresh.timer
echo "--- state"
systemctl is-active awg-block.service
systemctl list-timers awg-block-refresh.timer --no-pager | head -3
nft list table inet awg | grep -vE '^\s+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' | head -40
```

```bash file=53-awg-firewall.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 53-awg-firewall.sh <SERVER_IP>
# IPv4 forwarding and the two ufw rules for the tunnel (UDP/443 to <SERVER_IP>, IPv4 only; the route rule limited to the tunnel
# subnet, else ufw also adds an IPv6 forward rule). Only ADDS allow rules. Reads names and port from /etc/awg/awg.env.
set -eu
SERVER_IP=${1:?usage: bash 53-awg-firewall.sh <SERVER_IP>}
. /etc/awg/awg.env
: "${AWG_IF:?}" "${WAN_IF:?}" "${AWG_PORT:?}"

echo "before: ip_forward=$(sysctl -n net.ipv4.ip_forward) ipv6_forwarding=$(sysctl -n net.ipv6.conf.all.forwarding) v6 default: $(ip -6 route show default | head -1)"
cat > /etc/sysctl.d/92-awg.conf <<CONF
# Managed by the vpn runbook: IPv4 forwarding for the AmneziaWG tunnel (IPv6 forwarding stays 0)
net.ipv4.ip_forward = 1
CONF
chmod 644 /etc/sysctl.d/92-awg.conf
sysctl -q -p /etc/sysctl.d/92-awg.conf

# IPv4 only: the destination is the server's IPv4 address, so ufw makes no v6 rule (the NIC may have a global IPv6 address)
ufw allow proto udp from any to "$SERVER_IP" port "$AWG_PORT" comment 'amneziawg'
# the route rule is limited to the tunnel's IPv4 subnet: without `from`, ufw also adds an IPv6 forward rule
ufw route allow in on "$AWG_IF" out on "$WAN_IF" from "$AWG_SUBNET" comment 'amneziawg'

echo "--- after"
echo "ip_forward=$(sysctl -n net.ipv4.ip_forward) ipv6_forwarding=$(sysctl -n net.ipv6.conf.all.forwarding) v6 default: $(ip -6 route show default | head -1)"
ufw status verbose | sed -n '1,40p'
echo "--- ufw rules mentioning amneziawg: $(ufw status | grep -c amneziawg)"
```

```bash file=54-awg-start.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 54-awg-start.sh
# Starts the tunnel and enables it at boot. From here UDP/443 answers valid peers. Prints no key and no obfuscation parameter.
set -u
. /etc/awg/awg.env
U="awg-quick@$AWG_IF"
systemctl enable --now "$U" || { echo "FAIL: could not start $U"; journalctl -u "$U" -n 20 --no-pager; exit 1; }
sleep 2
echo "service: active=$(systemctl is-active $U) enabled=$(systemctl is-enabled $U)"
echo "requires/after: $(systemctl show $U -p Requires -p After | tr '\n' ' ' | grep -o 'awg-block.service' | head -1)"
ip -br addr show "$AWG_IF"; echo "mtu: $(ip link show "$AWG_IF" | grep -o 'mtu [0-9]*')"
echo "listen-port as configured: $([ "$(awg show "$AWG_IF" listen-port)" = "$AWG_PORT" ] && echo yes || echo NO)"
echo "peers: $(awg show "$AWG_IF" peers | wc -l); allowed-ips: $(awg show "$AWG_IF" allowed-ips | awk '{print $2,$3}')"
echo "latest handshakes (0 = none yet): $(awg show "$AWG_IF" latest-handshakes | awk '{print $2}')"
echo "UDP listeners: $(ss -ulnH | awk '{print $4}' | tr '\n' ' ')"
echo "forward chain counters (all 0 before any traffic):"; nft list chain inet awg forward | grep -c 'packets 0 bytes 0' | sed 's/^/  rules at zero: /'
echo "--- journal (commands only, no keys)"; journalctl -u "$U" -n 12 --no-pager -o cat
```

```bash file=55-awg-selftest.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 55-awg-selftest.sh <SERVER_IP>
# Loopback test of the LIVE tunnel with an independent client in a network namespace on the server: a temporary second peer,
# a veth pair, an amneziawg interface inside the namespace. Exercises the 3.1 handshake, forwarding, NAT, the ufw route rule and
# the Russian/private block. Does NOT test the user's app or the real network path. Both tunnel ends run on this server's
# vCPUs: the panel bot (if already on) may send a CPU alert. Everything temporary is removed on exit.
set -u
umask 077
SERVER_IP=${1:?usage: bash 55-awg-selftest.sh <SERVER_IP>}
. /etc/awg/awg.env
SRV=/etc/amnezia/amneziawg/$AWG_IF.conf
NS=awgtest; VH=awgv0; VN=awgv1; PEER_IP=10.89.37.9
TMP=$(mktemp -d); PUB=
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
cleanup() {
  [ -n "$PUB" ] && awg set "$AWG_IF" peer "$PUB" remove 2>/dev/null
  ip netns del $NS 2>/dev/null; ip link del $VH 2>/dev/null; rm -rf "$TMP"
}
trap cleanup EXIT
inns() { ip netns exec $NS "$@"; }

CKEY=$(awg genkey); PUB=$(printf '%s' "$CKEY" | awg pubkey); awg genpsk > "$TMP/psk"
awg set "$AWG_IF" peer "$PUB" preshared-key "$TMP/psk" allowed-ips "$PEER_IP/32" || { echo "FAIL: cannot add the temporary peer"; exit 1; }
{
  echo "[Interface]"; echo "PrivateKey = $CKEY"
  grep -E '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|HeaderProtectionKey|RandomTrailers) *=' "$SRV"
  echo; echo "[Peer]"; echo "PublicKey = $(awg show "$AWG_IF" public-key)"; echo "PresharedKey = $(cat "$TMP/psk")"
  echo "AllowedIPs = 0.0.0.0/0, ::/0"; echo "Endpoint = $SERVER_IP:$AWG_PORT"; echo "PersistentKeepalive = 5"
} > "$TMP/client.conf"

ip netns add $NS && ip link add $VH type veth peer name $VN && ip link set $VN netns $NS || { echo "FAIL: namespace setup"; exit 1; }
ip addr add 10.99.0.1/24 dev $VH; ip link set $VH up
ip -n $NS addr add 10.99.0.2/24 dev $VN; ip -n $NS link set $VN up; ip -n $NS link set lo up
ip -n $NS route add "$SERVER_IP/32" via 10.99.0.1
ip -n $NS link add awgc type amneziawg || { echo "FAIL: cannot create the client interface"; exit 1; }
inns awg setconf awgc "$TMP/client.conf" || { echo "FAIL: client config rejected"; exit 1; }
ip -n $NS addr add "$PEER_IP/32" dev awgc; ip -n $NS link set awgc mtu 1280 up
ip -n $NS route add default dev awgc
ip -n $NS -6 addr add fd00:89:37::9/128 dev awgc; ip -n $NS -6 route add default dev awgc

# 1. handshake and the tunnel address
inns ping -c2 -W3 10.89.37.1 >/dev/null 2>&1 && ok "ping to the server's tunnel address answered (handshake done)" || bad "no answer from 10.89.37.1"
hs=$(awg show "$AWG_IF" latest-handshakes | awk -v k="$PUB" '$1==k {print $2}')
[ "${hs:-0}" -gt 0 ] 2>/dev/null && ok "server shows a handshake for the temporary peer" || bad "no handshake recorded"

# 2. forwarding + NAT: the exit address seen by a foreign service
trace=$(inns curl -sS -m 12 https://1.1.1.1/cdn-cgi/trace 2>&1 | grep -E '^(ip|loc)=' | tr '\n' ' ')
echo "      1.1.1.1 trace through the tunnel: $trace"
case "$trace" in *"ip=$SERVER_IP"*) ok "exit address is $SERVER_IP (forwarding, route rule and NAT work)";; *) bad "unexpected exit address";; esac

# 3. blocks: must fail fast, not time out
fastfail() { local url=$1 label=$2 s e rc d
  s=$(date +%s%N); inns curl -sS -m 6 -o /dev/null "$url" >/dev/null 2>&1; rc=$?; e=$(date +%s%N); d=$(( (e - s) / 1000000 ))
  echo "      $label: curl exit $rc after ${d} ms"
  [ "$rc" != 0 ] && [ "$d" -lt 2000 ] && ok "$label is refused fast" || bad "$label was not refused fast (exit $rc, ${d} ms)"; }
RU_IP=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}'); RU_IP=${RU_IP:-5.255.255.242}
fastfail "http://$RU_IP/" "Russian address ($RU_IP, ya.ru)"
fastfail http://169.254.169.254/ "metadata address 169.254.169.254"
fastfail http://10.0.0.1/ "private address 10.0.0.1"
inns curl -sS -m 10 -o /dev/null http://1.1.1.1/ >/dev/null 2>&1 && ok "a foreign address (1.1.1.1) still works" || bad "1.1.1.1 failed"

# 4. IPv6 must not leave the tunnel
inns curl -6 -sS -m 6 -o /dev/null "https://[2606:4700:4700::1111]/" >/dev/null 2>&1 && bad "IPv6 reached the internet" || ok "IPv6 does not get out"

# 5. a bulk download through the tunnel against the same download straight from the server (MTU, padding, CPU)
URL="https://speed.cloudflare.com/__down?bytes=20000000"
base=$(curl -sS -m 25 -o /dev/null -w '%{size_download} %{speed_download}' "$URL" 2>/dev/null)
bytes=$(inns curl -sS -m 25 -o /dev/null -w '%{size_download} %{speed_download}' "$URL" 2>/dev/null)
bs=${base##* }; ts=${bytes##* }
echo "      20 MB direct from the server (bytes, bytes/s): $base"
echo "      20 MB through the tunnel     (bytes, bytes/s): $bytes"
[ "${bytes%% *}" = 20000000 ] && ok "20 MB arrived intact through the tunnel" || bad "the bulk download did not complete"
awk -v t="${ts%.*}" -v b="${bs%.*}" 'BEGIN { exit !(b > 0 && t * 2 >= b) }'   && ok "tunnel speed is at least half of the direct speed" || echo "WARN  tunnel speed is under half of the direct speed (see the numbers above)"
echo "      load while idle: $(cut -d' ' -f1-3 /proc/loadavg)"

echo "--- forward chain counters now"; nft list chain inet awg forward | grep -E 'reject|drop' | sed 's/^\s*//; s/iifname "awg0" //' | cut -c1-110
echo "result: $pass passed, $fail failed"
[ "$fail" = 0 ]
```

```bash file=56-awg-client-file.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 56-awg-client-file.sh show|shred
# show: print the shared client config (it holds the client's private key: redirect it into a file, never into the chat).
# shred: destroy the server copy (only after the local copy is verified).
set -eu
F=/root/awg-client.conf
case "${1:?show|shred}" in
  show)  cat "$F" ;;
  shred) shred -u "$F" && echo "server copy destroyed: $([ -e "$F" ] && echo STILL PRESENT || echo gone)" ;;
  *) echo "usage: show|shred" >&2; exit 2 ;;
esac
```

```bash file=57-awg-status.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 57-awg-status.sh
# Read-only: handshake age, traffic, where the peer connects from, rule counters, warnings. Prints no key or parameter.
. /etc/awg/awg.env
now=$(date +%s)
echo "service: $(systemctl is-active awg-quick@$AWG_IF), up since $(systemctl show awg-quick@$AWG_IF -p ActiveEnterTimestamp --value)"
echo "load: $(cut -d' ' -f1-3 /proc/loadavg)"
echo "--- peers (public key shortened)"
awg show "$AWG_IF" latest-handshakes | while read -r k t; do
  ep=$(awg show "$AWG_IF" endpoints | awk -v k="$k" '$1==k {print $2}')
  tr=$(awg show "$AWG_IF" transfer | awk -v k="$k" '$1==k {print $2, $3}')
  if [ "$t" = 0 ]; then age="never"; else age="$((now - t)) s ago"; fi
  echo "${k:0:8}...  handshake: $age  received/sent bytes: $tr  endpoint: ${ep:-none}"
done
echo "--- nft counters"
nft list chain inet awg prerouting 2>/dev/null | grep -E 'redirect' | sed 's/^\s*//'
nft list chain inet awg postrouting | grep masquerade | sed 's/^\s*//'
nft list chain inet awg forward | grep -E 'reject|drop' | sed 's/^\s*//; s/iifname "awg0" //' | cut -c1-120
echo "--- conntrack of the UDP port (flows seen)"; (conntrack -L -p udp 2>/dev/null | grep -c "dport=$AWG_PORT") 2>/dev/null || echo "conntrack tool not installed"
echo "--- warnings in the journal (awg-quick, kernel) since boot"
journalctl -u "awg-quick@$AWG_IF" -p warning --no-pager -o cat 2>/dev/null | tail -5
journalctl -k -p warning --no-pager -o cat 2>/dev/null | grep -iE 'amnezia|awg' | tail -5
echo "(end)"
```

```bash file=90-verify.sh
#!/usr/bin/env bash
# Read-only audit of the finished server (host, VPN stack, AmneziaWG). Changes nothing.
#   sudo bash 90-verify.sh <SSH_PORT> <SERVER_IP> [final]      ("final" = also require the handover to be complete)
# Prints PASS/FAIL per check; exit status is non-zero if any check failed. Prints no secret.
set -u
SSH_PORT="${1:?usage: $0 <SSH_PORT> <SERVER_IP> [final]}"; SERVER_IP="${2:?SERVER_IP}"; FINAL="${3:-}"
EXTRA="80 443"
fail=0
ok()   { printf 'PASS  %s\n' "$1"; }
bad()  { printf 'FAIL  %s\n' "$1"; fail=1; }
info() { printf 'INFO  %s\n' "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

echo "== sshd (effective config)"
cfg="$(sshd -T 2>/dev/null)"
val() { printf '%s\n' "$cfg" | awk -v k="$1" '$1==k {sub(/^[^ ]+ /,""); print}'; }
expect() { local got; got="$(val "$1")"; if [ "$got" = "$2" ]; then ok "sshd $1 = $2"; else bad "sshd $1 = '$got' (expected '$2')"; fi; }
expect port "$SSH_PORT"
expect permitrootlogin no
expect passwordauthentication no
expect kbdinteractiveauthentication no
expect pubkeyauthentication yes
expect maxauthtries 3
expect logingracetime 20
expect x11forwarding no
[ -n "$(val allowusers)" ] && ok "sshd allowusers = $(val allowusers)" || bad "sshd allowusers not set"

echo "== network exposure"
listen="$(ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {n=split($4,a,":"); print a[n]}' | sort -un)"
unexpected=""
for p in $listen; do case " $SSH_PORT $EXTRA " in *" $p "*) ;; *) unexpected="$unexpected $p";; esac; done
[ -z "$unexpected" ] && ok "only expected TCP ports listen on non-loopback addresses ($(echo $listen))" || bad "unexpected listening TCP ports:$unexpected"
udp="$(ss -ulnpH | awk '$4 !~ /^(127\.|\[::1\])/ && $0 !~ /xray/ {n=split($4,a,":"); if (a[n] != 68 && a[n] != 546) print a[n]}' | sort -un | tr '\n' ' ')"
[ "${udp% }" = 443 ] && ok "the only UDP listener is 443 (the tunnel; xray's unconnected outbound sockets and the DHCP client are ignored)" || bad "UDP listeners: '${udp% }' (expected 443)"

echo "== ufw"
u="$(ufw status verbose 2>&1)"
printf '%s\n' "$u" | grep -q '^Status: active' && ok "ufw active" || bad "ufw not active"
printf '%s\n' "$u" | grep -q 'deny (incoming)' && ok "ufw default deny incoming" || bad "ufw default is not deny incoming"
printf '%s\n' "$u" | grep -Eq "^$SSH_PORT/tcp +ALLOW IN" && ok "ufw allows $SSH_PORT/tcp" || bad "ufw rule for $SSH_PORT/tcp missing"
for p in $EXTRA; do printf '%s\n' "$u" | grep -Eq "^$p/tcp +ALLOW IN" && ok "ufw allows $p/tcp" || bad "ufw rule for $p/tcp missing"; done
printf '%s\n' "$u" | grep -Eq '^22/tcp' && bad "ufw still has a rule for 22/tcp" || ok "no ufw rule for 22/tcp"
printf '%s\n' "$u" | grep -Eq "^$SERVER_IP 443/udp +ALLOW IN" && ok "ufw allows 443/udp to $SERVER_IP (IPv4 only)" || bad "ufw rule for 443/udp missing"
printf '%s\n' "$u" | grep -Eq 'ALLOW FWD +10\.89\.37\.0/24 on awg0' && ok "ufw forwards the tunnel subnet" || bad "ufw route rule for the tunnel missing"
printf '%s\n' "$u" | grep -E 'ALLOW FWD' | grep -q '(v6)' && bad "ufw has an IPv6 forward rule" || ok "no IPv6 forward rule"
n=$(ufw status | grep -c ALLOW)
[ "$n" = 8 ] && ok "ufw has exactly the 8 expected allow lines" || bad "ufw allow lines: $n (expected 8: ssh, 80, 443/tcp each v4+v6, 443/udp, one FWD)"

echo "== fail2ban"
check "fail2ban active" systemctl is-active --quiet fail2ban
check "fail2ban enabled at boot" systemctl is-enabled --quiet fail2ban
check "fail2ban sshd jail running" fail2ban-client status sshd
grep -Eqs "^port[[:space:]]*=[[:space:]]*$SSH_PORT\$" /etc/fail2ban/jail.d/sshd-hardening.local && ok "fail2ban sshd jail port = $SSH_PORT" || bad "fail2ban sshd jail port is not $SSH_PORT"

echo "== automatic updates and scheduled reboot"
ad="$(apt-config dump)"
printf '%s\n' "$ad" | grep -q 'APT::Periodic::Update-Package-Lists "1"' && ok "periodic package-list update on" || bad "periodic package-list update off"
printf '%s\n' "$ad" | grep -q 'APT::Periodic::Unattended-Upgrade "1"'  && ok "unattended-upgrade on" || bad "unattended-upgrade off"
printf '%s\n' "$ad" | grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' && ok "unattended-upgrades does not reboot itself" || bad "Automatic-Reboot is not false"
check "apt-daily.timer enabled" systemctl is-enabled --quiet apt-daily.timer
check "apt-daily-upgrade.timer enabled" systemctl is-enabled --quiet apt-daily-upgrade.timer
check "reboot-if-required.timer enabled" systemctl is-enabled --quiet reboot-if-required.timer
check "reboot-if-required.timer active" systemctl is-active --quiet reboot-if-required.timer
systemctl cat reboot-if-required.timer 2>/dev/null | grep -q '^OnCalendar=.*03:00:00 Europe/Moscow' && ok "timer fires at 03:00 Europe/Moscow" || bad "timer is not 03:00 Europe/Moscow"
systemctl cat reboot-if-required.service 2>/dev/null | grep -q '^ConditionPathExists=/run/reboot-required' && ok "reboot only if /run/reboot-required exists" || bad "reboot condition missing"
[ -e /etc/ssh/sshd_config.d/10-limits.conf ] && ok "extra sshd limits file present" || bad "10-limits.conf missing"
for t in ssh-harden-revert sshd-limits-revert; do systemctl is-active --quiet $t.timer && bad "dead-man's switch $t is still armed" || ok "no pending $t"; done

echo "== VPN stack (nginx, certificate, 3x-ui, Xray)"
if [ ! -r /etc/x-ui/panel-credentials.env ]; then bad "/etc/x-ui/panel-credentials.env missing: 3x-ui not installed"; else
PANEL_PORT=""; SUB_PORT=""
eval "$(grep -E '^(PANEL_PORT|SUB_PORT)=' /etc/x-ui/panel-credentials.env)"
DOMAIN="$(awk '/^[[:space:]]*server_name/ && $2 != "_;" {gsub(/;/,"",$2); print $2; exit}' /etc/nginx/conf.d/20-decoy.conf 2>/dev/null)"
check "nginx enabled at boot" systemctl is-enabled --quiet nginx
check "nginx active" systemctl is-active --quiet nginx
check "nginx config valid" nginx -t
check "x-ui enabled at boot" systemctl is-enabled --quiet x-ui
check "x-ui active" systemctl is-active --quiet x-ui
check "Xray listens on 443" sh -c "ss -tlnH | awk '{print \$4}' | grep -Eq '(^|:)443\$'"
for p in 8443 "$PANEL_PORT" "$SUB_PORT"; do
  addrs="$(ss -tlnH | awk -v p=":$p" 'index($4,p) && substr($4,length($4)-length(p)+1)==p {print $4}' | tr '\n' ' ')"
  if [ -z "$addrs" ]; then bad "port $p is not listening"; continue; fi
  beyond=""
  for a in $addrs; do case "$a" in 127.0.0.1:*|\[::1\]:*) ;; *) beyond="$beyond $a";; esac; done
  [ -z "$beyond" ] && ok "port $p listens on loopback only" || bad "port $p listens beyond loopback:$beyond"
done
check "certbot.timer enabled" systemctl is-enabled --quiet certbot.timer
check "certbot.timer active" systemctl is-active --quiet certbot.timer
cert="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
if [ -n "$DOMAIN" ] && [ -r "$cert" ]; then
  check "certificate for $DOMAIN valid for at least 30 more days" openssl x509 -checkend $((30*86400)) -noout -in "$cert"
  info "certificate expires: $(openssl x509 -enddate -noout -in "$cert" | cut -d= -f2)"
else bad "certificate for '$DOMAIN' not found"; fi
test "$(stat -c '%a:%U' /etc/x-ui/panel-credentials.env)" = "600:root" && ok "panel-credentials.env is 600 root" || bad "panel-credentials.env permissions"
test "$(stat -c '%a:%U' /etc/x-ui/x-ui.db)" = "600:root" && ok "x-ui.db is 600 root" || bad "x-ui.db permissions"
test "$(find /usr/local/x-ui ! -user root 2>/dev/null | wc -l)" = 0 && ok "/usr/local/x-ui is entirely owned by root" || bad "/usr/local/x-ui has files not owned by root"
H="--resolve $DOMAIN:443:127.0.0.1"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/")" = 200 && ok "https://$DOMAIN/ (via 443) serves the decoy page" || bad "decoy page via 443 is not 200"
test "$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/login")" = 401 && ok "decoy /api/login answers 401" || bad "decoy /api/login is not 401"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/nope")" = 404 && ok "unknown path is a 404" || bad "unknown path is not a 404"
. /etc/x-ui/panel-credentials.env
a="$(curl -sk $H "https://$DOMAIN/$SUB_PATH/doesnotexist1234" | md5sum)"; b="$(curl -sk $H "https://$DOMAIN/nope" | md5sum)"
[ "$a" = "$b" ] && ok "unknown subscription id looks exactly like any other 404" || bad "unknown subscription id differs from the decoy 404"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/$SUB_PATH/$SUB_ID")" = 200 && ok "the subscription URL answers 200" || bad "the subscription URL is not 200"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/sub/$SUB_ID")" = 404 && ok "upstream default subscription path /sub/ is a 404" || bad "/sub/ is reachable"
ru="$(python3 - <<'PY' 2>/dev/null
import json
r = json.load(open("/usr/local/x-ui/bin/config.json"))["routing"]
def b(k, v): return any(x.get("outboundTag") == "blocked" and v in x.get(k, []) for x in r["rules"])
n = sum([b("domain", "geosite:tld-ru"), b("domain", "geosite:category-ru"), b("ip", "geoip:ru")])
print("full" if n == 3 and r.get("domainStrategy") == "IPIfNonMatch" else "none" if n == 0 else "partial")
PY
)"
[ "$ru" = full ] && ok "Xray blocks Russian destinations (tld-ru, category-ru, geoip:ru, IPIfNonMatch)" || bad "Xray Russian-destination block is $ru"
fp="$(curl -sk $H "https://$DOMAIN/$SUB_PATH/$SUB_ID" | python3 -c '
import base64, re, sys, urllib.parse
try:
    t = base64.b64decode(sys.stdin.read()).decode().split()[0]
    print(dict(urllib.parse.parse_qsl(re.match(r"vless://[^?]*\?(.*?)(#.*)?$", t).group(1))).get("fp", "none"))
except Exception:
    print("?")' 2>/dev/null)"
[ "$fp" = firefox ] && ok "share-link fingerprint is firefox" || bad "share-link fingerprint is '$fp' (expected firefox)"
unset PANEL_USER PANEL_PASS PANEL_PATH SUB_PATH SUB_ID
[ "$(sqlite3 /etc/x-ui/x-ui.db 'select count(*) from api_tokens' 2>/dev/null)" = 0 ] && ok "no API tokens left in the panel" || bad "API tokens exist in the panel"
fi

echo "== host tuning and backups"
test "$(cat /proc/sys/net/ipv4/tcp_congestion_control)" = bbr && ok "TCP congestion control is bbr" || bad "TCP congestion control is not bbr"
test "$(cat /proc/sys/net/core/default_qdisc)" = fq && ok "default qdisc is fq" || bad "default qdisc is not fq"
swapon --show=NAME --noheadings | grep -qx /swapfile && ok "swapfile active" || bad "swapfile not active"
test "$(cat /proc/sys/vm/swappiness)" = 10 && ok "vm.swappiness = 10" || bad "vm.swappiness is not 10"
check "x-ui-backup.timer enabled" systemctl is-enabled --quiet x-ui-backup.timer
check "x-ui-backup.timer active" systemctl is-active --quiet x-ui-backup.timer
newest="$(ls -1t /var/backups/x-ui/x-ui-*.db 2>/dev/null | head -1)"
if [ -n "$newest" ] && [ -n "$(find "$newest" -mmin -$((60*36)) 2>/dev/null)" ]; then ok "newest database backup is under 36 h old"; else bad "no database backup newer than 36 h"; fi
[ -n "$newest" ] && [ "$(sqlite3 "$newest" 'pragma integrity_check' 2>/dev/null)" = ok ] && ok "newest backup passes integrity_check" || bad "newest backup missing or corrupt"
tg() { sqlite3 /etc/x-ui/x-ui.db "select value from settings where key='$1'" 2>/dev/null; }
if [ "$(tg tgBotEnable)" = true ]; then
  [ -n "$(tg tgBotToken)" ] && [ -n "$(tg tgBotChatId)" ] && ok "Telegram bot enabled with token and admin chat id set" || bad "Telegram bot enabled but token or chat id missing"
  [ "$(tg tgBotBackup)" = true ] && bad "Telegram bot sends database backups (they contain the Reality key and client UUIDs)" || ok "Telegram bot does not send database backups"
else info "Telegram bot disabled"; fi

echo "== AmneziaWG 3.1"
if [ ! -r /etc/awg/awg.env ]; then bad "/etc/awg/awg.env missing: AmneziaWG not installed"; else
. /etc/awg/awg.env
UNIT="awg-quick@$AWG_IF"
check "$UNIT enabled at boot" systemctl is-enabled --quiet "$UNIT"
check "$UNIT active" systemctl is-active --quiet "$UNIT"
[ "$(awg show "$AWG_IF" listen-port 2>/dev/null)" = "$AWG_PORT" ] && [ "$AWG_PORT" = 443 ] && ok "the tunnel listens on UDP/443" || bad "tunnel listen port is not 443"
[ "$(awg show "$AWG_IF" peers 2>/dev/null | wc -l)" = 1 ] && ok "exactly one peer (the shared client)" || bad "peer count is not 1 (a self-test peer left behind?)"
modinfo -F version amneziawg 2>/dev/null | grep -q '^3\.1\.' && ok "kernel module is AmneziaWG 3.1 ($(modinfo -F version amneziawg))" || bad "kernel module is not 3.1"
awg --version 2>&1 | grep -q 'v3\.1\.' && ok "tools are AmneziaWG 3.1" || bad "tools are not 3.1"
modinfo -k "$(uname -r)" amneziawg >/dev/null 2>&1 && ok "module exists for the running kernel $(uname -r)" || bad "no module for the running kernel (DKMS)"
dkms status 2>/dev/null | grep -q 'amneziawg.*installed' && ok "DKMS: amneziawg installed" || bad "DKMS status is not installed"
check "awg-block.service enabled" systemctl is-enabled --quiet awg-block.service
check "awg-block.service active" systemctl is-active --quiet awg-block.service
check "awg-block-refresh.timer enabled" systemctl is-enabled --quiet awg-block-refresh.timer
systemctl show "$UNIT" -p Requires -p After 2>/dev/null | grep -q 'awg-block.service' && ok "tunnel requires awg-block.service (fails closed)" || bad "fail-closed drop-in missing"
[ "$(systemctl is-enabled nftables 2>&1)" != enabled ] && ok "nftables.service stays disabled (own table; the stock file would flush ufw)" || bad "nftables.service is enabled"
nft list table inet awg >/dev/null 2>&1 && ok "table inet awg is loaded" || bad "table inet awg is not loaded"
nr=$(grep -oE '[0-9]+ ranges' /etc/awg/awg-table.nft 2>/dev/null | head -1 | cut -d' ' -f1)
[ "${nr:-0}" -ge 5000 ] && ok "ru4 holds $nr ranges" || bad "ru4 range count '${nr:-none}' (expected 5000 or more)"
in_set() { nft get element inet awg "$1" "{ $2 }" >/dev/null 2>&1; }
ruip=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}'); ruip=${ruip:-5.255.255.242}
in_set ru4 "$ruip" && ok "$ruip (ya.ru) is in ru4" || bad "$ruip is not in ru4"
for ip in 1.1.1.1 8.8.8.8 149.154.167.99 91.108.56.1 140.82.121.4 "$SERVER_IP"; do in_set ru4 "$ip" && bad "$ip is in ru4 (should not be)" || ok "$ip is not in ru4"; done
for ip in 169.254.169.254 10.0.0.1 192.168.1.1 100.64.1.1 127.0.0.1; do in_set private4 "$ip" && ok "$ip is in private4" || bad "$ip is not in private4"; done
chain=$(nft list chain inet awg forward 2>&1)
echo "$chain" | grep -qE 'hook forward priority (filter - 10|-10);' && ok "forward chain at priority -10 (before ufw's 0)" || bad "forward chain priority"
[ "$(echo "$chain" | grep -c 'reject with')" = 4 ] && ok "four reject rules (tcp reset and icmpx, for private4 and ru4)" || bad "reject rule count"
echo "$chain" | grep -Eq 'meta nfproto ipv6 counter packets [0-9]+ bytes [0-9]+ drop' && ok "IPv6 from the tunnel is dropped" || bad "IPv6 drop rule missing"
nft list chain inet awg postrouting 2>&1 | grep -q masquerade && ok "masquerade rule present" || bad "masquerade rule missing"
nft list chain inet awg prerouting >/dev/null 2>&1 && bad "a prerouting chain exists (no redirect expected)" || ok "no redirect chain"
[ "$(sysctl -n net.ipv4.ip_forward)" = 1 ] && ok "net.ipv4.ip_forward = 1" || bad "ip_forward is not 1"
[ "$(sysctl -n net.ipv6.conf.all.forwarding)" = 0 ] && ok "IPv6 forwarding stays 0" || bad "IPv6 forwarding is on"
test "$(stat -c '%a:%U' /etc/amnezia/amneziawg/$AWG_IF.conf)" = "600:root" && ok "server tunnel config is 600 root" || bad "server tunnel config permissions"
[ -z "$(find /etc/amnezia -type f -perm /077 2>/dev/null)" ] && ok "nothing under /etc/amnezia is group- or world-accessible" || bad "loose permissions under /etc/amnezia"
age=$(( ( $(date +%s) - $(stat -c %Y /usr/local/x-ui/bin/geoip.dat) ) / 86400 ))
info "geoip.dat is $age days old (refresh through the panel when over 120; the block reloads itself daily if it changed)"
if [ -e /root/awg-client.conf ]; then
  [ "$FINAL" = final ] && bad "/root/awg-client.conf (client private key) is still on the server: fetch it, then shred it" || info "/root/awg-client.conf still on the server (fetch and shred it before 'final')"
else ok "no client config left on the server"; fi
fi

echo "== info"
info "pending package upgrades: $(apt-get -s dist-upgrade < /dev/null 2>/dev/null | awk '/^[0-9]+ upgraded/ {print $1}')"
info "reboot pending: $([ -e /run/reboot-required ] && echo yes || echo no)"
info "uptime: $(uptime -p); load: $(cut -d' ' -f1-3 /proc/loadavg)"
echo
[ "$fail" -eq 0 ] && echo "RESULT: ALL CHECKS PASSED" || echo "RESULT: SOME CHECKS FAILED"
exit "$fail"
```

```bash file=91-test-reality.sh
#!/usr/bin/env bash
# As root through sudo. Usage: bash 91-test-reality.sh <DOMAIN>
# End-to-end test of the VLESS + Reality inbound with an independent client: the panel's own xray binary, configured from the
# live subscription, connects to the server's public name (the packet takes the loopback route on this host) and fetches
# things through it. Proves keys, flow, subscription link, exit address and the Russian block. It does NOT test the
# network path from the user: that is the user's own client test.
set -u
umask 077
DOMAIN=${1:?DOMAIN}
. /etc/x-ui/panel-credentials.env
W=$(mktemp -d); XP=
trap '[ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
PUB=$(curl -4 -s -m 10 https://api.ipify.org)

curl -sk --resolve "$DOMAIN:8443:127.0.0.1" -o "$W/sub.b64" "https://$DOMAIN:8443/$SUB_PATH/$SUB_ID"
python3 - "$W" <<'PY' || { echo "FAIL  cannot build the client config from the subscription"; exit 1; }
import base64, json, re, sys, urllib.parse
W = sys.argv[1]
txt = base64.b64decode(open(W + "/sub.b64", "rb").read()).decode().split()[0]
m = re.match(r"vless://([^@]+)@([^:]+):(\d+)\?(.*?)(#.*)?$", txt)
uid, host, port, q, _ = m.groups(); p = dict(urllib.parse.parse_qsl(q))
assert p["security"] == "reality" and p["fp"] == "firefox" and p["flow"] == "xtls-rprx-vision", p
json.dump({"log": {"loglevel": "warning"},
 "inbounds": [{"listen": "127.0.0.1", "port": 19808, "protocol": "socks", "settings": {"udp": True}}],
 "outbounds": [{"protocol": "vless", "settings": {"vnext": [{"address": host, "port": int(port),
   "users": [{"id": uid, "encryption": "none", "flow": p["flow"]}]}]},
   "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
     "serverName": p["sni"], "fingerprint": p["fp"], "publicKey": p["pbk"], "shortId": p["sid"], "spiderX": p.get("spx", "/")}}}]},
  open(W + "/client.json", "w"))
print("client config built: reality, flow xtls-rprx-vision, fingerprint firefox")
PY
/usr/local/x-ui/bin/xray-linux-amd64 run -c "$W/client.json" > "$W/xray.log" 2>&1 &
XP=$!; sleep 3
X="--socks5-hostname 127.0.0.1:19808"

exitip=$(curl -s -m 25 $X https://api.ipify.org)
[ "$exitip" = "$PUB" ] && ok "exit address through the tunnel is $PUB" || { bad "exit address '$exitip', expected $PUB"; tail -5 "$W/xray.log"; }
for u in example.com api.telegram.org www.google.com; do
  c=$(curl -s -k -m 15 $X -o /dev/null -w '%{http_code}' "https://$u/"); case "$c" in 2*|3*) ok "$u answers ($c)";; *) bad "$u failed ($c)";; esac
done
for u in ya.ru rutube.ru yandex.com vk.com; do
  s=$(date +%s%N); c=$(curl -s -k -m 12 $X -o /dev/null -w '%{http_code}' "https://$u/"); d=$(( ($(date +%s%N) - s) / 1000000 ))
  [ "$c" = 000 ] && [ "$d" -lt 3000 ] && ok "$u is refused fast (${d} ms)" || bad "$u was not blocked ($c, ${d} ms)"
done
ruip=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}')
c=$(curl -s -k -m 12 --socks5 127.0.0.1:19808 -o /dev/null -w '%{http_code}' "https://${ruip:-5.255.255.242}/")
[ "$c" = 000 ] && ok "a bare Russian address is refused (client-side DNS)" || bad "bare Russian address answered ($c)"
down=$(curl -s -m 60 $X -o /dev/null -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=10000000')
awk -v d="${down:-0}" 'BEGIN { printf "      download through the tunnel (server side, one vCPU): %.0f Mbit/s\n", d * 8 / 1e6 }'
[ "${down%.*}" -gt 100000 ] 2>/dev/null && ok "10 MB downloaded through the tunnel" || bad "download through the tunnel failed or is under 0.8 Mbit/s"
echo "result: $pass passed, $fail failed"
[ "$fail" = 0 ]
```

```bash file=92-ext-check.sh
#!/usr/bin/env bash
# From the workstation, no login: what the outside world sees of the finished server. Needs vars.env (SERVER_IP DOMAIN SSH_PORT).
. "$W/s/lib.sh"
fail=0
ok()  { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; fail=1; }
tcp() { timeout 5 bash -c "echo > /dev/tcp/$SERVER_IP/$1" 2>/dev/null; }

echo "== ports"
for p in $SSH_PORT 80 443; do tcp "$p" && ok "TCP $p open" || bad "TCP $p closed"; done
for p in 22 8443 2053 2096; do tcp "$p" && bad "TCP $p is open (must be closed)" || ok "TCP $p closed"; done

echo "== web (decoy)"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} %{redirect_url}' "http://$DOMAIN/x")
[ "$r" = "301 https://$DOMAIN/x" ] && ok "http redirects to https with the same path" || bad "http answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} verify=%{ssl_verify_result}' "https://$DOMAIN/")
[ "$r" = "200 verify=0" ] && ok "https answers 200 with a certificate that verifies for $DOMAIN" || bad "https answer: $r"
r=$(curl -s -m 15 -X POST -d '{}' -w ' %{http_code}' "https://$DOMAIN/api/login")
[ "$r" = '{"error":"user not found"} 401' ] && ok "decoy login answers like an ordinary service" || bad "login answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://$DOMAIN/nope")
[ "$r" = 404 ] && ok "unknown path is a 404" || bad "unknown path answered $r"
echo "certificate: $(echo | openssl s_client -connect "$SERVER_IP:443" -servername "$DOMAIN" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ')"

echo "== from Russian vantage points"
HTTPS_URL="https://$DOMAIN/" bash "$W/s/blocklists.sh" "$SERVER_IP" 443 | sed -n '/== 3/,$p'
echo; [ "$fail" = 0 ] && echo "RESULT: external checks passed" || echo "RESULT: external checks FAILED"
exit "$fail"
```
