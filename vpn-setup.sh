#!/usr/bin/env bash
# vpn-setup: build a hardened VPN server on a fresh Debian 13 VPS in one run.
#
#   VLESS + Reality (3x-ui) behind a decoy website with a Let's Encrypt certificate, AmneziaWG 3.1 on a UDP port as a second
#   entrance, Russian destinations blocked on both, SSH moved to a random port (key only, no root), fail2ban, automatic
#   security updates, daily database backup, optional Telegram bot.
#
# Run it as root on the new server (logged in on port 22 with an SSH key):
#   bash vpn-setup.sh                       # asks for the few things it needs
#   bash vpn-setup.sh --domain vpn.example.com --admin-user alice --yes      # no questions
#
# It is resumable: if anything stops it (an error, a reboot, a dropped SSH session), run the same command again and it
# continues after the last finished step. Once port 22 is closed, log in as the admin user on the new port and run
# `sudo vpn-setup` (the script installs itself there).
#
# Generated from src/ by build.sh. Edit src/, then rebuild.
set -uo pipefail

VPN_SETUP_VERSION="2a3c68b"
S=/root/vpn-setup                  # state: config, logs, step scripts, build-time secrets (root only)
CONF="$S/config.env"
DONE="$S/done"
RUNLOG="$S/run.log"

# ---------------------------------------------------------------- output helpers
if [ -t 1 ]; then B=$'\e[1m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; N=$'\e[0m'; else B= R= G= Y= N=; fi
say()  { printf '%s\n' "$*"; }
hdr()  { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
warn() { printf '%sWARNING:%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
logl() { mkdir -p "$S"; printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$RUNLOG"; }

usage() {
  cat <<EOF
vpn-setup $VPN_SETUP_VERSION: build a VPN server (VLESS+Reality and AmneziaWG) on a fresh Debian 13 VPS.

Usage: bash vpn-setup.sh [install] [options]     build (default; resumes an interrupted build)
       vpn-setup verify                          re-run every check (after a reboot, or any time)
       vpn-setup status                          AmneziaWG status: handshake age, traffic, counters
       vpn-setup help

Options for install (asked interactively when missing, unless --yes):
  --domain NAME             domain whose A record points (or will point) at this server
  --admin-user NAME         the sudo user that replaces root login (lowercase, 3-31 chars)
  --admin-password-file F   file with the admin's sudo password (12+ chars). Default: a random one is generated
  --admin-key "KEY"         the admin's SSH public key (one line: ssh-ed25519 AAAA... comment). Asked when missing;
                            with --yes the default is the keys in /root/.ssh/authorized_keys
  --admin-key-file F        file with the admin's public key(s), instead of --admin-key
  --telegram-file F         optional: file with two lines TG_TOKEN=... and TG_CHAT_ID=... for the panel's bot
  --ssh-port N              the new SSH port (20000-31999). Default: random
  --awg-port N              UDP port for AmneziaWG (443, or 1024-65535). Asked when missing; default random 40000-59999
  --server-ip IP            this server's public IPv4. Default: detected
  --yes                     no questions: generate the password, continue on a CAUTION pre-flight verdict, reboot
                            when the upgrade needs it (run the same command again afterwards)
  --force                   continue even on a NO-GO pre-flight verdict, and (with --yes) close port 22 even when
                            check-host.net cannot probe the new SSH port from outside
  --skip-preflight          skip the reachability and blocklist checks (the hard preconditions still run)
  --dns-wait MIN            how long to wait for the domain's A record (default 30)

Results (paths printed at the end) go to /home/<admin>/vpn-secrets: the subscription URL for Reality clients, the
AmneziaWG client config and the generated sudo password. Copy them off the server, then delete them there.
EOF
}

# ---------------------------------------------------------------- state
has_done()  { [ -f "$DONE" ] && grep -qx "$1" "$DONE"; }
mark_done() { echo "$1" >> "$DONE"; logl "OK $1"; }
setvar() { # setvar NAME VALUE: persist in config.env (shell-quoted)
  touch "$CONF"; chmod 600 "$CONF"
  grep -v "^$1=" "$CONF" > "$CONF.tmp" || true
  printf '%s=%q\n' "$1" "$2" >> "$CONF.tmp"; mv "$CONF.tmp" "$CONF"; chmod 600 "$CONF"
  printf -v "$1" '%s' "$2"
}
loadconf() { [ -f "$CONF" ] && . "$CONF"; return 0; }

interactive() { [ "${YES:-0}" != 1 ] && [ -r /dev/tty ] && { : < /dev/tty; } 2>/dev/null; }
ask() { # ask VAR "prompt" [silent]
  local __a
  if [ "${3:-}" = silent ]; then read -r -s -p "$2" __a < /dev/tty; echo > /dev/tty; else read -r -p "$2" __a < /dev/tty; fi
  printf -v "$1" '%s' "$__a"
}
confirm() { # confirm "question": yes/no from the terminal
  local a; read -r -p "$1 [y/N] " a < /dev/tty; [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------------------------------------------------------------- step runner
# run_step NAME MARKER [args...]: write the embedded script, run it as root, keep its log, pass only on exit 0 + marker.
run_step() {
  local n=$1 m=$2 fn rc; shift 2
  if has_done "$n"; then say "  (done earlier) $n"; return 0; fi
  hdr "$n"
  fn="body_${STEP_SRC:-$n}"; fn=${fn//-/_}; mkdir -p "$S/s" "$S/log"
  "$fn" > "$S/s/$n.sh"
  logl "start $n"
  bash "$S/s/$n.sh" "$@" < /dev/null 2>&1 | tee "$S/log/$n.log"; rc=${PIPESTATUS[0]}
  if [ "$rc" != 0 ] || ! grep -Eq "$m" "$S/log/$n.log"; then
    logl "FAIL $n (exit $rc)"
    say ""; printf '%sFAILED:%s %s (exit %s, expected marker: %s). Log: %s\n' "$R" "$N" "$n" "$rc" "$m" "$S/log/$n.log"
    hint "$n"
    say "Fix the cause, then run the same command again: finished steps are skipped."
    exit 1
  fi
  mark_done "$n"
}

hint() { # the failure playbook of the runbook, per step
  case "$1" in
    pre-server) say "Hint: needs Debian 13 amd64 (standard or cloud kernel), KVM, its own public IPv4, sshd on port 22 only, nothing on TCP 80/443 or the AmneziaWG UDP port. An apt lock FAIL right after first boot: wait 2 minutes and rerun.";;
    10-web) say "Hint: the domain must resolve to this server (A record, no AAAA) and TCP 80 must be open at the provider. 10-web can be rerun until the certificate exists.";;
    20-xui) say "Hint: a download failure clears up by itself: wait and rerun (a half-installed 3x-ui is removed and reinstalled). A CHECKSUM MISMATCH that persists: stop, do not install.";;
    30-inbound) say "Hint: rerun: the database is put back to how it was before the step, so nothing is added twice.";;
    03-lockdown) say "Hint: 'sshd does not listen' means the 15-minute switch reverted the port change: rerun, the migration starts over.";;
    31-ru-block) say "Hint: 'template is not the expected stock one' means the panel's default routing changed: do not edit by hand.";;
    50-awg-install) say "Hint: a module or DKMS error means the kernel is not supported. Report 'uname -r' and 'dkms status'.";;
    51-awg-genconf) say "Hint: aborts on an existing config. Before the tunnel has carried a client only: rm /etc/amnezia/amneziawg/awg0.conf /root/awg-client.conf, then rerun.";;
    55-awg-selftest) say "Hint: run 'vpn-setup status'. Usual causes: the ufw route rule missing, the awg-block table not loaded.";;
    41-telegram) say "Hint: press Start in the bot, check the chat id, rewrite the telegram file, rerun with --telegram-file.";;
    90-verify*) say "Hint: fix the cause named in the FAIL line by rerunning the owning step (remove its line from $DONE), then rerun.";;
  esac
}

# ---------------------------------------------------------------- SSH proofs (from this host, through the real sshd)
# A temporary key is added to the admin's authorized_keys, used once over the server's public address and removed.
# This proves sshd, the account and the key login. It does NOT prove any firewall: the kernel routes a connection to the
# server's own address over lo, which ufw accepts. Only the check-host.net probe (and the user's own test) cross ufw and
# the provider's firewall.
TMPK=""
tmpkey_add() {
  TMPK=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C vpn-setup-selftest -f "$TMPK/k"
  printf '%s\n' "$(cat "$TMPK/k.pub")" >> "/home/$ADMIN_USER/.ssh/authorized_keys"
}
tmpkey_del() {
  [ -n "$TMPK" ] || return 0
  sed -i '/ vpn-setup-selftest$/d' "/home/$ADMIN_USER/.ssh/authorized_keys"; rm -rf "$TMPK"; TMPK=""
}
trap 'tmpkey_del' EXIT
ssh_self() { # ssh_self PORT CMD: one fresh admin login over the public address
  ssh -i "$TMPK/k" -p "$1" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$ADMIN_USER@$SERVER_IP" "$2"
}
prove_login() { # prove_login PORT LABEL: fresh key login as the admin, and sudo with the password
  local out
  tmpkey_add
  out=$(ssh_self "$1" 'id -un; sudo -S -p "" id -u' < "$S/secrets/sudo.pass" 2>&1); local rc=$?
  tmpkey_del
  if [ $rc = 0 ] && [ "$(printf '%s\n' "$out" | tail -2 | tr '\n' ' ')" = "$ADMIN_USER 0 " ]; then
    say "  PASS fresh login as $ADMIN_USER on port $1 and sudo work ($2)"; logl "OK login-$2"; return 0
  fi
  say "  FAIL fresh login as $ADMIN_USER on port $1 ($2): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1
}

# check-host.net TCP probe from up to 5 nodes outside: prints "<connected> <answered>"
ext_tcp() {
  local id r="" i t
  for t in 1 2 3; do   # check-host.net rate-limits bursts: retry after a pause
    id=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-tcp?host=$SERVER_IP:$1&max_nodes=5" | grep -oE '"request_id":"[^"]+"' | cut -d'"' -f4)
    [ -n "$id" ] && break; sleep 10
  done
  [ -n "$id" ] || { echo "0 0"; return; }
  for i in 1 2 3 4 5 6 7 8; do
    sleep 4; r=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    case "$r" in *null*|"") ;; *) break;; esac
  done
  printf '%s' "$r" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: print("0 0"); sys.exit()
v = [x for x in d.values() if x]
print(sum(1 for x in v if isinstance(x, list) and x and isinstance(x[0], dict) and "time" in x[0]), len(v))'
}

wait_ssh_listen() { local i; for i in $(seq 1 20); do ss -tlnH | awk '{print $4}' | grep -Eq ":$1\$" && return 0; sleep 1; done; return 1; }

# ---------------------------------------------------------------- configuration
# plain public key lines (no options in front)
KEYRE='^(ssh-(ed25519|rsa)|ecdsa-sha2-[a-z0-9-]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) '
valid_awg_port() { [[ "$1" =~ ^[0-9]+$ ]] && { [ "$1" = 443 ] || { [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]; }; }; }

detect_ip() {
  local ip; ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
  printf '%s' "$ip"
}

gather_config() {
  local v=""
  loadconf
  # command-line values win over saved ones
  [ -n "${OPT_DOMAIN:-}" ] && setvar DOMAIN "$OPT_DOMAIN"
  if [ -n "${OPT_ADMIN:-}" ]; then
    if [ -n "${ADMIN_USER:-}" ] && [ "$ADMIN_USER" != "$OPT_ADMIN" ] && has_done 01-user; then die "the admin user is already $ADMIN_USER (created by the earlier run)"; fi
    setvar ADMIN_USER "$OPT_ADMIN"
  fi
  [ -n "${OPT_IP:-}" ] && setvar SERVER_IP "$OPT_IP"
  [ -n "${OPT_PORT:-}" ] && [ -z "${NEW_SSH_PORT:-}" ] && setvar NEW_SSH_PORT "$OPT_PORT"

  [ -n "${SERVER_IP:-}" ] || setvar SERVER_IP "$(detect_ip)"
  [[ "${SERVER_IP:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot detect this server's public IPv4; pass --server-ip"

  if [ -z "${DOMAIN:-}" ]; then
    interactive || die "--domain is required"
    say "The domain (or subdomain) for this server. Its DNS A record must point at $SERVER_IP."
    ask v "Domain: "; setvar DOMAIN "${v,,}"
  fi
  [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || die "not a valid domain name: $DOMAIN"

  if [ -z "${ADMIN_USER:-}" ]; then
    interactive || die "--admin-user is required"
    say "Name of the admin user (root login will be disabled; this user logs in with your SSH key and uses sudo)."
    ask v "Admin user: "; setvar ADMIN_USER "$v"
  fi
  [[ "$ADMIN_USER" =~ ^[a-z][a-z0-9_-]{2,30}$ ]] || die "bad admin user name '$ADMIN_USER' (lowercase, 3-31 characters, starts with a letter)"

  [ -n "${NEW_SSH_PORT:-}" ] || setvar NEW_SSH_PORT "$(shuf -i 20000-31999 -n 1)"
  [[ "$NEW_SSH_PORT" =~ ^[0-9]+$ ]] && [ "$NEW_SSH_PORT" -ge 20000 ] && [ "$NEW_SSH_PORT" -le 31999 ] || die "--ssh-port must be 20000-31999"
  [ -n "${SSH_PORT:-}" ] || setvar SSH_PORT 22

  install -d -m 700 "$S" "$S/secrets"
  # admin password
  if [ ! -s "$S/secrets/sudo.pass" ]; then
    local pw="" pw2=""
    if [ -n "${OPT_PWFILE:-}" ]; then
      pw=$(head -1 "$OPT_PWFILE" | tr -d '\r\n') || die "cannot read $OPT_PWFILE"
    elif interactive; then
      say "Sudo password for $ADMIN_USER: 12+ characters, no spaces. Leave empty to generate a random one."
      while :; do
        ask pw "Password: " silent
        [ -z "$pw" ] && break
        ask pw2 "Again: " silent
        [ "$pw" = "$pw2" ] && break
        say "They differ, try again."
      done
    fi
    if [ -z "$pw" ]; then
      pw=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 24); setvar PW_GENERATED yes
    else
      [ ${#pw} -ge 12 ] && [[ ! "$pw" =~ [[:space:]:] ]] || die "the password must be 12+ characters without spaces or ':'"
      setvar PW_GENERATED no
    fi
    ( umask 077; printf '%s\n' "$pw" > "$S/secrets/sudo.pass" ); unset pw pw2
  fi

  # admin SSH keys: --admin-key, --admin-key-file, asked, or (with --yes) root's current keys
  if [ ! -s "$S/secrets/admin_keys" ]; then
    local src="" k="" nroot=0 typed="$S/secrets/admin_key.typed"
    [ -r /root/.ssh/authorized_keys ] && nroot=$(grep -cE "$KEYRE" /root/.ssh/authorized_keys)
    if [ -n "${OPT_KEY:-}" ]; then
      ( umask 077; printf '%s\n' "$OPT_KEY" > "$typed" ); src=$typed
    elif [ -n "${OPT_KEYFILE:-}" ]; then src=$OPT_KEYFILE
    elif interactive; then
      say "The SSH public key $ADMIN_USER logs in with: one line like 'ssh-ed25519 AAAA... you@laptop'"
      say "(on your computer: cat ~/.ssh/id_ed25519.pub)."
      [ "$nroot" -gt 0 ] && say "Leave empty to use the $nroot key(s) root logs in with now (/root/.ssh/authorized_keys)."
      while :; do
        ask k "Public key: "
        if [ -z "$k" ]; then
          [ "$nroot" -gt 0 ] && { src=/root/.ssh/authorized_keys; break; }
          say "A key is needed: root has none to reuse."; continue
        fi
        if printf '%s\n' "$k" | grep -qE "$KEYRE" && printf '%s\n' "$k" | ssh-keygen -lf - >/dev/null 2>&1; then
          ( umask 077; printf '%s\n' "$k" > "$typed" ); src=$typed; break
        fi
        say "That is not an SSH public key line (the private key is never needed). Try again."
      done
    else src=/root/.ssh/authorized_keys
    fi
    [ -r "$src" ] || die "no SSH public key: $src not found. Pass --admin-key or --admin-key-file."
    # plain key lines only: cloud images put command="echo Please login as ..." stubs in root's file
    ( umask 077; grep -E "$KEYRE" "$src" > "$S/secrets/admin_keys" ) || k=none
    rm -f "$typed"
    [ "$k" != none ] || { rm -f "$S/secrets/admin_keys"; die "no usable public key in $([ "$src" = "$typed" ] && echo "the given key" || echo "$src") (option-prefixed lines are skipped). Pass --admin-key or --admin-key-file."; }
    ssh-keygen -lf "$S/secrets/admin_keys" >/dev/null 2>&1 || { rm -f "$S/secrets/admin_keys"; die "the keys in $src do not parse"; }
  fi

  # AmneziaWG UDP port
  if [ -n "${OPT_AWG_PORT:-}" ]; then
    if [ -n "${AWG_PORT:-}" ] && [ "$AWG_PORT" != "$OPT_AWG_PORT" ] && has_done 51-awg-genconf; then die "the AmneziaWG port is already $AWG_PORT (the tunnel config was generated with it)"; fi
    valid_awg_port "$OPT_AWG_PORT" || die "--awg-port must be 443 or 1024-65535"
    setvar AWG_PORT "$OPT_AWG_PORT"
  fi
  if [ -z "${AWG_PORT:-}" ]; then
    if has_done 51-awg-genconf; then setvar AWG_PORT 443      # a build started before the port was configurable
    else
      local def; def=$(shuf -i 40000-59999 -n 1)
      if interactive; then
        say "UDP port for AmneziaWG (443, or 1024-65535). Leave empty for a random one: $def."
        while :; do ask v "AmneziaWG port: "; v=${v:-$def}; valid_awg_port "$v" && break; say "443 or 1024-65535, please."; done
        setvar AWG_PORT "$v"
      else setvar AWG_PORT "$def"; fi
    fi
  fi
  valid_awg_port "$AWG_PORT" || die "bad AmneziaWG port '$AWG_PORT' in $CONF"

  # telegram (optional)
  if [ -n "${OPT_TGFILE:-}" ] && ! has_done 41-telegram; then
    ( umask 077; tr -d '\r' < "$OPT_TGFILE" > "$S/secrets/telegram.env" ) || die "cannot read $OPT_TGFILE"
    setvar TELEGRAM yes
  elif [ -z "${TELEGRAM:-}" ]; then
    if interactive && confirm "Set up the panel's Telegram bot for alerts (needs a bot token from @BotFather and your chat id from @userinfobot)?"; then
      local t c
      ask t "Bot token: " silent; ask c "Your numeric chat id: "
      ( umask 077; printf 'TG_TOKEN=%s\nTG_CHAT_ID=%s\n' "$t" "$c" > "$S/secrets/telegram.env" ); unset t
      say "Press Start in the bot now, if you have not yet (it can only message you after that)."
      setvar TELEGRAM yes
    else setvar TELEGRAM no; fi
  fi
}

show_plan() {
  hdr "Plan"
  cat <<EOF
  Server          $SERVER_IP
  Domain          $DOMAIN
  Admin user      $ADMIN_USER (sudo password: $([ "$PW_GENERATED" = yes ] && echo generated || echo yours))
  Admin key       $(ssh-keygen -lf "$S/secrets/admin_keys" | awk '{print $2, $3}' | paste -sd ';' | sed 's/;/; /g')
  New SSH port    $NEW_SSH_PORT  (port 22 and root login get closed)
  AmneziaWG       UDP $AWG_PORT
  Telegram bot    $TELEGRAM

  DNS at your registrar, now (the build waits for it before the certificate step):
    A    $DOMAIN  ->  $SERVER_IP   (TTL 300)
    CAA  $DOMAIN  ->  0 issue "letsencrypt.org"   (recommended)
    no AAAA record for $DOMAIN; remove parking records
  Provider firewall / security group, if any: allow tcp $NEW_SSH_PORT, tcp 80, tcp 443, udp $AWG_PORT.
  Keep the provider's web console at hand: it is the way back if SSH ever breaks.
EOF
  if [ -n "${SSH_CONNECTION:-}" ] && [ -z "${TMUX:-}${STY:-}" ]; then
    warn "you are in a plain SSH session. If it drops, the build stops; just run the same command again to resume."
  fi
}

# ---------------------------------------------------------------- phases
preflight() {
  run_step pre-server 'RESULT: preconditions met' "$SERVER_IP" "$AWG_PORT"
  if [ "${SKIP_PREFLIGHT:-0}" = 1 ] || has_done preflight-verdict; then return 0; fi
  if ! has_done reach; then
    hdr "reach (40 popular services, fetched from this server)"
    body_reach > "$S/s/reach.sh"; bash "$S/s/reach.sh" "$SERVER_IP" < /dev/null 2>&1 | tee "$S/log/reach.log"; mark_done reach
  fi
  if ! has_done blocklists; then
    hdr "blocklists (Roskomnadzor registry, DNSBLs, Russian vantage points)"
    body_blocklists > "$S/s/blocklists.sh"; bash "$S/s/blocklists.sh" "$SERVER_IP" 22 < /dev/null 2>&1 | tee "$S/log/blocklists.log"; mark_done blocklists
  fi
  verdict
}

verdict() {
  local nogo=() caution=() L="$S/log"
  local nf nru nruok listed
  # services: FAIL/BLOCK outside the anti-bot sites
  nf=$(grep -E '^(FAIL|BLOCK) ' "$L/reach.log" | grep -vE 'Reddit|Stack Overflow|ChatGPT' | wc -l)
  [ "$nf" -ge 5 ] && nogo+=("$nf services refuse or cannot reach this address")
  [ "$nf" -ge 1 ] && [ "$nf" -lt 5 ] && caution+=("$nf services refuse this address: $(grep -E '^(FAIL|BLOCK) ' "$L/reach.log" | grep -vE 'Reddit|Stack Overflow|ChatGPT' | awk '{print $3}' | tr '\n' ' ')")
  # registry
  grep -qE '^(ip|subnet)\.lst .*: LISTED' "$L/blocklists.log" && nogo+=("the address or its subnet is in the Roskomnadzor registry")
  grep -qE 'other entries in the same /24: [1-9]' "$L/blocklists.log" && caution+=("other addresses in the same /24 are in the registry")
  grep -qE 'LISTED \(127' "$L/blocklists.log" && caution+=("listed on a mail DNSBL")
  grep -qE 'NOT CHECKED|NO RESULT' "$L/blocklists.log" && caution+=("some blocklist checks could not run")
  # Russian vantage points, TCP 22
  nru=$(sed -n '/^TCP 22:/,/^ping:/p' "$L/blocklists.log" | grep -cE '^  ru')
  nruok=$(sed -n '/^TCP 22:/,/^ping:/p' "$L/blocklists.log" | grep -cE '^  ru[0-9]*: OK')
  [ "$nru" -gt 0 ] && [ $((nru - nruok)) -ge 2 ] && nogo+=("TCP 22 fails from $((nru - nruok)) of $nru Russian nodes")
  # host facts
  grep -q 'clock not synchronized' "$L/pre-server.log" && caution+=("NTP not synchronized")
  local up; up=$(grep -oE 'server download [0-9]+ Mbit/s, upload [0-9]+' "$L/pre-server.log" | grep -oE '[0-9]+' | sort -n | head -1)
  [ -n "$up" ] && [ "$up" -lt 10 ] && caution+=("server uplink under 10 Mbit/s")

  hdr "Pre-flight verdict"
  say "  Services: $(grep -E '^summary:' "$L/reach.log" | sed 's/^summary: //')"
  say "  Registry: $(grep -E '^(ip|subnet)\.lst' "$L/blocklists.log" | sed 's/ (.*lines)//' | tr '\n' ';')"
  say "  From Russia, TCP 22: ${nruok}/${nru} nodes connect"
  grep -q 'cloud-flavour kernel' "$L/pre-server.log" && say "  Kernel: cloud flavour (AmneziaWG's self-test decides; it passed on CubePath's Debian 13 image)"
  say "  (Not measured: the path from YOUR network to the server. Test the finished VPN from where you will use it.)"
  if [ ${#nogo[@]} -gt 0 ]; then
    printf '  %sNO-GO%s: %s\n' "$R" "$N" "$(IFS=';'; echo "${nogo[*]}")"
    [ ${#caution[@]} -gt 0 ] && say "  also: $(IFS=';'; echo "${caution[*]}")"
    if [ "${FORCE:-0}" = 1 ]; then warn "continuing because of --force"
    else die "this address looks blocked or refused. Ask the provider for another address, or rerun with --force."; fi
  elif [ ${#caution[@]} -gt 0 ]; then
    printf '  %sCAUTION%s: %s\n' "$Y" "$N" "$(IFS=';'; echo "${caution[*]}")"
    if interactive; then confirm "Continue anyway?" || die "stopped at the pre-flight verdict"; fi
  else
    printf '  %sGO%s\n' "$G" "$N"
  fi
  mark_done preflight-verdict
}

phase_user() {
  run_step 01-user '01-user OK' "$ADMIN_USER" "$S/secrets/admin_keys"
  if ! has_done admin-password; then
    printf '%s:%s\n' "$ADMIN_USER" "$(cat "$S/secrets/sudo.pass")" | chpasswd || die "chpasswd failed"
    mark_done admin-password
  fi
  if ! has_done reboot-after-upgrade; then
    if grep -q REBOOT-NEEDED "$S/log/01-user.log"; then
      mark_done reboot-after-upgrade
      hdr "Reboot needed (a new kernel was installed; the AmneziaWG module is built for the running kernel)"
      say "After the reboot, log in as root on port 22 again and run the same command: the build continues."
      if interactive && ! confirm "Reboot now?"; then say "Reboot when ready, then rerun."; exit 0; fi
      systemctl reboot; exit 0
    fi
    mark_done reboot-after-upgrade
  fi
  if ! has_done admin-proven; then
    hdr "Prove the admin login (port $SSH_PORT)"
    prove_login "$SSH_PORT" "admin" || die "the admin cannot log in with the key: nothing about SSH was changed yet"
    mark_done admin-proven
  fi
}

phase_ssh() {
  local P=$NEW_SSH_PORT c n t
  # The 15-minute switch of 02 may have reverted the port change after it was proven (03 not yet run, or stopped by it):
  # start the migration over instead of failing at 03 on every rerun.
  if has_done ssh-port-proven && ! has_done 03-lockdown && ! ss -tlnH | awk '{print $4}' | grep -Eq ":$SSH_PORT\$"; then
    warn "sshd no longer listens on $SSH_PORT (the 15-minute switch reverted it): proving the new port again"
    sed -i -e '/^02-ssh-fw$/d' -e '/^ssh-port-proven$/d' "$DONE"; setvar SSH_PORT 22
  fi
  if ! has_done ssh-port-proven; then
    # 02 is safe to rerun and re-arms the switch: rerun it until the port is proven, so a run that stopped here (and was
    # perhaps reverted since) never resumes against a port sshd no longer serves
    sed -i '/^02-ssh-fw$/d' "$DONE"
    run_step 02-ssh-fw '02-ssh-fw OK' "$P"
    wait_ssh_listen "$P" || die "sshd does not listen on $P"
    hdr "Prove the new SSH port $P before port 22 is closed (a 15-minute dead-man's switch is armed)"
    if ! prove_login "$P" "new-port"; then
      say "The 02 change undoes itself within 15 minutes (sshd returns to port 22 with root login)."
      die "the new SSH port does not accept the admin login"
    fi
    say "  probing TCP $P from check-host.net nodes (ufw and the provider's firewall)..."
    for t in 1 2 3; do
      read -r c n < <(ext_tcp "$P")
      [ "$n" -gt 0 ] && break
      [ "$t" -lt 3 ] && { say "  no answer from check-host.net, trying again in 30 s"; sleep 30; }
    done
    if [ "$n" -gt 0 ] && [ "$c" = 0 ]; then
      die "TCP $P is not reachable from outside (0 of $n probe nodes): open it in the provider's firewall, wait 15 minutes for the automatic revert, then rerun."
    elif [ "$n" = 0 ]; then
      if interactive; then warn "check-host.net gave no answer: your own login test below is the only outside proof"
      elif [ "${FORCE:-0}" = 1 ]; then warn "check-host.net gave no answer: closing port 22 anyway because of --force"
      else die "check-host.net gave no answer, so nothing proved TCP $P from outside and port 22 stays open. The change reverts itself within 15 minutes; rerun later, rerun without --yes to test the login yourself, or add --force."; fi
    else say "  PASS TCP $P reachable from outside ($c of $n nodes)"; fi
    if interactive; then
      say ""
      say "${B}Test it yourself now${N}, from your computer, in a NEW terminal (keep this session open):"
      say "    ssh -p $P $ADMIN_USER@$SERVER_IP"
      confirm "Did that login work?" || { die "stopped before closing port 22. The SSH change undoes itself within 15 minutes; rerun after fixing the cause."; }
    fi
    setvar SSH_PORT "$P"; mark_done ssh-port-proven
  fi
  run_step 03-lockdown '03-lockdown OK' "$ADMIN_USER" "$SSH_PORT"
  if ! has_done 04-limits; then
    if ! has_done 04-limits-apply; then STEP_SRC=04-limits run_step 04-limits-apply 'applied: prove' "$ADMIN_USER" apply; fi
    if prove_login "$SSH_PORT" "limits"; then
      body_04_limits > "$S/s/04-limits.sh"
      bash "$S/s/04-limits.sh" "$ADMIN_USER" cancel 2>&1 | tee "$S/log/04-limits-cancel.log"
      grep -q 'limits kept' "$S/log/04-limits-cancel.log" || { sed -i '/^04-limits-apply$/d' "$DONE"; die "the 3-minute switch fired before it was cancelled: rerun"; }
      mark_done 04-limits
    else
      sed -i '/^04-limits-apply$/d' "$DONE"
      die "fresh login failed with the extra sshd limits; they revert by themselves within 3 minutes. Rerun afterwards."
    fi
  fi
  run_step 05-host '05-host OK'
}

phase_dns() {
  has_done dns && return 0
  hdr "Waiting for DNS: $DOMAIN -> $SERVER_IP (no AAAA)"
  local i a aaaa max=$(( ${DNS_WAIT:-30} * 2 ))
  for i in $(seq 1 "$max"); do
    a=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=A" | grep -oE '"data":"[0-9.]+"' | cut -d'"' -f4 | sort | tr '\n' ' ')
    aaaa=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=AAAA" | grep -oE '"data":"[0-9a-fA-F:.]*:[0-9a-fA-F:.]*"' | wc -l)
    if [ "${a% }" = "$SERVER_IP" ] && [ "$aaaa" = 0 ]; then say "  PASS $DOMAIN -> $SERVER_IP, no AAAA"; mark_done dns; return 0; fi
    [ $((i % 4)) = 1 ] && say "  not yet: A='${a% }' AAAA records: $aaaa (waiting up to ${DNS_WAIT:-30} min; create: A $DOMAIN -> $SERVER_IP)"
    sleep 30
  done
  die "DNS for $DOMAIN does not point at $SERVER_IP (or has an AAAA record). Fix it at the registrar, then rerun."
}

xui_reset() { # remove a 3x-ui left by an interrupted 20-xui, so the step can start over (no client has used it yet)
  has_done 20-xui && return 0
  [ -e /usr/local/x-ui ] || [ -e /etc/x-ui ] || return 0
  has_done 30-inbound && die "3x-ui is half installed but 30-inbound is done: not removing it"
  if [ -s /etc/x-ui/x-ui.db ] && [ "$(sqlite3 /etc/x-ui/x-ui.db 'select count(*) from inbounds' 2>/dev/null || echo 0)" != 0 ]; then
    die "3x-ui from an interrupted 20-xui already has inbounds: not removing it. Check /etc/x-ui by hand."
  fi
  warn "removing the 3x-ui left by an interrupted 20-xui (it has no inbound yet), then installing it again"
  systemctl disable --now x-ui >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/x-ui.service /usr/bin/x-ui; systemctl daemon-reload
  rm -rf /usr/local/x-ui /etc/x-ui
  # 20-xui puts the decoy vhost back from its own backup before patching it
}

phase_vpn() {
  ( umask 077; body_decoy_tgz | base64 -d > "$S/decoy.tgz" ) || die "cannot unpack the embedded decoy site"
  run_step 10-web '10-web OK' "$DOMAIN" "$S/decoy.tgz"
  xui_reset
  run_step 20-xui '20-xui OK' "$DOMAIN" "$SSH_PORT"
  run_step 30-inbound '30-inbound OK' "$DOMAIN" "$SSH_PORT"
  run_step 40-backup '40-backup OK'
  run_step 31-ru-block 'PASS Xray restarted, listens on 443'
}

wan_if() { ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'; }

phase_awg() {
  run_step 50-awg-install 'amneziawg-tools v3\.1\.[0-9]'
  run_step 51-awg-genconf "UDP port: $AWG_PORT\$" "$SERVER_IP" "$AWG_PORT"
  local WAN; WAN=$(wan_if); [ -n "$WAN" ] || die "no WAN interface found"
  run_step 52-awg-block 'awg-block: loaded table inet awg' awg0 "$WAN" 10.89.37.0/24 "$AWG_PORT"
  run_step 53-awg-firewall 'ufw rules mentioning amneziawg: 2' "$SERVER_IP"
  run_step 54-awg-start 'listen-port as configured: yes'
  run_step 55-awg-selftest 'result: [0-9]+ passed, 0 failed' "$SERVER_IP"
}

OUT() { printf '/home/%s/vpn-secrets' "$ADMIN_USER"; }
phase_handover() {
  local O; O=$(OUT)
  install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$O"
  if ! has_done awg-client-file; then
    if [ -e /root/awg-client.conf ]; then
      install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" /root/awg-client.conf "$O/awg-client.conf"
      cmp -s /root/awg-client.conf "$O/awg-client.conf" || die "copying the AmneziaWG client config failed"
      shred -u /root/awg-client.conf
    fi
    [ -s "$O/awg-client.conf" ] || die "the AmneziaWG client config is missing"
    mark_done awg-client-file
  fi
  if [ "$TELEGRAM" = yes ]; then
    if ! has_done 41-telegram; then
      [ -s "$S/secrets/telegram.env" ] || die "Telegram was requested but $S/secrets/telegram.env is gone: rerun with --telegram-file"
      run_step 41-telegram 'receiver started' "$S/secrets/telegram.env"
    fi
  fi
  if ! has_done sub-url; then
    ( . /etc/x-ui/panel-credentials.env; umask 077; printf 'https://%s/%s/%s\n' "$DOMAIN" "$SUB_PATH" "$SUB_ID" > "$O/subscription-url.txt" )
    chown "$ADMIN_USER:" "$O/subscription-url.txt"; chmod 600 "$O/subscription-url.txt"
    local code; code=$(printf 'url = "%s"\n' "$(cat "$O/subscription-url.txt")" | curl -s -m 20 -o /dev/null -w '%{http_code}' -K -)
    [ "$code" = 200 ] || die "the subscription URL over the public 443 answers $code, expected 200"
    say "  PASS subscription URL answers 200 over the public 443"
    mark_done sub-url
  fi
  if [ "$PW_GENERATED" = yes ] && [ ! -e "$O/sudo.pass" ] && ! has_done sudo-pass-handed; then
    install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" "$S/secrets/sudo.pass" "$O/sudo.pass"; mark_done sudo-pass-handed
  fi
}

phase_verify() { # phase_verify [final]
  local f=${1:-}
  for n in 90-verify 91-test-reality 92-ext-check; do sed -i "/^$n\$/d" "$DONE" 2>/dev/null; done
  run_step 90-verify 'RESULT: ALL CHECKS PASSED' "$SSH_PORT" "$SERVER_IP" $f
  run_step 91-test-reality 'result: [0-9]+ passed, 0 failed' "$DOMAIN"
  run_step 92-ext-check 'RESULT: external checks passed' "$SERVER_IP" "$DOMAIN" "$SSH_PORT"
}

self_install() {
  local me; me=$(readlink -f "$0" 2>/dev/null || true)
  if [ -n "$me" ] && [ -f "$me" ] && [ "$me" != /usr/local/sbin/vpn-setup ]; then install -m 700 "$me" /usr/local/sbin/vpn-setup; fi
}

report() {
  local O; O=$(OUT)
  local cert; cert=$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" 2>/dev/null | cut -d= -f2)
  hdr "Done"
  cat <<EOF
  Server        $SERVER_IP  ($DOMAIN, certificate until $cert)
  SSH           ssh -p $SSH_PORT $ADMIN_USER@$SERVER_IP      (root login and port 22 are closed)
  AmneziaWG     UDP $AWG_PORT
  Sudo password $([ "$PW_GENERATED" = yes ] && echo "generated: $O/sudo.pass" || echo "the one you typed")
  Telegram bot  $TELEGRAM

  Your files (copy them off the server, then delete them there):
    $O/subscription-url.txt   Reality: import into v2rayN / v2rayNG / Hiddify / Streisand
    $O/awg-client.conf        AmneziaWG: import into the Amnezia VPN app 5.0.1.5+ (ONE device at a time)
$([ "$PW_GENERATED" = yes ] && echo "    $O/sudo.pass              the admin's sudo password")
  From your computer:
    scp -P $SSH_PORT -r $ADMIN_USER@$SERVER_IP:vpn-secrets ./vpn-secrets && ssh -p $SSH_PORT $ADMIN_USER@$SERVER_IP 'rm -rf vpn-secrets'

  Check from your devices: the IP-check page must show $SERVER_IP through either entrance; Russian sites must fail fast.
  Reality works on mobile data; UDP (AmneziaWG) is often blocked there. No torrents through either tunnel.
  Panel (loopback only): sudo cat /etc/x-ui/panel-credentials.env, then
    ssh -p $SSH_PORT -N -L 18080:127.0.0.1:<PANEL_PORT> $ADMIN_USER@$SERVER_IP  and open http://127.0.0.1:18080/<PANEL_PATH>/
  Later: 'sudo vpn-setup verify' re-runs every check; 'sudo vpn-setup status' shows the AmneziaWG peer.
  Not auto-updated: 3x-ui and the Amnezia packages. Backups (/var/backups/x-ui) stay on this disk: copy one off now and then.
EOF
}

reboot_test() {
  has_done reboot-test && return 0
  hdr "Reboot test (proves everything comes back by itself)"
  if interactive; then confirm "Reboot now? Afterwards run 'sudo vpn-setup verify' as $ADMIN_USER on port $SSH_PORT." || { say "Skipped. Reboot later and run 'sudo vpn-setup verify'."; return 0; }
  elif [ "${YES:-0}" != 1 ]; then return 0; fi
  mark_done reboot-test
  say "Rebooting through the scheduled-reboot path. Then: ssh -p $SSH_PORT $ADMIN_USER@$SERVER_IP 'sudo vpn-setup verify'"
  touch /run/reboot-required && systemctl start --no-block reboot-if-required.service
}

# ---------------------------------------------------------------- commands
cmd_install() {
  [ "$(id -u)" = 0 ] || die "run as root (or with sudo)"
  . /etc/os-release 2>/dev/null; [ "${ID:-}" = debian ] && [ "${VERSION_ID:-}" = 13 ] || die "Debian 13 (trixie) is required, found ${PRETTY_NAME:-unknown}"
  command -v curl >/dev/null || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates; } < /dev/null >/dev/null
  mkdir -p "$S"; chmod 700 "$S"; touch "$DONE"
  logl "vpn-setup $VPN_SETUP_VERSION install"
  gather_config
  self_install
  show_plan
  if interactive && ! has_done plan-confirmed; then
    confirm "Start the build? (sshd and firewall changes, up to two reboots)" || exit 0
  fi
  has_done plan-confirmed || mark_done plan-confirmed
  preflight
  phase_user
  phase_ssh
  phase_dns
  phase_vpn
  phase_awg
  phase_handover
  phase_verify final
  rm -f "$S/secrets/telegram.env"
  report
  logl "build complete"
  reboot_test
}

cmd_verify() {
  [ "$(id -u)" = 0 ] || die "run with sudo"
  loadconf; [ -n "${DOMAIN:-}" ] || die "no build found in $S"
  phase_verify final
  say ""; say "${G}All checks passed.${N}"
}

cmd_status() { [ "$(id -u)" = 0 ] || die "run with sudo"; body_57_awg_status > "$S/s/57-awg-status.sh"; bash "$S/s/57-awg-status.sh"; }

main() {
  local cmd=install
  case "${1:-}" in install|verify|status) cmd=$1; shift;; help|-h|--help) usage; exit 0;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain) OPT_DOMAIN=${2:?}; shift 2;;
      --admin-user) OPT_ADMIN=${2:?}; shift 2;;
      --admin-password-file) OPT_PWFILE=${2:?}; shift 2;;
      --admin-key-file) OPT_KEYFILE=${2:?}; shift 2;;
      --admin-key) OPT_KEY=${2:?}; shift 2;;
      --awg-port) OPT_AWG_PORT=${2:?}; shift 2;;
      --telegram-file) OPT_TGFILE=${2:?}; shift 2;;
      --ssh-port) OPT_PORT=${2:?}; shift 2;;
      --server-ip) OPT_IP=${2:?}; shift 2;;
      --dns-wait) DNS_WAIT=${2:?}; shift 2;;
      --yes|-y) YES=1; shift;;
      --force) FORCE=1; shift;;
      --skip-preflight) SKIP_PREFLIGHT=1; shift;;
      *) usage; die "unknown option: $1";;
    esac
  done
  "cmd_$cmd"
}

# ---------------------------------------------------------------- embedded step scripts (from the runbook)
body_01_user() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root. Usage: bash 01-user.sh <ADMIN_USER> <AUTHORIZED_KEYS_FILE>
# Upgrades the system, installs the base packages, creates the sudo user with the given public key(s). Prints REBOOT-NEEDED if so.
# Safe to rerun: an existing user (from an interrupted earlier run) is kept and gets the keys again.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}; KEYS=${2:?AUTHORIZED_KEYS_FILE}
export DEBIAN_FRONTEND=noninteractive
. /etc/os-release
[ "$ID" = debian ] && [ "$VERSION_ID" = 13 ] || { echo "ABORT: Debian 13 required, found $PRETTY_NAME"; exit 1; }
[[ "$ADMIN" =~ ^[a-z][a-z0-9_-]{2,30}$ ]] || { echo "ABORT: bad user name"; exit 1; }
[ -s "$KEYS" ] || { echo "ABORT: $KEYS missing or empty"; exit 1; }

echo 'DPkg::Lock::Timeout "300";' > /etc/apt/apt.conf.d/80-lock-timeout      # first-boot cloud-init/apt-daily may hold the dpkg lock
apt-get update -qq < /dev/null
apt-get -y -qq -o Dpkg::Options::=--force-confold dist-upgrade < /dev/null
apt-get install -y -qq sudo ufw curl ca-certificates python3 sqlite3 openssl iproute2 iputils-ping nftables < /dev/null

if id "$ADMIN" >/dev/null 2>&1; then echo "user $ADMIN exists (earlier run): keeping it"; usermod -aG sudo "$ADMIN"
else useradd -m -s /bin/bash -G sudo "$ADMIN"; fi
install -d -m 700 -o "$ADMIN" -g "$ADMIN" "/home/$ADMIN/.ssh"
install -m 600 -o "$ADMIN" -g "$ADMIN" "$KEYS" "/home/$ADMIN/.ssh/authorized_keys"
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
__VPN_STEP_EOF__
}

body_02_ssh_fw() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_03_lockdown() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_04_limits() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_05_host() { cat <<'__VPN_STEP_EOF__'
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
# systemd-resolved answers LLMNR on TCP/UDP 5355 on every interface in some cloud images: turn it off (ufw blocks it anyway)
if systemctl is-active --quiet systemd-resolved; then
  install -d -m 755 /etc/systemd/resolved.conf.d
  printf '# Managed by the vpn runbook.\n[Resolve]\nLLMNR=no\nMulticastDNS=no\n' > /etc/systemd/resolved.conf.d/90-no-llmnr.conf
  systemctl restart systemd-resolved
  for i in $(seq 1 10); do ss -lnH | grep -q ':5355 ' || break; sleep 1; done
  ss -lnH | grep -q ':5355 ' && { echo "FAIL: something still listens on 5355"; exit 1; }
  echo "LLMNR and mDNS off in systemd-resolved"
fi
echo "cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control) qdisc=$(cat /proc/sys/net/core/default_qdisc) swappiness=$(cat /proc/sys/vm/swappiness)"
/usr/sbin/swapon --show; free -m | sed -n 1,3p
[ "$(cat /proc/sys/net/ipv4/tcp_congestion_control)" = bbr ] && [ "$(cat /proc/sys/net/core/default_qdisc)" = fq ] || { echo "FAIL: bbr/fq not active"; exit 1; }
echo "05-host OK"
__VPN_STEP_EOF__
}

body_10_web() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root. Usage: bash 10-web.sh <DOMAIN> <DECOY_TGZ>
# nginx (port 80: ACME + redirect), Let's Encrypt certificate (HTTP-01, no contact email), the decoy site on 127.0.0.1:8443:
# Ente Photos' sign-in screen (static port, AGPL) with a mock of its SRP login API that never receives a password and
# answers every attempt with 401 "incorrect password" after about a second. The mock is not logged.
# The domain must already resolve to this server (A record, no AAAA).
set -euo pipefail
DOMAIN=${1:?DOMAIN}; DECOY=${2:?DECOY_TGZ}
[ -s "$DECOY" ] || { echo "ABORT: $DECOY missing"; exit 1; }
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

rm -rf /var/www/decoy.new; install -d -m 755 /var/www/decoy.new
tar -xzf "$DECOY" -C /var/www/decoy.new --no-same-owner --no-same-permissions
chmod -R u=rwX,go=rX /var/www/decoy.new
rm -rf /var/www/decoy; mv /var/www/decoy.new /var/www/decoy
[ -s /var/www/decoy/index.html ] || { echo "FAIL: decoy index.html missing"; exit 1; }
# per-server constants for the mock API, so two servers never answer byte-identically
uuid=$(cat /proc/sys/kernel/random/uuid); sid=$(cat /proc/sys/kernel/random/uuid)
salt=$(openssl rand -base64 16); kek=$(openssl rand -base64 16); srpb=$(openssl rand -base64 384 | tr -d '\n')
pad=$(printf '%*s' 420 '')
cat > /etc/nginx/conf.d/20-decoy.conf <<EOT
# Managed by the vpn runbook. Decoy site on loopback; Reality's "target" points here.
# Ente Photos sign-in page (static) and a mock of its login API. The mock never logs: no access log, and the client sends
# no password (random SRP proof values only).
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
    server_tokens off;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location = / { try_files /index.html =404; }
    location ~ ^/(login|signup|credentials|verify|recover)\$ { try_files /index.html =404; }
    location ^~ /images/ { expires 7d; try_files \$uri =404; }
    location ^~ /fonts/ { expires 30d; try_files \$uri =404; }
    location = /LICENSE.txt { default_type text/plain; try_files \$uri =404; }

    location = /api/ping { access_log off; default_type application/json; return 200 '{"message":"pong","id":"$sid"}'; }
    location = /api/users/srp/attributes {
        access_log off; default_type application/json;
        return 200 '{"attributes":{"srpUserID":"$uuid","srpSalt":"$salt","memLimit":1073741824,"opsLimit":4,"kekSalt":"$kek","isEmailMFAEnabled":false}}';
    }
    location = /api/users/srp/create-session {
        access_log off; default_type application/json;
        return 200 '{"sessionID":"$sid","srpB":"$srpb"}';
    }
    location = /api/users/srp/verify-session {
        # about one second, like a real key derivation: the padded body is sent at 400 bytes/s
        access_log off; default_type application/json; limit_rate 400;
        return 401 '{"code":"UNAUTHORIZED","message":"incorrect password"}$pad';
    }
    location / { return 404; }
}
EOT
nginx -t
systemctl reload nginx

H="--resolve $DOMAIN:8443:127.0.0.1"
[ "$(curl -sk $H -o /dev/null -w '%{http_code} h%{http_version}' https://$DOMAIN:8443/)" = "200 h2" ] || { echo "FAIL: decoy page is not 200/h2"; exit 1; }
grep -q 'Ente' /var/www/decoy/index.html && grep -q 'Affero' /var/www/decoy/LICENSE.txt || { echo "FAIL: decoy page or its license missing"; exit 1; }
[ "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN:8443/api/users/srp/attributes?email=a%40b.c")" = 200 ] || { echo "FAIL: mock attributes is not 200"; exit 1; }
t=$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code} %{time_total}' https://$DOMAIN:8443/api/users/srp/verify-session)
echo "mock login: $t"
[ "${t% *}" = 401 ] && awk -v s="${t#* }" 'BEGIN { exit !(s >= 0.5 && s < 5) }' || { echo "FAIL: mock login is not a delayed 401"; exit 1; }
[ "$(curl -sk $H -o /dev/null -w '%{http_code}' https://$DOMAIN:8443/nope)" = 404 ] || { echo "FAIL: unknown path is not 404"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://$DOMAIN/x")" = 301 ] || { echo "FAIL: port 80 does not redirect"; exit 1; }
echo | openssl s_client -connect 127.0.0.1:8443 -servername "$DOMAIN" 2>/dev/null | grep -E 'subject=|issuer=|Verification'
echo "10-web OK"
__VPN_STEP_EOF__
}

body_20_xui() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root through sudo. Usage: bash 20-xui.sh <DOMAIN> <SSH_PORT>
# 3x-ui v3.8.5 from the official release (sha256 pinned here, cross-checked with the release's own checksums), loopback-only
# panel and subscription server with random ports and paths, the systemd service, and the subscription proxy block inside the decoy vhost. Secrets go to
# /etc/x-ui/panel-credentials.env (root 600); nothing secret is printed.
set -euo pipefail
DOMAIN=${1:?DOMAIN}; SSH_PORT=${2:?SSH_PORT}
VER=v3.8.5
# Pinned: the release's own checksums (asset digest, .sha256 file) come from the same place as the tarball, so a tampered
# release would pass them. Moving to another version: update VER and this value together, from a download you checked.
PIN_SHA256=6a85c110a04a727613c933c54ae602b8d37dab8876c6e20a6d46623010dd9d3c
GH_DIGEST=$(curl -fsS --retry 3 --connect-timeout 15 https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/$VER \
  | python3 -c 'import sys, json; d = json.load(sys.stdin); print([a["digest"] for a in d["assets"] if a["name"] == "x-ui-linux-amd64.tar.gz"][0].split(":", 1)[-1])') || GH_DIGEST=
[ ${#GH_DIGEST} -eq 64 ] || { echo "note: no digest from the GitHub API (rate limit?): checking the pinned and the .sha256 values"; GH_DIGEST=; }
BASE=https://github.com/MHSanaei/3x-ui/releases/download/$VER
D=/root/xui-dl; rm -rf $D; install -d -m 700 $D; cd $D
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz $BASE/x-ui-linux-amd64.tar.gz
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz.sha256 $BASE/x-ui-linux-amd64.tar.gz.sha256
file_sum=$(awk 'NR==1{print $1}' x-ui.tgz.sha256); actual=$(sha256sum x-ui.tgz | awk '{print $1}')
[ "$actual" = "$PIN_SHA256" ] && [ "$actual" = "$file_sum" ] && [ "$actual" = "${GH_DIGEST:-$actual}" ] && echo CHECKSUMS MATCH || { echo CHECKSUM MISMATCH; exit 1; }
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
PANEL_PATH=$(rnd 18); PANEL_USER=$(rnd 10); PANEL_PASS=$(rnd 20); SUB_PATH=api/files/$(rnd 24)    # looks like an Ente API path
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
assert '# Subscription:' not in s, 'already patched'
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
__VPN_STEP_EOF__
}

body_30_inbound() { cat <<'__VPN_STEP_EOF__'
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
wait_panel() { for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/" && break; sleep 1; done; }
wait_panel
# Resumable: the database is snapshotted before the first change. A rerun after a partial run (inbound added, then a
# failure) puts the snapshot back, so nothing is added twice. The snapshot is removed when this step succeeds.
SNAP=/etc/x-ui/x-ui.db.pre-inbound
if [ -s "$SNAP" ]; then
  echo "a partial earlier run left changes: restoring the database from before it"
  systemctl stop x-ui
  rm -f /etc/x-ui/x-ui.db-wal /etc/x-ui/x-ui.db-shm
  install -m 600 -o root -g root "$SNAP" /etc/x-ui/x-ui.db
  sed -i '/^SUB_ID=/d' /etc/x-ui/panel-credentials.env
  systemctl start x-ui
  wait_panel
else
  [ "$(sqlite3 /etc/x-ui/x-ui.db 'select count(*) from inbounds')" = 0 ] || { echo "ABORT: inbounds exist but no snapshot from an earlier run: not touching them"; exit 1; }
  sqlite3 /etc/x-ui/x-ui.db ".backup '$SNAP.tmp'"; chmod 600 "$SNAP.tmp"; mv "$SNAP.tmp" "$SNAP"
fi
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
curl -sk --resolve $DOMAIN:443:127.0.0.1 -X POST -d '{}' -w ' %{http_code}\n' https://$DOMAIN/api/users/srp/verify-session   # ... 401

sqlite3 /etc/x-ui/x-ui.db "delete from api_tokens"; sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens"   # 0
[ "$(sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens")" = 0 ] || { echo "FAIL: API tokens remain"; exit 1; }
rm -f "$SNAP"
echo "30-inbound OK"
__VPN_STEP_EOF__
}

body_31_ru_block() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_40_backup() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_41_telegram() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root. Usage: bash 41-telegram.sh <TG_ENV_FILE>
# Needs the file (two lines: TG_TOKEN=..., TG_CHAT_ID=..., mode 600); the script deletes it on exit.
# Tests the token and the chat id before changing anything, configures the panel's bot, restarts x-ui (Xray restarts: a few seconds).
set -u
ENVF=${1:?TG_ENV_FILE}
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
__VPN_STEP_EOF__
}

body_50_awg_install() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_51_awg_genconf() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root through sudo. Usage: bash 51-awg-genconf.sh <SERVER_IP> [<AWG_PORT, default 443>]   (vpn-setup passes the configured port)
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
__VPN_STEP_EOF__
}

body_52_awg_block() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root through sudo. Usage: bash 52-awg-block.sh <AWG_IF> <WAN_IF> <AWG_SUBNET> <AWG_PORT>      (awg0 <nic> 10.89.37.0/24 <port>)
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
__VPN_STEP_EOF__
}

body_53_awg_firewall() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root through sudo. Usage: bash 53-awg-firewall.sh <SERVER_IP>
# IPv4 forwarding and the two ufw rules for the tunnel (UDP/<AWG_PORT> to <SERVER_IP>, IPv4 only; the route rule limited to the tunnel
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
__VPN_STEP_EOF__
}

body_54_awg_start() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# As root through sudo. Usage: bash 54-awg-start.sh
# Starts the tunnel and enables it at boot. From here UDP/<AWG_PORT> answers valid peers. Prints no key and no obfuscation parameter.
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
__VPN_STEP_EOF__
}

body_55_awg_selftest() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_57_awg_status() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_90_verify() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# Read-only audit of the finished server (host, VPN stack, AmneziaWG). Changes nothing.
#   sudo bash 90-verify.sh <SSH_PORT> <SERVER_IP> [final]      ("final" = also require the handover to be complete)
# Prints PASS/FAIL per check; exit status is non-zero if any check failed. Prints no secret.
set -u
SSH_PORT="${1:?usage: $0 <SSH_PORT> <SERVER_IP> [final]}"; SERVER_IP="${2:?SERVER_IP}"; FINAL="${3:-}"
EXTRA="80 443"
AWG_PORT=443; [ -r /etc/awg/awg.env ] && AWG_PORT=$(awk -F= '$1 == "AWG_PORT" {print $2}' /etc/awg/awg.env)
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
[ "${udp% }" = "$AWG_PORT" ] && ok "the only UDP listener is $AWG_PORT (the tunnel; xray's unconnected outbound sockets and the DHCP client are ignored)" || bad "UDP listeners: '${udp% }' (expected $AWG_PORT)"

echo "== ufw"
u="$(ufw status verbose 2>&1)"
printf '%s\n' "$u" | grep -q '^Status: active' && ok "ufw active" || bad "ufw not active"
printf '%s\n' "$u" | grep -q 'deny (incoming)' && ok "ufw default deny incoming" || bad "ufw default is not deny incoming"
printf '%s\n' "$u" | grep -Eq "^$SSH_PORT/tcp +ALLOW IN" && ok "ufw allows $SSH_PORT/tcp" || bad "ufw rule for $SSH_PORT/tcp missing"
for p in $EXTRA; do printf '%s\n' "$u" | grep -Eq "^$p/tcp +ALLOW IN" && ok "ufw allows $p/tcp" || bad "ufw rule for $p/tcp missing"; done
printf '%s\n' "$u" | grep -Eq '^22/tcp' && bad "ufw still has a rule for 22/tcp" || ok "no ufw rule for 22/tcp"
printf '%s\n' "$u" | grep -Eq "^$SERVER_IP $AWG_PORT/udp +ALLOW IN" && ok "ufw allows $AWG_PORT/udp to $SERVER_IP (IPv4 only)" || bad "ufw rule for $AWG_PORT/udp missing"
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
test "$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/users/srp/verify-session")" = 401 && ok "decoy login answers 401 (incorrect password)" || bad "decoy login is not 401"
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
[ "$(awg show "$AWG_IF" listen-port 2>/dev/null)" = "$AWG_PORT" ] && ok "the tunnel listens on UDP/$AWG_PORT" || bad "tunnel listen port is not $AWG_PORT"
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
nr=$(grep -oE 'geoip.dat: [0-9]+ ranges' /etc/awg/awg-table.nft 2>/dev/null | head -1 | awk '{print $2}')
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
__VPN_STEP_EOF__
}

body_91_test_reality() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_92_ext_check() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# What the outside world sees of the finished server. Runs ON the server, but every port probe comes from check-host.net
# nodes outside it (a probe from the server itself would only test the loopback path). Usage: bash 92-ext-check.sh <SERVER_IP> <DOMAIN> <SSH_PORT>
# Third-party probes: indicative. "NO RESULT" means check-host.net did not answer, not that the port is closed.
SERVER_IP=${1:?SERVER_IP}; DOMAIN=${2:?DOMAIN}; SSH_PORT=${3:?SSH_PORT}
fail=0
ok()  { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; fail=1; }
info() { echo "INFO  $*"; }

# ext_tcp <port>: "<connected> <answered>" over up to 4 check-host.net nodes (any country)
ext_tcp() {
  local id r="" i t
  for t in 1 2 3; do   # check-host.net rate-limits bursts: retry after a pause
    id=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-tcp?host=$SERVER_IP:$1&max_nodes=4" | grep -oE '"request_id":"[^"]+"' | cut -d'"' -f4)
    [ -n "$id" ] && break; sleep 10
  done
  [ -n "$id" ] || { echo "0 0"; return; }
  for i in 1 2 3 4 5 6 7 8; do
    sleep 4; r=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    case "$r" in *null*|"") ;; *) break;; esac
  done
  printf '%s' "$r" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: print("0 0"); sys.exit()
v = [x for x in d.values() if x]
print(sum(1 for x in v if isinstance(x, list) and x and isinstance(x[0], dict) and "time" in x[0]), len(v))'
}

echo "== ports, probed from check-host.net nodes"
for p in "$SSH_PORT" 443 80; do
  read -r c n < <(ext_tcp "$p")
  if [ "$n" = 0 ]; then info "TCP $p: NO RESULT from check-host.net"
  elif [ "$c" -gt 0 ]; then ok "TCP $p reachable from outside ($c/$n nodes)"
  else bad "TCP $p not reachable from outside (0/$n nodes): a provider firewall?"; fi
done
for p in 22 8443; do
  read -r c n < <(ext_tcp "$p")
  if [ "$n" = 0 ]; then info "TCP $p: NO RESULT from check-host.net"
  elif [ "$c" = 0 ]; then ok "TCP $p closed from outside (0/$n nodes)"
  else bad "TCP $p is open from outside ($c/$n nodes)"; fi
done

echo "== web (decoy), as any visitor sees it"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} %{redirect_url}' "http://$DOMAIN/x")
[ "$r" = "301 https://$DOMAIN/x" ] && ok "http redirects to https with the same path" || bad "http answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} verify=%{ssl_verify_result}' "https://$DOMAIN/")
[ "$r" = "200 verify=0" ] && ok "https answers 200 with a certificate that verifies for $DOMAIN" || bad "https answer: $r"
r=$(curl -s -m 15 -X POST -d '{}' -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/users/srp/verify-session")
[ "$r" = 401 ] && ok "decoy login answers 401 (incorrect password)" || bad "login answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://$DOMAIN/nope")
[ "$r" = 404 ] && ok "unknown path is a 404" || bad "unknown path answered $r"
echo "certificate: $(echo | openssl s_client -connect "$SERVER_IP:443" -servername "$DOMAIN" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ')"
echo; [ "$fail" = 0 ] && echo "RESULT: external checks passed" || echo "RESULT: external checks FAILED"
exit "$fail"
__VPN_STEP_EOF__
}

body_blocklists() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_pre_server() { cat <<'__VPN_STEP_EOF__'
#!/usr/bin/env bash
# Facts and hard preconditions of the VPS, as root, before anything is built. Only refreshes apt lists, installs
# curl + ca-certificates and writes /etc/apt/apt.conf.d/80-lock-timeout. Usage: bash pre-server.sh <SERVER_IP> [<AWG_PORT, default 443>]        (exit status 1 = a precondition failed)
set -u
export DEBIAN_FRONTEND=noninteractive
IP=${1:?SERVER_IP}; AWG_PORT=${2:-443}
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
ss -ulnH | awk '{print $4}' | grep -Eq "(^|:)$AWG_PORT\$" && bad "UDP $AWG_PORT (AmneziaWG) is already in use" || ok "UDP $AWG_PORT (AmneziaWG) is free"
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
__VPN_STEP_EOF__
}

body_reach() { cat <<'__VPN_STEP_EOF__'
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
__VPN_STEP_EOF__
}

body_decoy_tgz() { cat <<'__VPN_STEP_EOF__'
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
QHkxiBavURc06QLJOIST8O4r2wrr5M4UdCO4jppMj0nf7LyDKheoLhlSHBjqr8KEAjTHqivKakYW
U9IMT0wpFdkovox0FF1NR9F4Hkr2LJRs8X4lPkK5J1pa6MP3t4EPDLmWV5QHysuq2Cz+of7yGkiS
kSkWPvYS5PX49Jqq4lL/0OKqwT43cI+PFHjyO6oHQf4IJDSkp2koaRVlPGED8eeTWRFyXHiMVqB5
si30bNkWpQHIRVHzLnwZiReazN4YOciPUzCYi9l/mMSi44rL2QphnJqKqhoJCuQn+US6hlZWVcHA
dZM29D0lbXgJgj0Fb2u0wFJ/8RA2YDWAkfHs/xUeatX/Z6eSESv53+8A/Dv/X8+ePdL9f716Fu31
//3v+Kieue5FyMArkAz+kWuOHrVs/kM+8GVnr5dur5dur5dur5dur5dur5dur5dur5dur5dur5du
r5dur5dur5dur5dur5dur5dur5fu/6KP8P9hflU+dPOJ50PiVj5dPFzQaEci3f8X59ij/6+oR+/u
GfmfvXuxP+31//1v+DRWlHVv0RJ+enxyi8PYPy236eznfelvmZ9OV5131GWPlB79Vv2AQSOKq66x
Bgxl/5zXeuwAqO69tLzLSS2u7N0tekgb7dI1Z1x616EHTG3bovCy2/q37P2vE1rdcMQ++r5XFex3
1z4H7jfGefXGgY8f9dq325+Njqu8+912k1++b1nV70vrW/VpXFi/uqoxFWr787Dnax469/SVx2z7
eO2yt77ZzT6vlZ8Umh5fFj9q8uSrZo/evfvOYatvPfPlu296rNMbB35wyAdXH3HVkI+e7Tl4xOav
jFvfK/l+yjfOhr7PHX/3rOum15Zt23fJdee2/uaIX9vlXV157+lbdl45/PGLp817/cKxt3ULP/fp
om2rXl5+3eKznv+4+p2H7pq6/slBb/656ZWOsZ3Hn/ryov275dxx9tS8I0545Yph2184tN9H380/
99e7Z8wP9loxrfayay7YkThy1XPTPrzvklW/zD+r4K9znTW+Z6OD63LCM87pvi3w26vjinPO6hF+
+ZOROUfsKnv7tGMuOLvLsFduWX/VyE/n7TjxX8/u+uq9108uavvHIYHOc/3FPd9pc9GSuYddu7Ld
ef51M+55YurgplvX/njeyxPq32jxVnnqpOoOgYc33tZ6/YSpD+173Bu7G25aOuTn37/7a/eH9rNz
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
FRNgAsxZVBARBYwIKgZERYyEt8aYa3fT3HsPRzn3vHe/d/3O/9Oru/auqhVmHHNM1/mQihdcurLc
helZ/a64o1nrjm0P3nvGXXPrrhnbouCc77+dPb7HYYfeGB1S8ejrPq5Q/8R9G6w595JO93Wo2KXM
sAuXLnu7Y1GP3+b2bX7n+vYX3/7iF5WeO6jmUdV+b3zBWfc+2bf7wg0HXDbvsw5rr91zz7XX3D1u
9nu5geOXXX7NirNrL2+09otdKyx48rSGJzR774zn9+7doeMDWzZW23/9GUMPWfja/A0/vzGksFqz
Pw60I8tV6fdpl05dhq6q9N5T7+289+hZV8wdv75ui/l3Tt5YtcM3V5Srvldy1m5lRyw4oGXXiy/8
6PGG83qM3/+133ZeX/X0z88/s/Kd0UUH1vprxtvzzqhx15T7qlaqXmXinDcWfNTzs3ndeh5XfXrn
pab8xl/u/vTZjX+d0/KXb04tO7nTwopzf/yiwbQq5Ze/NvrCqlNrtp1/R7dlu7db9OSjx59zcpcO
lbvZDrpVz8PPrjqyygvn9bk1O+z0gxa3rT/qqR9qF942cv/TZxx046ieF12wbtp+4+//aN5x95vz
e/9x2601nrFTPzi69rBj9r/hnp1q3bK56jEXr376iFdeSJ7/4tRFLQ8YfteAFX2qbjrv5r0P++6p
e3P1R7f4tku9OwuubXZVbkW3VUtPPq2XWd1oXMezrzvuylY/fLfp6t8u3bPW7N9OXTm53uzCCQOe
ve6hMq999OT773Y6u1Png18b03L4tEsr7Ll4y2l3b/rpjim/vPTlyx9UOPKyLudefP5pK+o91rJl
5/vj8uNvP+vqJ57atOt7Bxd+WaZsm/fPuWfa2LEL1i0c906H1hcv63Te87NbP91u7rdPf31X+zOf
erHC2pHnnjZhmd3Uu12fIfO+6m2eOq/+96dWnTzxnffX3NXxj3anfLbLlQ3/WNh116ULT6737Pkb
r/rz7J3e+bjjS6OK5ncb1ejBx+d+v/ikx5e2veGMx/+8tfrMWe+f+f0blc8/4pP577Tf4817Op4w
59UFV3faVLX9Icd9P+X+du9vuqppg4vH/tn+2C7nNz/siW9G3T6jyaNDah3y/YYTp3140/HTDphp
ft/jxhXdr7/4lZdH7j30ogUXP1fm15dmnDV66sG1GnafdWytteuf3LLymH0/Gbv53C2XVay1/6c/
zfu63/pxF3xw1mfN2n17xd7Nzx6zdELH0e0m/zXnytP7nj+4zjXLJsy58uXLRrd85tA3fnp25ZWT
zjj+uTObfHb/06dvblF/7lt3rL5/TY8nl/X6+fVkp5a1p9zT+O0G131r39nUqfqfF5bdq3Lhd/sM
uO/uB48qP/eLQQ9dcucF9b/6+bMqu5x258L+/R8esXnGkZver/Dx7zUXn7vwqi/WDax53b6fPHPG
hSvfve3Hiye99dkDOx/8/AU/TF41q9z8Jw9v8UGjzZPvi9cc8LGtfNnn194yYK+Pbr7+jl/7Hrl8
2ctPnf1In57f36tunD9iWKX03W+OuSynhqw58bwNXes/8OTle7SbMfzDb06s2a7zhttPOejWTs8M
bXrvbRN6vPFdm96fNjlvQu7ucveUXbLTV4c31YvXzKl0zTNn7X7Mne8dXWn8r9c98PvXN/e44Ju3
dhpRtMs7xzdd1LHr+BcXHfHL/rlT/ph6+7oLLntw1aj2jd+re8MdP+rafz5+ysi61x3a4qbxBfsc
/Gd2c6W2e9d9o/DEve6rdvIRSbsmC6pf3bD/J+/lispcecmMQ463UwduGth5+sq6Y65/+skGh636
cvLKB+Ydv2eHxm2fub//wnYdTlvd++fZO+/3yLi3kvMm1t25RYvX3t638eMf7fvSqmkdO77wmPr1
8X7nvnbAzMHz559pLr7xodrmln1W3Lv0ivbVjm7+5JidDqz02bpx64+6YO5775zW/d7LH5na4MTT
ll9cYdjq8Ve0bVptRq+OF3zf/sDbinZqc/dtdxx+/y1fz3yiWbe9n5jy8Z77f7Hfx8su7Trsg93O
26ftlgW1Hz38g8FXbqg1YvOo9e0arKm0cfH4+5rsMrxGnwF3lYk6XfnFCXOeXrvLtzs1vTJaMOGs
KS3u71fj7b4L9zij/P6vdyh3d5URL9394/gybTf/+ccprXs+t3z5+rf7NLtt0x7juvceNeLIE8dN
fP7ExtcNWX/w8z92HrJ5r+UDLl/6ZLbkpC5HjXx9+e51Hrl9+asVfjyn9awxq3daN3G/Pda+f8AP
h+864I1Fw5/o8+n7kxqfNG/jsMenHLfq3MerNN6z/QNDbJWJ3TbUqnhOnYP6rTq01ptlDryq3+u7
nPD6c+7aSer+h2fOGXde1YmrNvW4t/yYr6ZduvnXl4ZM6/jGAV+snbzy+fS9q3Kbx82tt7Hs0TXa
HNPqvdO/avd64fpf6sw4oknDug8PHdP76xNfWd8vvum8izf367hl+MkbVk98Z/i4Te/sduzOe9++
Zef7rvix+alnl3vlpAEjouef+abhluHjBlzw8o931r649cddnp591paPNk6bdk6TeZ/Nnv3Xn8O6
L7ri645j9yz3UYvvm83748LX7njsg/ePvWPaktk9jm98wTMvrW/UolWNab+d1mpJ3YYFXas9fOqb
yweebxrc+cT3b5rdvyk7+pmCe/+67pU+i/f4qPUezX6tsrnWxOUFMw6a/cgFj7S9u+LJXc+vtWnv
FR8e99FnG0cffPeLi3/uPavltI/7/LhnvS+LxvebeeNuv51T8f7mY0+p0L5/bfvCVUdevvyjBfdc
tzQdOX3/GbdcMXnBiL5Xn9Dnyyn1lnRro3e9YW2FNl1/OmfyXR9179YgafdSxzHdpyxtvqzD/V93
fq/PAy1Onddp7RW1r3tz8xl7u2anLZ//Vfvfjrmqe+sWpvtnsxdWLr/8SVd7fdUrP1/VfteGFU3l
j2q4D1pX2Hf1tbVOu+y2FZeOeKT52is6vFa7S/nvT/38o3J2yCGDrl24fH2Lu46bv3u74YuaVmq9
T9Vrf+t4abXOd+7e6rVpc+7e/bXFD5SfccNpVa/crXntU/oc2OW2lUUnnHXR2rdf1t2bN/v5iVHv
1Vi8YdZC1f+Ma34edPB1d7TZ/4kzyla6cG3HI+tctcT+8e3R931V6eUrjj71za8PWnxwpZOj2rtP
GP/VCWe3rPpr612b3XPADePXz7jmvRWLdJ2Z9ZY2mDv75hXVGr0wZj/76TV/ndF4Sv1N11a/v/ez
j5xU/bHuo5re+tiDN++eq/TCmL10hWTM59WPbHTCrWfcOu2SExpfsmRw865vte5fce7zl902olG3
q/s3eGDThA0XPfnp5Tt3OvnJCms7Nps8+qlrmv3RdY8DG5/86quPnHX3O6dOnVx4xlmnf3zD2lUP
Ljhi1/sG1aqXqzWwT7kv765S/gc1uM2iL6+bu9etx+xd+OVzW/Zwt8yMK2RfNulduLrB0A4fXdpw
/IgpK9o1GKTuGfVy8/l3nP/ngdXPPfyu3x86+YcxB8y4tEODrx5q+uYbT1z1WIVT76m45euTyj1w
hV54zTWnnXJR1YMfOTTuXPGJ2XdUnRFPvaVw8bP7L+z2wuJ6u3782cqbb77t4r2mH17p9CtOHXT9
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
8v6tb3St/2bb26acfVv/CVOG9ut/zK3nFj5+xeFlZz8/pun75/92wOlfnzn33mYv/3rNxc2O/fD1
w8q3bGMqvXjMwp6j9qs38arOC7u/9HTX2/asNWTsTqOnP1jVTVgzbkzRYe0PP+ms8996+Ix9e97f
+L4Xp/T7bVDlI59d+MTAnQbttjH6fp+nD738/nvT+Q0+vLFC5T2fef38P4dOyFr/tnyvnYffVuv6
Ixu2uql21Zrf3Nb0sh++6v2rPeDLJWX2b7X661Zzjji97Q/nNhy7/ogBuze9/qHJp1zXf4/hg6d1
uPvmWZ0/eaN7+U+eUGr0Ey9Pbjz5lCt617560iePDzr53VvVMSe+XXb11ZP19BsOOH1xLv5s2R9f
HnFpeme/NRMnfP3aHV0O6floVO0h98Zj1V9XjevlNlzxa+dF+3780/wR+71/9WlLL/lh/161Jk8/
+b4uP3c+vckru+/UYVzf8vq3D476yBVWPW/EWVeeWfDpBTMLFp057ZUGnycrN5cZfNuUXZZ8WWGX
Ob+8cVSPc6/8fuHEpVe/sXpy1b47R7ds3vvHsrMmzr63atcu531Z40Fd5YiRk3u3f/uN7svWdzv6
zPVrzhhVr/LI32ruc29aqeN3y3d5a9YR1T49vvLyWWr63MbTajerOmDTqKJ3P6y6avZ9pz15TLU3
58x7eVDB7IpP1/rs0CkNFyxvdZS7fm2DysvmHDtlv/GNF4/rsvTk8WsenVP/qV0WfdD51gan/b5m
5A/j7GcdR5z2fNvbxjxwc7UaFa8afuz48is6HvzOh/t0G3zqA1WGV3z96NduWl/myTOePHhklceb
nV3hz+oLeo14oVrln6ou+3XJ6U9VXzy+Uvlb25w04dkOvw2fvsdxq5c8fUTh5bec3Xpg/3OntCtf
bumCh9YO+G73Zc0fO23syo/bbvzh0c1/NhteYcHQHz7fr3vWodHNK4+7aeWs78bM2Pu0r93EqUeW
PfLxsu1fG7vL24Mmvlfnu9rHfLl64pHv7PrS1NF7DT573Mq+jZ8+YsLJDb75fmb3Xtc+12tYxa8G
j+y6f8uj1p94+gWDFuphG1q3W/pd+ePr5d7a2T50zgNH3PdqzSf3WT6hQ9dD1h+/cO7D6abnrv34
9t43TF358lnrduo8/s73a0QX9Vi8fuDje37dp7x5d8MeHefv1KJvtmGPP8s/9lfrE1v+MPeeIeWv
XdNnTpnr7nq79uNTel3x3tmbzONLynx406Q2Lx332aJOY37Ya8nAVpsntXmrRvXrms5pt/na+/5s
3S6XfX7Fd7OWVxl8wvQ2lV5+rVPvx45Qsyrsfkml53p/99chvzyy4tQLllYbPe6SFzYO2HzJkBH6
6nu6X//ah9ddd/L8E05d3DpdfeLw0dmhf8Wvv9/24nZH1//q/IbfbGkz8+wzdbzx+i3nT60yPRv1
TZMqY38esa5G1KHufrvVHbi5+8LxLzz2eL2pp1Q/qsMjrU94+4N7zviq851nvfpwwexho3ps6Xvj
ZclPuRN+W//+pdmvQ14vP/+dRdPn9U163n/cxjeXmZ7Xj49mHHv77QsG3tB47Fdv/vjZr2vvPu7T
EdUXLRodX353418blD0/efjYHk8++uRz5SdNX/fiyiseO2O/IW8NigtuG9Gw/cmH1+hbb+Mersqo
/acvaH76xcMfPax6szer3rm666Ajuu+17uElM4YcN/h5dWlRm8t7vHvZq1fpJrcdvH9h551dh/sK
W0U1Tzmi6+jT5364S+d2M1/arcmBU2tUmBUddkuL9WqPm3f75IJj9n5x7mg3bNTV/aY9nKiFm3uq
jpVPH//RB2e+eOubavzjp+w6c27R19GkGQNbvDH/08mXr6n++Ytlv9o46K3nR88a9e3ePzZfsve6
Fw9opP9scN7EA9Y1/63KcZW/Hrr2sHWHXFFj9Mzubac9tPKFB0b8+t26TVsadN9pxcpyG+e/2uus
EStu3FL2wr++2u2D4Vc1mjz8KNt6l+7Vys0/6dt3r2p1UJdBFW9q2v6lal8svuCifoUHLu+0aN0L
19V4aL9jbz/2p1Nm7X7XrF0afdv57W7m/UpvPdd63rIP3ph36u0zO/21edrczxcfuaDni7su3KXK
6lvb1f25Uv896p3/QXzfLQ8OOuS+XY5d+uOBPZKJS6qd3OWgaZ+szb38U9ny83Mvdu+48MU6Z3Y/
xkw+YESXe6/Zp2dF/fZXI14+uspbV3Vt88gVU7v1+bniY3vsHp98cd2D9v+p20NVjtil7uQHpp1y
w6vREU3e+rbm691OePjAL38ds+myAx6qeNMJ1+2/xxTbpmHltwd98Evnt96ddOFTjx562c+tlr3Z
fMwnV91sRz01972Hlu7+ZPUR74yZ2LbL+/0OfaDbA7mXK/014LFVq2on+1TZdfSHIzd9/On0p7uq
hofML9P3zwfPqvbkgptq7N5kTfpzXHfXLT8sumxW1QY95y7ts3hRp6K2xyz8pOGl1/129Ng9T/7+
jRtyp1V+8/I7Dp05+pFXbj+21cNdp4///Zzcq7mOK15zncf0WXz0hPvGNvv2w/rlV1U7YsZeAw5b
uftr3U885ZBp700+4Lhvey4Yf/z1TTf27tmh1xtRfP9xDy3vcdbxV1b9Ub1185oOF16wf+9HK0Sj
Z4wddMw1Vy+9K3rpuv1OOL3NqG/b/3rEI12K9jhr+It9o7Lp5Ve823jJSyOyt0ceuHlhvUN/rVi7
/s93Dqi36PDN31VovXLuE22eLXfmmaN3suecuySq1GfyX9NXbPFKa9mxdtnoJR3//GtpuXOqN/vm
nTO7frdP65obWrSsdPXNZZ+7oepvC2edtPvdVV/8pOLYq3/fuXmd+KLF65+9sOjN1a9PK6g6Zsuj
o35e+W7rEeNPLXNom8P7ztw49MXuI9/dMKjXbRXL3PBcwcejov0fH9v88FGPdDz07NkXrrzinXM2
NPv97tpblmz65o4BS8/t1LRqk0EvdDErjlh3zvcV6i95vtbde7/10nUPrb+pySfjhk+9ad7bzZo1
P/zMGV3eLnz8+t32L9e4+9jzarf8akjjFc+M+Lnp4PiqOT992bXipNEnn9dyTYe7GkWX2IU96ibu
5fnH3dlg1C2rd7308klLLqo35dnDu84qrLZs+pJnWl+66uPqD1UcW+HAjYvGbj7k3acOLXjm2C0b
C69fvde6Rt9eefqQPr0vrXZX966nter2/sKnnq4zulyT6TM2VF7a66BRr+7atGjJDY3KHFJzeLWZ
TW58P7viyV0P/aT6t1fVmvXyh8eeeOSsc6I9Xjq1UtsZC59b02jLzZt7du568N7DT1yyx2/ff1Rp
xj13fXfK+0sa/vhVszK3Xf3OPpOubLrnN2V6l+30/ah079NnP3bAs6OffmTgUZ8c9PIfQ94uPOe2
WQ2rNOz5wD33njLraLs0bvFTku368sqhJy3c4+uvr7z60NfaVRl6zbU3vXF5nYMWTqnY57fpo+9c
fsprt+9cZ07NZh9/cdPUxnu8NmDL7dGIt26M7mzcaL81R6YP/3Lsy7teWtBiTpuPm5w6p/uqWvMP
3riyxrPPb5406JN+r1182A23TPlw6IZFyze9+23tfi9PmdPmuZOSa7tPO6aR/fawslPW2EMv2TTn
iYZzVs65dGiP7le8N6PZYS3+euHHmadU6njVeW0uqDr/wes+6PdO9zJ/1lnjTqg5tM2SLWcvafvL
zL3aXd/o52Pa3Hj7nqceMb/Hg5+edeqSiR8N3nPqkll3X971gDvXHNL7vNat3ytcUvjH8ujiH0a2
qVDrmyNuaTfhxCHnfXjpqD7zv338uks+OeKvXMEBG36+7NllR+950ZPTF5dVLVeesPqO6YVtf/3m
sl1+ePuSGfbVL66pvbHigoNbbzh41fO3DBuyeX6/TyY+OW/1Rd2PHvFCyzfjr848uv/5TXs+fsZR
e/c4adm7W3oftdMXdSf0mX10+c4j72pWrmifBRO/P+jXTvtes7rLU6+2qXz/puicIw5+ot4jT9z/
7vLnb2hw2bmXDO2964YDvvvgz2V/3Xrdw2fv4tq+eV+3ig9/t2RTjTVlX/r8kkWfz2j/TNXXHzzo
r8e/b1P5qFX7VXqmsPE3u5/W7MC1301ecds111/29Jl3LTry97efVZ//MeqqkZ3OnnrcgBZrp8WL
Pt9zyBkDR6z4/JDTF70xcEbL9fOq7tJ5xK5fXnt5+Z49n/yhXKsWC/94vX79g6Y9P3Xwmtf2/rnB
CzuP/uu4dTVWffPz3sfcvvCCe+utnz2w27qpV99Vqdzec+tdeELBN/M2HnDTtGVNDlxvPtpvt2Y1
zynYc+MrI1X1LUv7DOl0xOydP7686vSaHU+Zeb67dtSEt9o+u6Vpu9sGjFbjWj50wJ5rH66SFF15
zOOtW3654oalz15eZH8bfU2LwQVP/1b+5nOe+vXZw9re3/j10V1vuPiQyy9cMHvLgd/d1Wj8H0/d
+tecZSMqvX1o1GLS593WNB+XXLv+yG/GVD81dUdZ9XCFl3+Yed6n2dxLPvls4h2TnykY3nbyPuV3
/f2yTgMbr/mwcJf1t/9w7GVHX7J8Qp/q0ZaRT9857bdkwqd9xz7yw+k1dl58nDvgzo9qPLth0bVb
xrx2/Sf1r9111O3lKp51T/zjrVve3bNgweIv7qu98gP1+Um/V948tVU6cerxyXFnXrrhtfmdHrmi
w+HN5s48tkaD4U3nX313lYtqfFt1Vnz8USesHnHE16+/sa7witzID+f+1Xz2Oc13td9MSZcf32tN
iwPfXL38gSfLX9O/6IYXz1twfPMVjV77+YcyK8Z9PTa6/NwTl37x4+MnvfHKHZu3tBq7ots7H5ed
8f20/fsU1JlVq6Dd8Uc/03rYpm5fLzrhrqhgwvTWR1fY4/t3K1S7uM2i8mX7Lxw7fWDVO3qt7PPW
5acM33Dw242GNRz9eLuZO19dNffJ+Kv2eOu6z8rXfaDdAU1O2dRz3bKzd3n2k8NemF45u2Hl5198
eOfy/TpeMrdyhxvqV6l4+R/jz/x978uvu7vcE8NOe/+t2QsKpndf+fQ597zX/a4D5vwxt34ZW7b6
uqXvdr1/bJPTN96+dsM1H664ad/TpyRH7ltv/YMLtuz2wBcnXD+t16hTB4ya2fij4+o8Va1Ct9m7
P9Ojm41af17vvRfG3tj/pom7XbugwdeXfnPicV9tXvrJjJlfnvvdq9+Nf/mmI3euowq/+KNGvZG/
rxlz5pb16w7ZddWqkWW+Ltv49dtOPar11X1u3nJt3yP7t5vU4NR9+r0z8uiPex/09r4Vb1s297dZ
Lc6K3RePTO+QLOg10U05+47Bp198sX324d2en9h51GMHv1Dx7ovGrBq69LTxF/TbaePQub3eGXT3
4Khh5+FTkvtnvPj8KZV3bb9rdtatdnqttn07PTKuY7OJB1U4/o67Pvx6n5p1qu+5ZvOtG3Z+buod
Oy/+8c6xr6945YRV8/ZdOrdZ1Pn2h07YrX3reUW9j9rziNu+3LViu8873Fbzh5+/mzS+4OvCdiPW
T3j7sn0Hzbj1r7TRZ/tPP+S41ve5nvX6Xd1h1BdNLhk+7sRuEz9p1njtrCX3fjjl9FzZGrfVmbxw
ft1n6z4/pc/w609XB16z28SihYvemtasper70bh7Hr1s3jMfv9Fw973nvf/4D4dcXunnPrUv7Fl5
9+XXDrjg+Q0f/d59VfOrOv31y+9LP6uxx9kbl3046+ENfRrN++Wb80cu7Wg3Zr/2y7pWnHhT4Xs3
1B2y8swqfSd3uvb565p2bjbvpEcf7TfppjfXTz3/lItnLKn9e5kDrhzUZLd1g9Y/9uKLR425YXSF
O1ct+Loot/fcn979+OaC8XOu+eGdAV/XWbNs/hOnHNLu61tnzB9ab8HcS7M5T3+38q4RlZ76+sFl
C9TkuZ/u9de3zxQ9u6Rfnct+uvfjc6tdc92unavpihV3+2jQsJ97fL756Zkb95m4esiMcy5qcflO
k9ZV+PDM97I/qpz33QdfP3LB5t4PvFCmwYwTdjrjvFcHXvBq23u+uqftA5PeW3PRwviome+f+Ojt
J6dr5p05+Kx1Ha/o99hu64+4q1Krr3bf8NbPzfb7YVCzv0577u0Fl332w1Rbt/LJhzbd76dy657c
4/cfj7558sPHvPD48u9XzB03q8L601f2OfDBY5rcW//Bmy76bXTbMk+3baJPq912fIvb9351eNvv
a73/StmKXxzzbO33Kxe89MF36pLH7/jms5f6Vhv17ZLfrukx6Zlz37ymxUXPRYVvLDgj+2zYziv7
fTS22/w7nh/f9Kh0j8UX6kMf6XX1pY23jMgeqXTUd7/s/uWaA8tf1OGuE4cMHXLBE0/99ktS0OCZ
SZsvrXXTwIq/vHb62oduWly7Q7Xvrh++y36thtW+67CPFk+74o6+1981/skvyrxU/5Cn66xe32jm
3beu2Xfxgjtq73746Xv9cUn1g99r2b3w4HjhqPSY9/Zo+dZzJ9T/qeugU2Z8sdsBuevbjjioy/yO
HW2nBq+PGVnjwFYHHlnml1+b1xy+151Hfl525LtPv1fn0FePunbD23+YThd2XjOy5Z1fTj7w3NEn
nrRp8JJmL7/01q8nvVR+/Zq2vU955uPFVWa23Hfqvjetn9D26YYn3nj8HhNeHTHpsy4rOw6pvveG
BT81eezZo76/94pdu1y2z5MvLXz4zevvuL7MiBF73rHzpr+av96nWc2KR0x9Y+/R/leHXfX6ogrD
1jY46Py5n376ebOnL53yxLG3ly2762kNT002Hl9uyKPnHn7AqS9d/8GhLY5vHe12x4tnr1pYZszB
fc6+u9JPg67Yqeujh1Q769SLjjj2te/cga8ftfNzf92+pdNOG3/s2+3yuu7a7rknyhwUXbHTPdNe
u/+4Bs9t+eyz3U6aO2fLaeaND6/u9dvtm1+7b8JNze9s2uScyn/MaFnvxdXdh646dPGSMR+nr8yr
8+y96e4Hn/p00fWr731n2qBnH/1uUs2bntl087XzXnvzptXx/EPXXvj079dNf6HH+Dq3PHfP4CmT
/+o2cWHTN6q8X6dzlSbvX/LIzLM/OOrKPY8b/MPbB9auffva1/q803/U2wXxt1e9W23wrtdfYt6a
u3HcDTPfmLqhxvNN9aUdBld8tcYZlx781V2j9u9z7n0Pvtf4wsHzNqv2u0w6qXynTz46+oOWXZea
vvMuntXh04sq317rxv2vu+O5cctfm3DOEyObfrbyjIfKr3smW1h9ZdW0Xt/3rvny9fKn996t4aW1
bv18fM0jDnmz1X4t1je+edzNgz479961h2/Yvej8t2+MLl94Q9nLjm154G77TSw84b5dZs54bcPb
vavXHH76ZdFTZ5/05vHVm53T7fcB1c6fdUal+WP7Hjmm58Kjbnhzz1GDXz/mq5PezR5YOm/OBQ/t
1POez/e7evLsRTN+rTWp6QK7536v3nzGD9kh47qd8ErbN9ufvKbXvkMndHpm97dOv6p5n3Nn7N1p
+h+X9Wz/4Tn9r3/s2ZFzet1d+/Cajz6y+NDdL531VcEPJ3b7sNmw6+rOPPa8Y5o+Uj49/ekTpw+t
16fepTe0bj+he+EDh/do4/Z74Y3T3/u481lbKpbd+NZO8/a9d9OjfZ577IanFv10UI86l555kn7l
6DYj797NvZz9PrxBl0aH/TzwyMPi925ePLf58nturLP5st13fqdW/9cnqOqTyugyra9vWnT5FcfX
P/nMReddebBS4zp0r3zOXZuH12p95fn7PXzExBdajTTHfHDzsqPb/LLqxRteWXZOo0O7Nxuy7JJr
z3m2z+1p71mt9m5Vp+Kqup2r3/LcWbd1f6BhOnhCi8JXL3qzf9dT2ua++O2Daved8fryMptHnHf7
O++90vG4b3sNjpuMvvWdLqt++alv4dSn993v58dPqbNi0rrnWz0xddwt2dTr3n5y0C1dt1x06HcX
Hnn8GZ17Dh7/Q1GHdefsdufXfWY/3LZF3WUnXL3usbdGfj3qxbF7zV69sdlPJ7+55ebfRn0xqsID
iz7544L35t2/78Rj7klvOvvj31a8sLz1w00O/Xq/IVsWHD1+7dSdr7qr86RLJpw0YG6t9P2lLxw7
u039Ny9oM+fVSu8srHZJ/MjTX807sOz3WdWhL7d8qvL5z/9e2PX6j4e+Xv+3W9d80G36Pp2/PP+z
WX8dfJ3uWmGfO555Rk9c92SXZw6v9v767y78/JIBzY/4rGnXW25bu2nXi49uOa9ustceVRZual14
66Fvt/+o78Rv7qpxUd2f2zz9as3VnWq+d0qH2Wv3W3LpZ+0vXHf1+Ir7Vix3+177vdek+wlX7vJt
1et+/KDX6s0z3pratN29Y3qdtNtir4xOPXtkuak/vzNsyYvvtz5szIsvl710Xp1Zjx+WXj3txV0v
XlPQ5fdDGl36Z/Ne0zr0GDP8lcJ53V/ocmL1pQ++c2DPim2W3/XGtHbH39d67NIjj5k6ff/pqx8s
r9ccO3lQ+Sm2do8P3vtxYfVBZ/Q65uTayzu+tbjZI0/+fPRX0944bFGjX1+54bFb1lVY2vfea899
cP3SloNv6XbdgXMemnlan6vHDJj84NunnVv7iQWTxvTPDvvuuZnjbzp51dv1xw7Ys83jn/Xtt+r9
7vtfufzSU//86pwm17zqWtY5vuU73dZ/+sWz3fb6tnu5W+8dWeeuh2446vUjl17WseJr7V985uBO
b01f1uSw71YNafvQW32b7dFq9VHVpk6evMK5T+4d0/3S2X/8WrVrvz+bjZi19Li9951w8B1TGt1z
8kudr3ymwrzeQx+Kv7jopwpz7hs+sH6ZTedOn/7d0jPPn/Cpu+We5Y+5blMPmXp3tTm7r6g4pPGv
7bd89tDcX75/aoP7r7Wi/7///b/wX2G93v269OwxuN7/xntE/j/nLP/1/237L3+Obays9v9L/O/j
OE7UTgX2f+MzFf93weAhXQYVFOw0aMCAIf/quu39/f/Q/4rXv8sFQ3rV7X5Bt/OGFw4e2vM/eg8s
cJKY//n6x9r5ld9m/bVzfv2j/+hT/C/++//5+jf0i11wYb++/Qc3qtlryJCB9evVGzZsWOEwXThg
UM96yi9QPX9FzYKhvXsMazLgwkY1o4KowDhdmGSmQLuoZsGw3t2H9GpUM/yuZkGvHr179hrSqCb+
eOyeDQd2GdKrYMigLv0HnztgUL9GNflj3y5DehytdGEWZwU6VoUu1cfULDi3d9++jWoO6tn1aG3r
8H/hl3UHXdC3R6Oa/Qf0v6jHoAE1C7o3qtmyQEVpYZQmBcoWmkwV5Aq0/8IoSvO/MHFSGDtVEGf+
623J0N/NJP7y/C9soYtc8Yej4u+N/DWZLowTXYB3lsuiks9H+W8OF4XbbvNYHWvW+5eTEKdxoXP+
of23mOIXlllQxtaJVVbHJf9qHkxWGBnDx3Wxf6MMz5VlBUlWmGZpgbaFOvOvrwqVs37F/N0yf2ls
ChOrC0xUqKwtqGsL4ywp0KbQuoK4UPk3jV2h0rjSFSYx1jx/m+IftvtqDvNj/KvFhSbO/vYCa8y0
wpPrxOCR3dZjVxjruEBnhcqvhvIvU6B1oUqxMnUjf0Xm71uojcYoVf4S4+ch9i+HP8Wpfyl8Z+q/
xS865wYvprDYNi6MtOWM+h9Nxt8p/9Z+HgrjVGOgY79DCv3U5QoSU5j5L/EbI4pVgfM39x9WfoRF
8LOXKjxKGsW4VlZDJ4U2dQXWFVqVYRESFRcY/4Q29fuyMOWzGXyTwfvGKT5h/DeEly89NR0LWhZY
f3HkL+aT+8+GuSqM/avrtDBLMMA34FFiW+D3vsFNlH8j/9CFmd+DfuP6uYzjwsw/jfWTkYat5M9W
oU5jzKHxr+8PuvUT6i+3Gc6F///aTzLeL/Zz4mfGP21mDa/HCc/8a/L9otSUbEHrT4jitc4VJIqL
59fQ+u2WeNGgFW5h/bv7aUv8eyWY1MT4SfXrkzls4UiXfvHtbUk/LWnqD5uf2nSbo5bUiTNbx2X/
ckda3gsbI+LMR/5BVEFdBeFgMFmx34fGSxL/gljc1HJO/Gr5Kc8ivwy65EuKf9juU9vC1L+28uvo
z9PfPkcJVsFBHkTGYd79DvDnIowtpFeCGTYplsjbXphgo3Gp8tsX1/gt6A9IbL14MHg/69c/9aeL
4iXBlbH/U4YFw5at6xfIeYkYF3KOvBjxH/UqnRvJRH7HFyq/rv7vRkGm+i2Bk4p59T9mKX70L5vg
NIrY8js4zQpwkjGjfkNBVHv14XhqLfaC8Qvr5zzzH/J7PEq4b/zL+X2jcQod3jH1e8zgvMZ4/9hx
/7gI1zrsQD/29/UXubDV/L7ya+QPdeS/Hl/AKUxSf54d/lFK4dc4PmFCS083zqbf4dpPZ/5seuGT
+hmXOcCfkgI8Cs6n3yVeKyVpOHL+lwp73R+yxEsN5aWG324xZFgCGZAqJ9+n/Tf5PW28GPInMfKT
ZLBX/Jn359xPiJ8Xl+BL/TEzGVcbIsv/A+kJAebPZ/415JVzkF2ZP6/+I6nItUhmGG9hIav8uvin
4x7398n82/pHcdA5snZeg3gZU+rtt6sz/MthH3ltaNW2R/Tf0YYxBKzjVqrrBYvOizCv4YzXbUEb
ekGCTV8sigw0FacQmtwvXeKfWLSh30LKb+lidWj9HvC7p64c/eLbFf+w3TeM/PFTVIre5P37StFv
BS9vi5Wi3wVRiV6ATPYbX1QG7CurSvSJl83YWdQ2/gH8U+i8IsKv0hIt5c9vpnVeh/mN6FReLfj3
zDKTV31+s+okKEX/cxpzKhzPLJbAz73C1xckEW0tOc3YaF6XFithHhWb19D+UCWuWHt7hZkkJard
Sya/54PWx9G1JTqx1Mzg3PkbxHjhcO68kPFbP9bc+orbISgUf/KSbCtt44VgsSry10dewomWwiNC
Gef3DeSdV7N+v8eGJzKGgvO/9FpdWz5dGHGPqTTNj72YSf3+EfGZ4DFUsRL1JxAmphe+Gf4ITZxX
vQkWwxSrZT+tOIZhbfyZV2lemfv7WD9lxXo+KzQmbwJg3sK0lJqj7e1dhffnJsCM/RNjVWQ9RZHf
l5D0fgkyL4b9FMRRUlDXccN4yxG3KUwomTO/y/xGgW3hZ8JLZuN3j5dOfrf5b7PePnOuUN7ST5wp
SP3yxCW3Kv5h+6/nHyKGsvKqwP6Ds+k1kvK3h8SArvNmQeofOIy9JPd+bQHsfW8k+EMS+Vd0XrEp
Rf3pDBWKtxZwoHBMMxytKKIB5ajPIHVggKU0unAIOQUZBFSh8QcM80F97NdY4Xz7m0JLe2vfbxsq
3JRKwW8fv7MTbeRQxX6iMczgQ/hNWNcPvFpN/WGCFej3Kr7UT6zBxqH6hxjLsCipfyI/iqCGvaWX
Gbkyy2gWQqeFr/GGQ+r/6uD3aZh/lhLVb3ftXxI6FZpF0Wb0EwMbDzawv6WftMRvEpoHkXdb/BfC
rPZHNPVHLExw6emHAPC71AsUgznAhy1dBm8DRmLywuzxuyjlc+NKZ6lCczhtzs++34axfwg/iRrn
KqPd4Bcj9u/vt1zCa8Pje/2ovOnknyz1ggISwW/P1H+P39UQgwrXpv4sO2oN5e8aRjAi/GP7qfKL
4IWGCdZI7BKsqp8jGMf+OVK6IP6UJ3Bh/J6OlEwJjrjfbFgBHKdEdBeu3XoCtrv9sSL+FWL/KnGW
/u3tH0e0ZWjFURTDGojoUIhBkkJybT0ogrvtbRD/G/8jJTK8zdiPir9se0/tJ0p7LYf9orP/QSKp
2NVJ4n/11Bm0VUzj2sSQvtjKWqxtiBu/LjDe83/3t7MOQ+9JJKIBEn4cNpSXX15rQXnF4vJ4Berd
oNiLaepV4/e/N1W9qaBp00HGQej7PQzvUWF6UmoJWnUZNkDkt5DfSX7LwGiM/XX+C2DvZv5TXjLC
3qU77x8ng5GT5Aeap9YPIDsyf6zChfBKvKpC7MVa3i3CLET8QdyVJKEij6BKFH0d/0XQhN7h8puJ
4Ra8B/xAv37QI15N2YxKC3LAqfwZV3xz7z74i6nMEigs5+0O/83O0VjFX+HvcepduNxrUu8xUd2E
P2cxhVL+j17YZ/mLIb/8//m7+dPlBYzTCR9fYwqxhAiLePGnZLYgPyL8RlbEH1MN69UvJrxmLxEg
A2MNKSMWe0YLIYZx4V8r9k8CRwCKQuPOmaL7E3vXKqMJ4c+Pn28v9P2x9CIPF8aya2CHb7Pntm8U
G76YF0Ba/ROtG8NO9ze0huoEa2ypEWGo+0Xzr4VQkbenrILhBtXsp7YIuxu2f0bzsIjxJQaD8A2a
ZqWhjel9DK+RKIQctkrp+233/RDOwOb2k+anr/QLWn+IjakjAmnAwC7deg8Z3qgmNsa/0sQJToCX
wF7F2HBKocf8LxLEghAzsMV/x5lKcPb8aUohiuAF48+wdvDxuhBXWvSm9+NhuEOQRV4QIPwAFeF3
mha9p2wK9YnD4L/FG4+wlh12jZ8dFUuABTOIyYUoiRkEwpwpS41t/SbFEA8DbUMlHfu1irypgKXD
d2awGPjMaaa3eeHtykwva/2+94fw74ddvViBxaLgYzhRf1CnYawyiYXCQnGQGf6cwfQRBxymNRSZ
ogsLa81fGsHOhqaDZRNnkE9i6VBQQEdKEE/hpDpofHwywiiBYqYU9rYIzFJZXiyGH/hLoQkp6GK/
TrTCRQzFWhwT6FAtK6E19wFEMdR1xHOvaIFCKMMOoCsg20Y7egZcKb8ElhFhrLZLKSgtlXwW4du8
rHDwjhSFqBf3SSyuE+R4jPgb/4zYH5xDB6cjYaiMEi3T8tUuxt/9vSy9sBjyyM8dXHQIfGzMtJDG
F4b+tTLYgrZ45L8yom5wONHw35MQB6ZkSfA9/gBkDAv4d8DGdH4JrGacJUdNrSksjKUGgbno/zEJ
rdXUMUCoaLLDSEEs0b+kFxIIP2AqoEgUbC6Hf4JnAkPKQFX6ly9I/UzDssW7pHlRg12UJIy9a3o4
iLRiOTDPJS6Ot3EoneEbIVjlHx9nXiJPMeM68Im9WuD0Y/4NbbuE+iqGXeIPH0IG0FZeyflX1xLd
giWYMDZCo9drFP9Z/+SwBRjn9s/jT6SiRbjVL9K0ZEQNXDzSlDm5rX/h4OTkh7JAWw2zLP8kiX9S
v7iwSTE0XmVlXjXApIeKwP6IYPKJ4vUnEUadn3wDTVQ8jmmTUvfhi5SiqQ7VhRiun11/EnFyvFEh
wT8YMTCVEzrYOHypzLt/FuyB2ME7lit4HP3ZhZvPV5F/XcLN7CcmC0c/wa6Ht4AAp38mg5OTwpFO
thIbXqb4o0WxkuFO3spILSIGEJIOb6+UowzSFo+E2clcXihlEhnIj0oJMLgJODf+tn4BcCJgSUaJ
jCy0uC72rzVzQAqhACvRUcgL/2uDCfHXJgwGOgouv6st1i1m3DM/tgy7wDJG2M8Vqqx4kDK6yqBJ
hBXys4PgAkxJGNMRjBKGs1K4e8G4oadHkRbHjHVCt0GQ4tCkSf5Ib2VXJv7cago5qpNEVhcRBYnT
QoLG/lsy+iFQc1bTTIWl5ncbckMIlNGHgnnlN0bKveboASE4YCNENi2EpJ9C/1T+2fHtiTjYcHeN
yYqlu+GreBOHDhxMVIXdYJGakBAX7PEEMYEkpeGbt84zSUZhiJeHyMb8p8WmFmxvOHow0Dlv/oRE
iORAEFod9jteEbeHP128X/3DYVfBuFN+Lrbe8P7sYGVsmPoU7wqB5K0qY8TgxCp7aZOmXH2HOdlq
VTDORPwrHDIvcGhFRzilWTBqteKucLiFH1o/C5lEHymgvET1j2pM3gbmL4LRXzKkYZsfbm0yh1/E
1pYMER+Ii8VfhoChCDSEchnajmDWwNdFzsVPLQSctZxKb97YVHwMJdIIwbqMosVpLSdq67O2XbvQ
q5NMUlb+7v/AtxNXBTERbjpvlcG59lod+9SJhSLT6yVVws0fBW1bMoTmRhbTb0aqCwyioEVoEWrG
S2MKApwlmHlaMSyfOipIl2z3TZVsay9Jo+TvB57o33thqB0VNSV7GPol9baMXyq6RMxXaKQAMzGy
vAjFI0Jr+5FRRh6fuRbLyEVKu0kxRAtrIUIm0dI+9iIhwTzGyGCkOgSZnd/IEGkGFlIKoScnD6Hm
jPnzJAgi5AgR8MeW8qpCMUQtgYPIwu2A4JMcpaUMySQHiS3r15B5UOgDSCMGw72Q9TMP2zFmJBhC
R9HpMwj7wuCzFFXGiseRiM2dMieKYBnkO0JaTvIWQR77XeyHdBlTHg0/iuRBTczwWsYnhaHoV4Jx
qbT4WkWJFL5GMY6bQ+QXL4Ugb0a7w1L6IuhhkFvAHIrxoTNGmvwdHYPLjABSWcMAQpAnsiHk5+/t
XywjBIBLxCApoluKKQxRRd5G0NRByHKEh8QvmfRPE/m0DSl3poT9o2saqQighUstQ4r+49bQbNDE
DhgCQ7A16F/DK0lpuuDvmUThEBmBVQoxLJF//zfklujYMLlneSFkDlQN4Bt+9hNGsoA7oSz0A5NI
pgwJt7DfNcVm8WCrg7F9KIaShBF8rvgfuNkw8JBZx94VIaIoG7D7vTENFEJdRPIUN4yfE7/DmMGD
9oocM6qEaMT0G+hkaEh4yizjYvFkI5FNER4VWplroSSlE8UlABV/DCwtAZridWEeMNgIUb3Vk/47
CJUIokAzVvoPhBNCQAmjugiBJd4nsVTeiPwVSDzKMbrlzUGKhoxqSDFNDbMGxpuY/ErUm5+asOdg
74mYh7CB+VHIzeVVVkgQi48DPAezx5i5DDGthBrc795sq2yWobeuaNUzkhdyW5DlNqT75QRlMbFC
3oGEZ+KXV3v5BXdFKeaI5FolwWj5FnhHlKxyrr2lQl+HohIWbfGbqYwPLC5RTpROfj4g8lQqClRL
UgjBfScixRtNDHMTYoIdYnnqkL3yR0U8pSLmQ5h7trEEkC1XCKKdqXKDAfFddKETHlVu0whLFSUh
rWXyKV4YYxCuSOcXMT3BPJSTALVET/wwM4JFsfkcVcadhaRlJoLOKGxRq/g3pGSZGfc/Z373ZwxG
ERgTW+aDjECYYtEj3o+g7EyKs5W5/Ef9xrEJNR8jiJr2C4IAmnkQZ03JgyLsExFzYGI6zAjwIssi
EjqijxfmKZy8MIWQ394B9SMlp9IwisbgDP+apDJMXLFjyrGhw+qvomaQlUMMwDBjbVMRvcwpIp2P
aIHiRzVzjCWYAf9iGVUtZhf6jzouddRC2M/Qugn3gNe7mmmEiIEAxJ3ocHIcthz0h2ECJKJ3yVER
9qdT1BZaB6GElYEShxhyBGsgFhVzY0NvwZWLkpJdjzE8NNF4UE1pRt1O+5OjIpwexnu9PkZOAHgS
TJyMeQzp0TJIDdUb5/+GCXJqqyshGm3+izP66eH5rERuOWNMEYlTxEw5ZRXsFlhQgoqTgEaOIcLi
+IaRKLasCmwetdUSwfzLr18uSMOwtjjKLr/wioC8YqAMlisNewaCgHsNplxxHh5bDZ5UIvoAEUYv
v7h/icVgYjdsX1wXwj+aaUUHCxUQFE1RKKYaYY2UiMgNAvjInAxVe0y5xfy5plMAMWnyR6l4gKRm
kJl4u4wXRlmxWioe4DgWD7QrdSGwiFEeUBfhMIsRyh/hZPMH2EgRE5BK/ibyINwdgIM0PFdecMgb
SDQ7/7MlgAGvidCJLp4BCh5OTcaoHn9MGWfLUUyrINEUg8JBKm6l64jK8yc5DjfEnjGpCuGpsGUk
IoZTXPwiIXcWE4Wjmc4Nsi1sJdy8QCB5FHsw1Yr/BDuteIBZKyoZYt8U5b9SJjdXMox5O95bVkCe
SjFQWpTf1vm10kSIhGHxADZKqUEu/6Ky4OHUYKvj1Kgs2wqPS5wYZBbAQtYV76BwDGWA4HwKg0i2
Gj6WiQyPBLSoGZhF/DKcZRkUibURYzIE1YoYTgCDhIi+HIdgcISTwghIlqo8wiwvSRimhuZQWx0x
JF21ZNx4kg2uCaNEBKph4EqcCnE8IeuDmRBOrheRSezCPRhmMiZ/fy9qlZxxPB3C7S7Na6wi5tvl
nrFov4ix1TBGglw0WqSLZToHJepAJoRBl1g0ZSrIFixf0JTBBAkyoghmSMx4bJAMwSyBaBBQcSoS
BesQbJSwXkUCgkxKVlcLjirsg6K8+stvEuJlVH4H+RFmM6/ckWpLSnaeBvYty+9guHOxKt7oQecW
mwmCg8ofoKChw9kqHsm5Kx7G6daXRvK1/BpMtJJreZuIoWhieAXHYmigKVUcFM9tNVau+Nm3GWCx
i/IvKoIkl58FP4x0foJE4snkZeL2+YGh8oMwCtMu4i9YFYgkW1lO6/JijzYF7M6UPrXWBIimzAMG
k0LEICFGGthdgSMkDF6KaRq2t6CRA+YYPqwVzz/CvvCvxC2Dl5CooAQfaX8qhhQik7/Z1nJ1u/6L
BbQ1YTo3s38f1iAxEn9HObfwsbUg1Jiggz8PgcWAXyEdcQv0nTegMtjicN1j6shENFbQirBQ4JJo
vJ+1UIbOwCcDqDOiLQApBVcw4vZ2IfJkGMWg48DQnzdTHbUeU5NGfJaIGtDSCRI5j0Pil58IInHT
8SHaGH5+IDX5kPT5NY6RP9xiVQEaR/kBSAJ8GqZvxAuy8EQiQVk6RT3kv0RBk0N/iMuKTQwllyFk
HzF8Y4i7R+ja/yOgMl6ILKvXnppBGITcaXshGh3jL5YSWclhM4xOEiALNK3jz/QBiLPOCf4YmwU2
P9Ksfk7xrvnvQ7o33NdyVpVNwrM7iZtmjCfJH4ry7++I2smVHmIQvhD43ig/4Kcsne0Qek2JV/HD
yOanNyEQElEvx90giDDHRE1CsAhMa+4UCddKdp12by6/fvKaMBgzgEu0GIL++BRvXc2Ys8wi5CCP
pBaZA8c7vw4ZQ2UyklSo/Cw7TZYE+466GQMJX8gXO8bw80uVL0OQv2DXyqpJ8sKE+DJEgKxgwhUz
TCb6Y+/S4sU0DNFZehiaAfowGUT0A9kteQVVvJJSioBlCGdYppKBEST7ZP5wILQOX7z1Wd8uXArB
g0jSkLH9+4l0f/jw0sxfx4z6+8MD+CgxQxInAgwtLg53+KWNbYhqJEQPSRQDWW9XHFZImd+R8EPG
HC1NY2SfIpEDyLlFYrYUBIMh4QMUx1Uc3RqJXCFzpOGr0NyE+07Rlw+NotgFZi+jhi4IdRwixnMy
ynFIAMJsYwFfGNl5RKJa7hYU2RRRAGRYcokQQwZkMkU4sWkc0CY48izcigXcERO1ZwnWQSDG5CNr
4fskmJHL3zmRV5BHlAEfXcIcRfmXyn8KaAAAkSWwCfCfCrGSUgMe9JTnVyJdDKya8CQQAjzMSjC3
gEMW560dt7gtZGrFHxUcWeYmHH1IGwKncEQz7M4QXEh5mjKBGiCLlJ83mmlWZjjObyRMPV2MtFgP
I3oIjCWHUN42FCXIFhKwMBWMDYOUIAZZrpQQBfkZRzjjGZZgHrAK+Z8h/EwohXFS55BwmlLKcDxy
wgWUd6FF7yC1kZkIs0aLQqorQiwqZiJSwk+Ic5qwkjxV+bgqDrpJw2zioDOLoOSwhMO3vWOO5LFi
7YiKS9feZLaO1zZ1XPSvAc8oc3J5tQW5CmicAXQb5xg5ZPhVMKb9BNJIo66JUupyCaQX8f4QUDgl
hmEY7PQE9ppEMBCrczEhleGO23sz5De9LWCQOtV//81ihLWgAvIhMSAGACi2AdCDKhzgRxBM0dsO
i+gY+TdySB7ijTPmaQEMTKUGIWLa1WSMJqGkKEZsVX6V0CCKk1DPlCE3QPswyQhS8ZtFE16YWEjJ
jHjslLoASS9CJVWswgCQR0gNSefmJP2N9BJmhoZjJO6o2JGSwwe6m5gvILPg9utwyBAmlXoczfqB
UtP07y4KKphKx9pjHdfxbnmd4gqw/+mqYP5svmwqJ9vWBUmOLBMhp7T0lCb4UIm/Du2i5SUSGvHI
/llvMwoCAbasi0IcLr9yAMOYkpUDyqL0wkWAwsnCxQyqhJUTMVi8cvAp0vzKIX6fX7cCooMyYhJd
3uiFXiv1ltt1AIzUsaAkqjRC2KV1YmfrOPUvZxRRRsXqzLTU+cqV/OhnNpHDzOQTPP+Mj4+MOXQe
rwJONbX5wAyg/1qyxcxSpDGrHLRmViuN8/WtsBNLP8N295BmksdAo/z9fA19YsCeExfCH0jihzHT
u4JVD64rHy5lIgGYEQN4l9/ndaXCyhoBrUhFtg5oBc16VLixCu4pdAqlA+O3QMEjHU4YBA6ZBGRd
wnwED2JMT9WKdyjB9hyQ9wg048Y80gi6ozZTHpW4eCgapiSArjSEU7NUM2bEPhXFrJkAZDjaBQ1I
ZJmV5AJMTiM4WL+hCHPQaR4tFsmU0UFPgR4CRB/yI4YZEgkGBOIEFbgRzXF5mBR2SSTYEEbiHYYo
DMcQJT9hWCTxDLvVAinmRPMLpAgeyo+2XktCnVCkzzCc7LhUfvZrhqhWQogYsMqEOfqFURKxD7Ud
UKaILCQIJblMM0WrsS1T4qqlRtpKGEwywYCFS1DG+d+5hAZrEfFEOAsoJxTAtBZ9CGc9SWlU038W
lRIzRMElF4yaFoQAoPTYEMxGsZ6PwXyUXvk3AOo3Fewswn7ibyL45P/ApCqOE4U9oQ4o/uPmYCYR
Fh8LpCJDlB/naavp236dH3xhDUSwd/H+gXqNLJEUAJAz6ZhYQaCgwITlYzGTgZZRcG1YgZwr+VHy
AkgQiUeM7FEcsKfIzxFW4yyDjjiiKC6Fa6yZ10MSk9BnZVmQQei8KY4+MvGSzxGloWTFOhZmOcY0
UnigOPiIM9C6kXiDJGR52hmMkBSbmHyw0BAptJaYWEgxSaQnwT1ygvEFmN8IANaKzW1oo+WkroCa
mhkelDMTecjA+zYzuv0FBPjP/M8W8N9TxUQgGxgmltC0TNyrujH9UpNHcvl1SkOMHuCQWHRM8VpJ
3D2slT98rnipQlK6ZKkiKUUJSyULKUsVonElS6WklE6WKhIxJksVpQRzlSwVrJqSlYp4KIpXCqc4
3Wql/LsxjR+q6OggIKhRei62i0+HK5AQq5r9g0KkaOs0BfDTwe1SLHyNSn4oykfwJSJbBE9aKlnh
/haVfNH290rMZGKKCqp/gJDIIuZ201giHUjOIZCLOlGvCyzdAhRqM14HWegEbxnTYMuIZMc20YLu
TrnfteAoEc9BIkQbwksypiNgqyZ8ccioMBL0FspCwl9jxmE1lpBKN8rCoIiaxaYlQ8VYSH4ImDXy
9jpIJQ2akZi2jWL5LLLUEjehUaOdyDXuTYD6Kdn82wGAqyjnUPWUWGptKEji9FCMFQn5hD8rgEJT
M4EqApDMSJgAKBlQUG6EtII4+oi5eX8uMg4d8agoXxHPGNmWjFW3FuoHIYYgHJkEg+InpgeGby4A
PxmlgIcOg1NJ2V9MPGtK8RY7KUEgbFQxCUwJgCIim0nOWhM+G0kgT5QqxGEimH/Fv+Nr0rwRTglo
Gesj8B4lSPCG4wAnT6SsEHkvLRUTkcCJMsHgxYi64UAg8wV2AEmRwMpJlMRGYgIxBIStBJHDSGOi
yd+BvIjmiPi4mKXQcrVkQhL5q8u43+CkbjUMbDQlv0BEcJu/b/PXUpczlpm/d8TQcfGDoQRWvl3e
JKNFiJGm3clkTBLzS4srz8IMoayPs4fixJREHZjaEPgI65iyWMNRYGJdkDpzRH1ihBoiR5y06DBn
GBRmTULCqEwiAA1rWTuYMAFQxB3gGOzVLg1S1TCObbnQCBcRLAdj0hguN0wuqYGQWl4BQMGuTYi8
zWiHQh1CrwomAsnBFDEW6E5A6mO6vDLSjMzrvF5FtMwVX8tIlKVCzqjcYxXukWOFIkLG4Z6x1M5q
sgawCEFqcjLDIIdjVFeeNkejneQgrG1JqDnyI0uRZOhTF9FjJwYwvDcqHxnqRt1AmhL8mDANkkIl
mbAsOZZzYmRZZJ4Sv8pgQkoIryNgtYilUVx3WugAXyvg82BdeuWUUMYiC4JSQ+8poPDGSoGckq0l
0e+IiI2M6aIEvw17EBwHCU8H0iCM7qD6vfg8JJZcJOH0oMI4YY4RVk2iqaxiwWoXMZCEAy+nlpwA
MWskiAbNKFzDAQ/SFMnVFLe1Vk6Epj4kIw9zOQIit0ZStVLCgFqYiKlkQwyQ5UQGoUR2A+aWYe6L
75/pvAxDhEnyTFGG2wJ8Gwn0iNY8/AeC4plR8IIMEkOKl4wWiJZjCKeIOGZGU5FSFnSX5GlQWAfc
ptL5Ym74BMQv25BHTiXgnFJk4yykFOGoVYC20XQ7iYeOSpgJaFhlVFuocYzoFQLdBqwSDLNESk8s
vVhilJCsw0WSwkxZ0oLcKOtAhS9CSjVopgo+WKpcIkZGteYGK9baUOKOwIxgBuQoRggNy5hXjIVS
SjOKDGSKlgocgCUC65eRTD31G0KFMjJCUBHFMtSJQFGZVd76j4oHFjMqNAF0xYW4IBgvUhJnGJ1B
JluAICVmDZzPKM+kkdHOQXRWuKJQiBX+aOl0RsLJZhgjJtxGSAxgwDApoFm2JjRDYYqKkPyxAook
dAC1XLSPlIWwUXT1/eRmTlAxkCt+qHmxJdFRsDNYyhJxnXSM0w3EiY5IqBFMJiWFegy2J5F4RhED
Fak/yEBwSJ4xirg5ECpn5JZlS4rai561lagmImUqLY7rKmJAiS4Sk4L4PGPy+9k/dpSGfW9p9Qmg
WwqIsBVc8aFh3Wj+dJFJggBBeB1FZEsRUKwjkg8lDCYV7EpC0LyTasM0Lj6mhoW/RSBSgChAzp65
N9CPuLzhkZcAYnegdkyskJjgQ/gfCaEZmqFjCJeMlgfOfl7wiOFhBdomRkcRvMwki/OWRA4yzQZy
EC9zoaJVsSUA9W3VVmJWcS+K5ic7VCLkS4pMT6isTAmtAE2bM0HGF5EJieqAujxJied3zJKCK4jg
ViqRiDh2x2BDEZSDMkHJ56A38HIJU/vwcJjuRLbSsoQ3IcVNETQR5LtlwUaORd9JFpR/GglHFX+F
ECGqtqnzctB6FF7Q7qjZk0x9LMFtxUoXJtkQ0MiYWRC2GxaWZSQQCXEz8g0wBwYFjQx4TMOvSOqV
iELIJNMEcy9jsYgTcoKIWdT8KCPGwUkRPYGUzNawNEAsioiBm7y9EQWmDtgmzrHsF1lq2DFZJCkc
wpksA/MRPdYcDWw8MTRo3pguJOBWDCtF7V1UbDorvm9OYgk4jwRywJxTNGTykQXr6NomwaxG6FBL
wTh4d+Ikb+OAlIjppGDFJEL7ILZJ3vg0tC9gm6bFK4hrDUWdZWIOJArwDJKAy0joLUMWSf4PtXz5
vRYjzmoz2ZQYOBqqAZpRPE7JP+EYtJO9nR+JxVvEcRbBaNFx/rMIvooRUzJKaImnxGhmLN3JcRyn
qsTyLh66ra6Oiwtjw5eFc46hFYcD2IiYlD5EmKqAx0+Eh0Egd0lCgGawRzBXcHyBktMylVbK+IOf
BKvJxHnRVuwUQFuGRQrVXUko7qPnITYJFjgVlh4tBXw2kzrtVKgBLP4gpZtE8Vmqe2SOpbo478SJ
uCahUMJ8NJ0xEi1kJcYI4svYbEExIGWUCGWlIhwTk8+4lfD1IJiNU6mIm4iJEY6pgUIAB0cJRkug
H4zFWo+IVMsMVZNmVXrq91KJ542qZvj0mvVPTovrLSEFTL7AxrjwVhi4YIFkzBNhiwYTBJmuRAqm
8lB5oAWC3oeznhFPj8gReSNciYECDWFcsYUSS1Fy8RDmdd5+KbGXOGQhfRYG8IGLLwvREI4cQ2ao
DWVFFQ0nx0gpEmAwTxFDRvI8b9IE00ceNxeokMIwIjIUWYnIlrZu/o0IF6lJEB7X6d+PDksFnpJd
lhM8OfF4FoFFxP8QvbfQLUAGRDSUcpT9qJtDMRBct8gJ7lRJQDFCoILbisYApL0L1Wm82hCbCbo2
kmkEVWbzpekKPhTyMBlL62KSJoDDJZJCdUQZnQtMGagaR8YbdIk0bIBuTyTgr7YdAhoSM7sSfpHb
9hcY5ovwYwkZGGGQCacglqVPkYGklkM0C2wTihoS0TMUmUv9UUbYuIYWSSRYJAXeiCcAEBBTSgn9
YhYJwQ7FSyr2t0x+IvAFR2VFwjMn0i6TKK0gWDOJoUQ8E/KwEdMXpP6wBRKd1SaULSENArBuFFgy
kJJFICpNS2+KUoPtbkdNMhPIzG1JiP+tlCGK3sExoVhqIpIbEj78Atsc8KrioaELVXK5lSg4aHSg
CBAC1K54CH/RylB2O0Q8dJKiXcdIQcJiZpbGRVJLC/kvSioSclIb05/DcoK8B64xy+wjGgWwXumN
ZgBRkt8ChpQXpmQkoIYHh0ZGlSI0oJlIZHh1CCFZUV9ItlDMKkbpBIzsdwlQVLE456k/hsS/k+AQ
zkHGOhhG5slXohiuRIW1pktgJN9iKOeteA+a+QS4RcIHhnpSlFRJvo27JgsBBcc4pwEkDpk5VOyG
ZKZiiBbFTpmUf9AjS+loMadmSO4Q5QtbIxqpYSjCURiXYzpBziXhg0izgESSRZ0IpBLMrmmLAXtg
YfXgmMD2IzovIjUvPQXC9YVQBKl7DKFakIzIRDTxqJAHIuP+BweN4vdpoZmD4reBmxRV+AGOJaSC
EYWFkxLfiJtfLGFwM1I6OpKxsLxQibMVeFdZgamC8ZvFVsSuhLoYuM9o5mJIyINj+YJcjiOMo0Fu
oIgetkMEIiFBg8UDRfJ+StwosBXAP8MigyRO2OUQA4SyS02onENAEYnV1Mirk6yV9HOWdVoZ6dbA
kih0JiCesGHvpSJswRKbSOVpfmgZHyviL7R/s5DYLSJxB4AIpX6BKBsY5KxAajUJDRn2hCPsCAZO
EGAH3E4zTgaejxAlSZj9TTNCU8A3kNmtxEcp8YJQgksJ2DH0y+j7GEY9McRlLPJCtiMhRAEWpqRC
EuHf0AQKYxqkjsGQjINFzoYRjxwFA0tLArVtkCKgRHYiZWB8mJRIoxzpOhArthnzD6TmwRaPGQWX
jQVa6xDpSRmr8O9Lkgz426kqHgaBlwoQN1ciECOGnovFZRjmxakwYUsWVAnhNBKCILIALXzqWLeN
NGSW5TEcJUsFb4MAbalUBlUHWTGA/3BCe8vodCa0wOEXObJ2xUJimjIm4cSdRQAPQYmYPj7Uv2Ap
oGUN6dt04L9DLS0yZ1oYrCCVQcIS52cKtgv4mDPheEOsMv/tUcZcmAHfC6+WI4vKToYBUODAsA5d
25RqEnGWwFXghN4Fs89FSpg4hzz2U2joOiqCLDgbjjxTCcnVM8pyWMas5WatYSJo8iCMjHBKiaBC
8Chm0D5lzDDmyyG+xXQuGZtpzgSpGcRkwrAIgBWZ5H1ZcBAJ068Kri0LMRJ6uMXDlAAPxUAiTAdE
rPxDM5MIVlu5GcpVpGABLhQMYQS5A2dGJkFm4I5gCmd5O9OykIWEH0pI5JQwqmQk60HoK09bALg4
yQc0zwGNdMLYjXA2ciMwTB4T2416BSdgcTnKpY75dpOwidAUILlitqnfB4uc/N+/LOCX4lfsB7JT
OqlQc4wuiyNBEElIe0XkLOJuJ/WXhJMlXuCkgjsmiTH5FBKBQSuikg1RwIaaTiV0cpTAmUg+CuGO
qKEgpCWeLNw6jGlSBokWVEKTHzFOgKI5vAMxvsCYKUM8PdwWKGoqSKhnw4INcVqYUwx8JoBDZlIC
V0xbJ5JbU3eZULxiJUDBAiTwDANGLgHtREhrQ3CDp6+uGFgkLkJsKNKC40Q0RdHxRPRcJWwlQKwC
0CkpZX1+RRTzREK5JDFHiPX8yAgrWKnVg5ZIWMEYk9yQ6PJYyq8cK5G5KsjORMLX5FjqgZcFCo3A
7iykMilkEimCMfSJLOEMsaSwbSiag4XAiF/MygnSL0MCh1xRYSLFDrAHUql2YKlkJOQ6Wz3s9msP
IonbAoK2LU5UuTrh//7VXk/haWf4B8EggjqhGRMgqSiaoOxgq3jBAg4LRe0OtRTRVwfIkYWhoVYg
VDJkZHozkgfPKET4acbP6YkaRoAzydGBJE/C6JFwGsdCUBHHku+DsUuOPUWuRDALhCCmZZ0Jkmp5
7Qs2E7CjZaQ9QqI2EU65Um+63amNyDbEzGqq/j4JNIAGfubQ7IGBpuC1hHHG+rEsou+YCXs3+Nas
CuENABoVXQXsFHzSxVSUhmAr+N448SwVTATPBKMdTgXy2iD6iAiSsCJecNhppzGQHZh4IKUkfiKh
a0cjV6KU5AwSWiNFE1wOCnrfEBYIryNAtxzpa2LWoWimE+CKAb6M2geheoM5JWJM6i1TZq4AoKDd
46Q/Q0IbQRLC8AVgLUhsWr4vTYSCC75a5Ions9RUE94YE2eSSkWUmHtRIAQ3Egm3NIuJuceeEVtD
9iQz2ZGgbaQECwhBSy568IoLeSPjclESrLqYwsxJekeojE2gpQGrDfNl2P0Q+tS7WvKXhjVHqQkF
XBBMTrhkBXmSkYEAQQYxXyFei/jxWEDH4kzhsRC35m25QWKaB5YvjCBISGdBTiZi0GdcucTRzSX3
KY99TDFQega3e1jySTH41lnpw5KaOvzfvzws8JKNoHRgXKaiYMjGSMS+0N0TB0a+UnBIAN4sDTZQ
EwxqcJuGvW35IkLNT2c/QSQVEgh60solEUG+cLStyC/H+FFhLIKFAKEs1GXFolOZD46F7J9fJrht
UrVrYuBhY8dCQpMFjyTWEpzmfhWuKcegBYGRaShERwhKk2wTYhSul0klnWy3mZ7tL0YaSoNiFOP8
EwMoFZolZhKZXHNUR8QW0G6FYQFECUwZKZBIgmXEyjRDyIslTsQGlgkYHToTru8wyVKRHeY4ABxl
igHQzc8wtLArnmBHWHnJ/AbQooRZ4BcnqUCotnmJ7ZP+Z5IxAqDB/X3wnhPaoeBqE5OGbEUYu5jp
ndTwALuI2hHyJ6BYQAmGrGEeq0h+Q80QBGI7aMQj/NuaPKxZfotaYd4XozxifCOQzug8akZoRuDm
SlsKqWTLRI4zBIN6KspxK5QD7NXDY5iwLA+ZXRWCV+TUMHQU4bxLqht+MQtppOSXYQ741HBMND+S
CbETcHZgKXUCKBRnqIgeqd/t6BwnBrbcF2yD6Clg6DRjpSNmOxHYTVWo7WL5hIYwQJrcCeFLftZL
rQnjBaSdZ681fhioIm4b0LfxfpQkwvmP4F64K8sKoEddSgQGAnfwZiVOg3CL4/PHFCWZ8FYAgphI
eFAFBhyvdUF/apN8gAv8r3EI7BEaHCLMKCnysgNV8MhF+a2QWiGCTxh8p5bBTCvSRuXy66iEbkoi
AkpIgiXcY/IU7IbFNqgbVPltkga8H5wyGK8BKOEExW+sEMfAyQvVCpZuSBI668QsqEUXpCgJ6Kfi
Sd7uucPe5h6FdZz+bdWBdBblbybcURGLBCNhlRNXFJln4chgajmJgrKFE1ZXMaTFNkPMtbP6K5Ku
NJRpuEIJ2DSjb6IEqxo61yiEASQ4EAulKIIQCUEZwIwCHWGlzBQUXY5LUrTVOGHkDGkpPEHMaFIR
a0rQ2oYV7kWl33L7DRwCoRXypu7v00iShTBmGJCZYXq6ioDcJDhQWpca4m7F45i2t5V4EYExYJFB
yZewRCJAZ+kYSKmeluovMgmFDIdmeZ6U3kSs5oSvpAT1QFXBkl1kTmLhd62rGGVFRoQeq4C7FL8q
ImYe4dlYlQyk31EqRGg6VINmlHuwCVKWnpLuvvR8QIwgqBNz5XEkyXSmDd85omg2ErdMGbwnkwZQ
8/nvKx4iKlPEqBQNe2bPwhsYYsEAPGJJYyKJ24xsB4ICwBqDagK1Vo5lZ1nAXoHYC1GEWGqsAGWH
M03CTonTQCE6+q/INenQsQ8wLQCBUiVBc0eEnlDTs1+Mo8JhaAvCFtFnophgKeIUGGp5LrBjRJ1Q
J2DTECoLwKeSedu+aAB4SMLYNtb/3xIN7r8mGhgXFCxlHHjjLCW9NvZvi4YkFbaVhD7532+26ohk
Q7cDJUedDRGkFY14iFJhSR7kjDZbyShixxeThnI1IO3YhScjU4MQ5xIW7ASsKAI4iAVpzlBXSvnB
MUx8oJUuWJI+0MyI2Xy4HgQ4rPvjCoO8BoB72QkgKghx24h1XRE9RDljYlEV5Y9fxGi9yGg2DOPG
3nomKBNiIW11FDCybBnnBrj8onz/O81Dyu+2JHNUpYeaDro8hwo+DGPjinE2KWxA3JHnyr+XTdiY
KQ5cIZSdqDBn8CUNFbyxkE9ltHNIgIbcM/xH4L1QuhOzwNQw5gYkg5K2qIhmooxByBJTioRM6Me5
tlLCkZMeuNzwrEUSlYAN7gh3YXcRR7Bf0TYztd0tCzgK6f5Qhh3/kxgX+LcdT1RK25Tdo1x+zB6p
wrdaPCiuhg7jWLr/hA9G+W+UDihEDEVCr4GropKPR+Frw0XhjqWfZ7sTgMAEub+jf1QGxTo3NtRS
ElXGmnKkJLdjhVSVi0Y1LynahCauEdVWV6AhVF3kGxHBpSXVQfs2lmYn8jFHamk4jCQmjfK0yBGl
KDO4mdAQsf1dHCKKIWWQMnyu6EEYQ8Z69M2QLJswdxOnLshQfK3/LmhtJyhbS0uKFDF5snZIIWxf
TW8FRzkNc7L1/PAg28DMp/O0IiTH0OKKZrTKQJvLnD7UqMA/GJGHD2akqy65OeRM0fWJCwPxIwIl
ZMMUDh4aI6LEnRCvBrBzROfFKOkjELoaJsTl8gTxeAkGRlGfGlHpLFaiQs4kyYRUfRgJq6gtHhs2
FWSxCPc+xB0Y4eK0ZMrIzSn6KZUiStgnAmggETiT6zErMjJCgaChWDirKK5SUv9kQn6RiTVIz09B
5YWpLTXr2z0SmSCSkFVM1T+otIuFDiEL9AhawEmIaTKrgpCykmSzCriilPI2Jy1DRWvYoHoIybBC
7gcPD3ghGxqwOGnlg3EsufH8tYoIWhbPhhiemCVaAlVWgoWZJGoy4ViUYi0ijRMmZazgfghFJ/ec
poEr2Fnerm5I7SSF/FkJmbuS+FcabJOE7GKhNDpiHscKNw4IwyNSQeQEWYgMkCG4IjSJZrVQqfnc
vn8iHWUIn3V/3whJWHKYhjCI4sGQZHSOTGoIPSkGwLWVnrlCMcoYLGOEEcFnqtjAkIQUA+qJBLWh
n8iTF4VilVRETb5tTCTUjMJwEhPsrwsZUqcjQNu8SHgFkAgyypZ8KiWcMw28xoYUViVvtP0uWchP
O+pDk/2TdgjShpWbxGqi6J0NuHzLhATW0TJak5LeevuPFEp9kZ13f58CSzH0CcQE8xFSeQwaBEl1
MismXbFA5Wbzg5wUUjDYjUAaCyeEUcfRooGBHL4mJ60QSadAqmrHEmibEQ0EfJVhM1bJQsGsSVjI
npHHxqR5hg8CXhWUheOSAhAg3q5mXSohdxnputDz3QoyhEVKTsiGEmKD/UyxfN2wnxUoVKAnpZ9V
DnElmJyAbSEUlfJmyL5LiyadhabEAavLAwh9m0pOTknPQCdcTkowjgyVIfOlhEPBCXETbBFDqpVI
kMeJCU8QixvJboyWJFlQ+FbCasG8lx6VQlsWaKDRv1OYiK20ymYTG9KLSqNak2fJtCwplz5ERoij
EvpjVCc2z/mFOmey3gI4Ai4HCMPQZiIsuSAqVehaIH06XGgJ4fIXRjbfeJgdfmGmpSTGY6dKG5hk
2EtcAIXCu26kmUToCmQDhQ6JrEhQkAQWe5tn8xInMolDwRaUOpA5CAdkKRMuqAANLMXcFq6EiJeF
hEmeYTXQGCShYzvgUMTQ0rxAL6pUSRKJTB9MpWWURST1YDPjmBelipJKKUo5ZE4yYuws1V8KBld2
/DDEkjFeoKVvKahwA59NjqHYjNA3JSgzKx2amSoij5yOCvNXOqEGBb0H4t4pC7mAD0+FXJbsKFvd
XgtTS3i40KsdKGIpXrL0cMKL6IzZkzQskfTrZoknW5BlgUgHhZ/g5NH5cxK6QqeRHFRN4jMW14Q6
JxQHIqSMGIYhcMUFsjNLcAqLQMExCPc85XqhUgxlj85K81fanqzedGzBBMoDlUj1ps3LEYowsmAJ
NV5+KwmzAywvQ7kGMYDO3Ylk8fL89AjgJEbOhRwPbjFKPQArUAMRhX0Plw/AW0ePDwZK6L4ZhKkM
aK3AmAjjlMS8+UZnTFuEDvA5ojzYQt6QAoKh4DgU5SHrmEQBxRqF2lMw4cUMwltpCFhK4m+/80TC
wjMVsUPAP0loWcFsxHRHJMVSPBRCUKAv0FyO0jVl/oE4GFTUJSwFj/gQmqVNSkrxGcJgjhEOMmWv
/+qC0LJDGnAVBs7vSNE20ySuTiiJQOLnKKQi2oBAF9P4YLmW1DKxPyXBD5qlJrl8m0rpYgzbIxU6
XPLZOzoiokVT6ZWAvDkJBGMJLDmR1lFogZOI+CGPqDH5SSk1Ydun1jUElrJVl1P/ZIESAjpC58Uc
SRCz/NAKi4sMjGDBVd6lFNaDmKl32rcIgxLwEBGCY6kmBXqkpSiTOP2YfQesMH4HBlUyJCshWs2o
tSOm30PAIgrc/YocC3WFxglGEsssWLPp6BzpIIOhnaL8Q0ANk4UZT6eklgn1U+JTkE9CWAYYMLf5
9y01MdvvEBsTvaOhXf4BX4oO4Mx8OwYhgE+ESTtQ7ZceFVFE2MDAmB+Rw5JhdUSD8u1GhGQ7El4b
3unfacUDEnbN2iX3D94IhVo2MIYjBBawGYGPLRgipUesLcUZiiSyj1ANdwYwApmwkKehsphFHlvR
xMjdtvdaWgu9s0IG2Jn/wYTffoshoCMDkWvxj0hmYmFooDjhrsq3hAGWqIQQHqm2VEq6LBG6AXzD
S2HEAnkqFbTsZJzXqSQ4gzqKSvjoETtwgRuQmjhPQiI1CET/SB8fLYxNCasySFauA9MY0i+plF7R
oEilTagkFyMCuqQ1Q/51JA8tpT0RDrSYc/y3qGRGtr8OqBH090NK/R9EEaQzDPqL5ZmaGSGVsXQW
MFLeWvyejsEomzecYqlRNUmeGz4KBRExE1FRoNRFmTpiMopNGvKtHPKcq6ExQsD6M+pLC1caGrBa
I85CSAmdecJCwLtP2WAHLBAmIlA+uBy01JGOQKecmPYEifeEAxio60ianxGgBhqLLM6bd06FIiIq
neLFIHTDhmYiqbgYTO8z1BE+RH43QHpSWoAZw/Wwo+Isv9MSRZfJsGtweOriJcDjZsVLEvoK5Uel
lmv7eyNmhEOxOvyfnNE09I90jIXnBO5Bq1uH8jiX5Z2xJKWFBQ9G3Awt7ZwjAroRihK0nJXQeyIO
TuqKMykMWykt/QmFlNSSbzFVeScOypJFJCmBr6ipljJZ8LFHTMMEycYDFuflYcRjJW0AlFT+hYxa
wskO/lYcmLOdsELEwuVA2HqpIXZYnO+hRXtc+s2DpI09tJBh0Gw/Tpx7/ktMxloROfpwMrP8VsK+
Ioo4UgE9EudpoNNA3FRcB7PVivw7OwBUKv/THfBvmp2ZcLTkm/QwaijpP1IMJCbfaCnaeu5DsXSY
fHS8z0++gIXzk8+2jvnJl9BfmHxtS01+8TCcj5LJh40T+B/IzG3Z+Lz0c293opCFwjwh3f73w3nw
nTJpkBmLokaFvAxZRME8OCnDY+aDcTKlcCNmSBSJ3VgSoox9WO58K13XAm8IqueUsHpyL3LGMBGC
5NdZgL2T6jFhlVDolBdLgbgi6QskGESXN/PYe1IT9mkld5Gyg6Ql/iCSd0FD8TQMTULniPzTJA01
xHTJlUgTRsVXZkT/ycAK7EsYEHKsaoiFuDpB5CVltNY51oiBvEyH8gEiD7MCoTJLHV3I0Pw5hQsg
RDzidzhp5ys1y/kRC6Xzg5SQL16KKlZEBLy3RL+eZq64vuTMERLYROLmgGDAB3RsCS2LWmrBkXGB
XQF2O78yqdjXMQkYMOMZExSMmFoe4nw9O7wgFgCQlD6TtuXCN5NG0rMhkQ5dEX1HpoOlmzYcX7LI
g7eEsF3pIOSU9BXVQokYEw4noExgWRBSIj4tLDliSn7NEEO1iaRsqbvgnBdfm4rnBzkvE4Z4uTJ5
OKAShGKY3DCWsnSMSIdADp/8SCrtcxJ8iYtX1DBeJKx2Lt9aIhJKdjk8mpk2YPcZqtameB0KGckE
O10WywhJPyh/LghTRSWrE7axbDNoWJW/sNQy/ju2F3abApuF/vtZTcRRXb7HGKEYuHfdmHWGdSEp
hAsr464DU25oD5QTdsbQOgrHRNpFwoUv9aXbfQOvqJCvVEjTJP8gDg/HgeT1sfj1jDNDpknC2OUr
aeC+i9thM6m6ESyuZbONSLqEIRggMeX8xpfCPscQV11NTlZFIFFCaJnQQOTYZyQLo4SICMFyJwRB
yM95Xn/hPAIqBx41PVaZr0iHRgIlw1gideTel4awgZY/DqayxpXkHUPXBSWe+NZT8m8tAKuIEOL7
R3GhpLhdZxJAWIjfSUFayibeqRTY5BtEhd5SQt0d3EaJ5CoCBSTGmwuWifSAwOQ7G1qX5u+4/ZcT
Y0Wxo87fPx+Z9GRnsy0usnStjOkUog8Ptj9bvUXSHNYpQXnCGoe9REywY2rNRtISxTF2Jd0GWZVD
NJOhtozY7CbOq9VQSa3y4GJ2bU3ZFzsPNY54/2L8aizNXwJ8RHr0sKYgZUehLGSsoLSkkSekB0Ap
Ol9rHwtWt/ilSQVSPAmZdJbKD0pmBxooFo2gCMhiV0dS/rDfd1pcUaxoTNoAdlKhTY/0MUddWirB
W9Z9yhTmCkJGTQjGXb7xuAt9vJQccanuDZWwUvKPkoE4yaO7YZKEXuXSiJ1dhqLQRMQSjp/IrzVz
xoIFYqQVrwQ9qWgiCYFgycv+O4cM6SOUbm9j3P2bUs4UShM4aZlrmE9FICKTujkBlJOoTDFsUMyV
gHiY9JKG3E6FfET+6AIBO78lVyCtTcNQmnZiILG3cLsoyERpKscce8pkbAhOkzZSB4c6ZmtdVsDS
Sa4rANHwRFITRApsaWkP6LTsgtDtXDE+G+e7sGgVhjA1Y64Akd1bTc2/sw7wgrkOOvknwi7/9IFu
0RFiKghPmbOMCeiSKYuzradM263mDO8Z5sxE6dZzRj6s/JzFcem7/jtSj1UEMHOyvy30IMakAa3U
7luBlssw9FY35E6MCgXqnjAAW1dEeEaBE5GXIQDZKLjy9XWi0SwxnZKXkrowicxrSgeZiZjl2axY
JuTUsAOVY4O20DUrlV40SLPhORT7O0kVOkGMQqDAUhZImVADnIoRH0v79Uh2m/SnTKn3yXNF9KM0
BJZO5mjdA/NehRZwacmsoBa4ZFRqAlkxwSgOCsoDH6IOg1I/wtPIX4P9w5Jz9iljETs8HRsIaoW7
SqjdLSGuhvg+YYiQXpKCFGRihY4y9pEioa2QtShm1mNplEBMlQv0YeG5YoEdQz0kLr/mOTq0glpS
SckkaSKu+M7c6ZlwEbs8uEMahGsW8BoRULEU2jCqlpHVWQdQB7KB+Vkpmbnt7nswGSM3T/Dv39/3
iql4K4VfZLFEckk6qeSYZVL51BsJo5N8eC4KufOiEG6N5M0pjiWDj2mNyfOQRyGV3Gm7rwX6YyRT
kAJU/0R5aBbLsCo1GBRsU2vpqwg9E6nzVekBWbzI3EzzJiI9TNB7Ebee+Fji81u25dP5n4WpNAq9
tMLpYsFCoEknrZ9YxnLXvAGcsV1Q6DAVCxgjWMOxNDHml+akh7MqEEY2NoM1Yr4k27zy35hhbf9R
jKr4ycSRCrgPFgsJ75L05iqetUhvPWtAzxRPm2OfyTBtW8+aJqo7zJrNT1rxhEVbzVWmSj/R9icg
kdAl6Ef03y92QR40FDJGoRYvCp3rAjcHGI1i4UZEOZ4Va47eCwLRtpicNqWoJ+yBfV8Et5wxshtR
m/LrQ9iHaWEcp0T4La105KVrZaXld0ySylisQ8fejJbeGqkoBAYrLYUjI708MzGxAPIAKlYmEyWk
qMEPKa5U5d+uaJu3pyUMg5PCPAo2NLlJpGVNxHrO4gE/ygHKbslUEnrZGOlaxCXXITobJCPADyyI
xpQBcggDQQrSyLcZuNYKBW5rA8US8mTUYBkFdhSInYRMNlVybNJgYTIAGHMNQMghHOBOGkKn7Esh
KyaWNhupwKOD4ZF/tZI52O4GRG6NnUqJLvwneLy8IhboFXuRQTYEF1OTeIEwMebR8sChWJJyEuOA
4+wgjpww5sbiI0XBB2GTa2m0XepupQbbf9OY0R4FzqP47+fLrBTnWrLt5tgwVueH8s1YLVpgiJqG
QREfUqSkNEWRoQ7srcxjpNTGRF6w0DUhm7yShEQqjjvyAZhbZJtIOhEGGcGDEa3eXH4jABIgxOUk
iGSTKMswHbP0wZhIpOt0xKObSHdrMm3Rw4iF3iaXP/QwItgnAGiD8N6l5oTo87yaTdP8QRK+ZNgW
lu9NqGV4TCUlpuGGsdQnaYYrcdZtySjKsx1pFnI6UaQi7TS3TSqMQgxNMsZNA09aZYKrV7iPBO2m
WIaTC4ebaezw6C7UcW/1Gtu3flJ64gpiNvsndoIOZTCRC5G0IKxDb12WLEiE27AJQKxDKSy7khl6
eo5+LklkSFdHzhu5EK5MJj1iGe0sudnWP2//NcUCVwjp2r+PZoBxnokB56TDa7AeMLRCxqmoJQRb
Lt4bEKUJ4ZtkBCkQPjJJKqhCIyAazdhcCmAp/39Ew9sIwzAD2OLxGsG9aKHXsVZA1qxRZkIkJSAU
qHiyAjCSKQHxAFoGODT0FaXLApseolrSLpHoMeSraLqXvCt2knjMtGGl+C0/KjUvTCjw8TVjiaGg
XgZwHPAjFasJtWYMP201UoWBuoY9KCJpXiq2kQvN4uK0uPxeMeGRfz6VpzcL/KXh1STWzfgoTW+E
t1xo6EXHg0h+LcF+6bls8hMijyuF2/Lc0szesrkXIIXSd8Ow5Y5hAYp8pqhAkgT5bzDkp5QrDU+c
/Lz1dG3f3sokJwLuxm2w3v/eWbV8DYJuWXCuGFOsy1xdiLPGZDLAgibSVJYwOCd8DlYYNBM6nZDQ
siGUMOqh9EQiFEnxnfL/bv/dUraBQEA5/QeUP4Kyy8iPw6CULR4aAQOmpFfAZqOTDcZ6BlNT8dXZ
oVr8G0teYSC0A2hHWF7pDqcM4pPzj5IrYSQAZELSvCrSAXBRmNliBLRQgIphT/qdhD38hNQ0eLUS
Ak4Fsg2NKTnB4ix1LCSlENOh5an0RxdEAXkATP6NS81GiCQQFBlCbBn1ikQlA8pR4sFGWpE4K+dS
mt0IVCX/YJH0n5BuSCbaarYltR8HEvvw1EK3CP3tgoWYSOtkIxk1p2x+s2E/xUnJ/eMkn43PBA/p
qCli0tYVv8+/46Uh54yV/h9jqNuHkhRzkwmWDX6CTfJjKjgJrKowELxALowM9Xr4UBS+jJALcckA
teAlUfEHo/z3ySXhTqUe499xzBi3iRhW/CeOGSCFCHpJVI0MPBxFxagVXkXQRMAuyGVR/tOR2GmZ
VGUK4EkuDIP85/ND+d7wEblbqQcJLhJ/wU7okhKyYSQQDXFl5OfiG8gINyf3RvGkhm/benETbf+H
xRUGz8IQUHXFixvcJmFgDc3Zt36+7Rv1woKlUM3v/lFn6yTAyyzZmlApGjuh32f+UFIyJYNccQgq
Zs4v/wX5f/8dhwvgB8XGtn8f5iq7OMu3mWPtqowEiRfMKiGSCd5tBOOY5fYCyElC15eE4Ugkn0Us
KnIKIOIXgmgyYFN4lQntYRyGjP+42OVFLhu3Gy1xWtaEGSOBTGaApV8tA5eZ5Epjwgfl0bd+KbGA
GNXPP2VMp8cE3xbAKGl0q0mblLApUbE9bKUpi2UKMzCVWeFwyvfF0wyoKrLnOBaxxsz/bXXb7csH
TcCXImdY8vc3XixUPDY0yJSejXU14exRQRyAZfIvzl8qVmUsPkHJR0sNtv/UMTM+CjRR/8SGl9II
BE9CUwIbFQ8DpCsiRNwyxgS0iw6pB0bCGU/LGNJgqCims5KGltSK2yC/SwmapoHBnBsVMgpnMEtZ
RPkGQZQwnF1EJg9StBj2kw8iUe6Zy1N9pXl+EJ0UP3fplxIvFrOtmTPOBbgqagN0ENAJEYn5falS
Qd8jGZMRtx92ohOn2jEBmPCdcsUCk6nlQKZE7OHWN93+OkaEmSngP+zft/VsRkgm9ItN+WKZNKM2
rCvQ4lejFTTxJ5EIyEiKzwV3bSwNNnTJIk0wglJoghXlLSsr40C3ZPKYabb21SEyQrR/Hj5twP+r
2VdTZcIllAaLr9SgqOTxtztPkZg8Umn9r0o7Bgzs0q33kOGNavo9+a8j+hA5xfXUQYqFemrkT/IV
0nIAQvE0Nne+slnOQihstsTuhcrmlAwG+cJmgUJLXXMweijZshBGS4R8rdQDbd+Hlx5ICFWk9u+H
m/1dTTEfQiTM8ByV/rnURQiWhz9AwBLz7o9UvBVYVAx9zQImHSqRIqJ9cwSmhNoYRqbJGoR8CIDI
xAzZYvtKCzaxkIEA3MGEhG4SlTQhlmcIrYr5F2mvq0OVoNxQMbUpVY2hPFyA7qHP/daj0EGajJdx
qNQ24aqYqVUn3aYY1ttmira/ZI5Vggi72OTvJ5X/72pstRqKJXC4I9y15H+1GvUGD+157J47/d//
/k/5r7Be735devYYXK/LBUN61T13UJd+Pep2u2DQ0B6DC/1S/mfuEfn/ksTwX//ftv/GiUp2ir1l
a7X/X+J/771sk+xUEP1nbv+v/7tg8JAugwoKdho0YMCQf3Xd9v7+f+h/Df0qFwzr3X1Ir0Y1Y21d
zYJePXr37DWkUU0X25oFQ3v3GNZkwIVeucOkJgkAfi2C1IvLHjULLuzXt//gRjV7DRkysH69esOG
DSscpgsHDOpZT/m1hTyomZfSkKpsTZIAUUS2Bp1T6NjHTg0p20EI0kixAgblHhE8LA1oeJpDeJSU
aEBKe2EKKwnNBS2J4khuEyH0bC3aN+scmksgkWhRUaJZ0IH6/rroQw5/LIkUGejrgrTQGJfLTMyy
6bpgoAOKGjoE+SND2wG2myUERRnEq3TOO9+oMjegEUDAGEXj7C+C1k8FWSbFdMb/f/9guRgwD6R9
YyWw2BQEGqzpSZjksijKimx4YJWjqwsYPzMH4Kswki+L0Dgs8S+QMimWAvEcu1zK1F+WnwAwWsOQ
LNDgGCcwGjSqBY4dA/zzGLDvFH9bbEEKDQczIv92bDSBat4/QoYT0wku34IECS6W6IF8OfGvA0oJ
hPwVcqLeKkOrq8Ql/gbsCuLnE04lorc2AiQEy6+lJscKa6hBoX7sHykBwwyfyRCqZQB4B0m6OOL+
kb2dCS5rCx4V/0z8wc+MFiImAzpwrEBGegQvSuCzlryyRVNIOIRAAWmJ5iMEAC5ytuiLSHmfZsiu
q5xOBSyfOGnKDdpSFJIqNPe05H5Nof7C99csGDxk0IDzvC1xmDXdu6YavxgO20J+Xz/8uoEM6wbj
ub6fiwb/ryjQ0vJ/QP+uA7oM6t67f8+63QcM6N63x39ECfxL+a/8X7TdRv4n3s3+v/L/v/Ef5f/A
QT0G9/A6v/HggT26DWnbZUjvAXnpPmBoj0Hn9h0wrFHNob0H9+7at0fxhu7ee/DAvl2G1y/o2ndA
t/Ma1MxrEWdsiRLxxzjZRosIrR5+/be1SM+C3l6HtPfPOGBQKa3iLV0yxAP5Zp3KOdSMapIARUCu
OJLDoYQ0AoObQ5UOSh3IQ5HmnGgbh+7cYEUCM60mW0gCpZT/dtSP2Mi1zwhZtEX4vTEkuY6Nszl8
TsehwRwaNyQSHmRHTlD/KGGAYebBPyS7lyGFGDOE5ch8iRwfeEiz4tui/6cXt+0h0vzz5PB7EsBQ
xKGXsCa5CcbA2Tuj2FDCqzp0zfWPRYg9SJ5Que8iF1AiWphM4lDYH4GK2F+OGI9lD0TgKFxoS53B
HUEOBNEIx+ZTWWIy/xaCAAINDLtXoCI8ZQuHBMQpjvRAGWt7Y+2/3bCLHTiAEE9zaJ/k2CcrwmX5
l0ZdXKLahwXtmN8sw3r1HlKyBfG7+vxVA3pxeWkaNyhxDbdy73oM7dF/QPfuNQu69e09cNvfyTay
fP5MJ5xlQ8EujUUxy8g2OyUoP4xRoo3r0yTlLMe0jxK26HBRykiOQ7tldHKDivZ6hC3OLOcB8WTQ
93gHDLMMSyTBHsTshcaQCbp/eMMEewXwiwRV+tgbyHTBQELnbKNk1r1mNiQV8pdLth/KlIuAZqzY
8FrC23jRBFS4JmsfXrhjOER4BoSw/ZcYqZBLwIujNI8FInYJbIiE38mRoqJ0kQDekkyxit+h1g3N
sCNpi5f/dlyXJUn7cJeOxWcXzx5pP5F4B5IzoEpIji4eF0EuzDvOLmhvAHnKeHSx2WEPADeJTyPS
myQyQcXfzga2cftwlx3YUNgoOhUq/MjbB+gekhKvA5tIZ8LkRy5hWK44R2kipYQqy+ksZbcSZJoj
xLzYCIfVpAodEDCOCAhG4QeuT6QcCGk50Mxkkp/DrCCZqdH1UjhdU/83/zyWvF7YT6xOBKMW6S8N
KHf8IwJSBAIkf0hzmh3AUtbGg/lCM9RIKoMInF4ap1MJD4Q3kP31ivAjfAvCGvg69tJEKw5en5GC
LzrJC1Kkl4oA7EdraPYb9uYU2tI4Flg6GKjaSTMP8I+hq6JOBVPOHHmU+NdRbN5D2BOm1znCli3Y
CvA+Dhw8KW4oS7KDCxuxotKb3TkgWRFiZqkruD/BhWTZMzDJk5jF0k3Uv4B3BEBvEbNNIOBtFmgF
wBHRTs/KkD0lkcu2OYzZ2zkimSib2DLlKD3o/Km2lq2hELrKwUWSsLu0FbMC3MEQeRnyzgFPEwGw
EufAsi79bhwT51CGzMZFgmYHm20SGvrGmXfBMtEfUSzt0iUmlCFULPSVGXpwZsz3+KtFtcrNSdph
wHwG+xnk4JqAFqDyUWfiVxDFFUi3Y+sYcj0nkQs93fHw2AlAdUKL5UCNS2I3EpSydjqLCVJIhUib
/YwNx959zBkmxhJ278CxQSkqm/gZ6aOB/Z1l0ihLxd6hgg7k5w2rVYFtIqjHSNgr4nP5k9Yez6/h
MLBxq2ajQuOUdDKittX0LdmpPpGm3dbEOfb4xh1QhC4t7xTBP2j5yKBhRohQ3D7stB3esQm762Y5
ULfjDgm9OUNCX03iuZSYeIv6P/b6Id899mDERjro2ABeejalTyjRU9nBQMMmKStNcHkMxe/dYeZh
0FQK+OMEvYJSlkMby68DQMJfDxJTlL9A4yWkVUswYbgeQEj4iI6jOLE5FIUjXom7sRW6QHb5rAL2
zRDox7vEWYxNSHxbmlKfoZ9UilfL0kJpSw4wB1SwMWmOnQjBVcR6GEo/RGYdO8Sk2GMJyAagNFNv
Xxnk10nVmBDga7CH0KYE/DQJuRsNhKAT/gF8PUoBMWQfTfRgRHoLhgErLRx7Q6bt8TzeBOKOQIN1
pEAi2VF4OKEJgSmq+XHUkeiiiDaBd47ah3Xewf2SV4hZxua3VLewVzK0anF8SdTZe7nm14s2qQii
CLayKGeCF9A709ImABGwH1vwXRfbrBhH3maNiBCkLZGy+TImPaGajtjRC4YLb+NY2YOqV6/VcZU0
XcVm808lVSr+KDMxj+uxt7IUak7R8mYtSKApcOQX8UZsmhDdU/zSaCSWmfbh5Xd4Kq3fxSyTLMId
YRwZJhtSPlE+VJWh9Y+WfuEGhgDNaEOhiwiMjmDHWCpCA14xwHSRHkSNFBQ52gRrKaLFWMcxF0KR
OtQSTogxyQthdmkxV4XSEuETQ3OWz6eEGQVjsMdwjBkmmw5+bm/ACAWvSBlJeoCVUImj4IAMiCSJ
yI9EAOMn7cM07KhZBQgJPJsI5m2Wo24hjYuw4lmJ2PAAEXKt2RI2QsvRHAu44rD1kjQANE3YycRr
Z8TiRQgVmRwzragsy1LCN9irExiqRKiqETcCEiNLWHKcQwgSllqWRILHBPcd8r+khiVvdAo0XAZC
UD57BB8zs6FHNahV/AJiDDAwpAVCcrjcpN7QA/YRgS4r3b5I3gSiYHD2ongBchGfh2ELwxBSCLcj
vyTZXRO2tM+kvTcNRja3jyCm8DxJRMhBBBZ3kn5LoTEsFgeplsZyPSgscjD55Lg6IbDi6dXskUQK
IporYEzNgfYx4Wn1OydmLjxiKW5EQSwE7VCR3us/CYIgTmJqbrbVjsA4pSCULWGekaWvDk5OWU4D
IHGOLE68iY0Khcxax/nrpWogJSI5AkevywFJAKghx1JelZJ+1UasggTLCCve8fUZdoNi9UUEcgHF
PiEC44pZaLXN1tzBjZ5AE2n5MosJzAqDsYjQQYHNEjZ+4xhs35kEGrjVvYaybCJnZCtD7UUEGHoT
zUgrZhRqoK4XXT/4/Zo1sN5kJrGPt5AYocDeQlkQw8gQj2waKc8TZ072LngwAfSAeLWO7OMJ50Dz
euUtjwSSAQ2pUWoIBmSoa1SlJFLaxoAxOlSz+7rz1wu5M/cu6oL8azGQkllSmeP5ePQy+Iopnwfs
ZLJ3QUEqDXe4d8E7CqEn/SEB+cwlsN3Y6pX9JP3fQ0v4CPMOKjEVPs+4un8eJ4j3CNKYjx/Tvsa+
l+kBl7hsd51LYGWqsN9RDacTkupzv8MLx1klxtDvd9zbSyf8k7HwAoypCR+ZiNzIsgwc45TbG/vR
+EfKyBed3+7+7AZYIYhkuUMsFaaFseZ3RCjaxBhQLswkT7eNZWyEHQdf5/W4zTRp97nd/c7ACsfs
aR0zBVB6g+7obgdHEIApKfsV5bxfSj46i+72Wnxz9HOxiWIv0iShIebliDfiMRcg20bPFWRHsF2w
rVTIlsBIBOIUcoZ9vv32RZIGWRRQ86SSKkAlK890ysvB+m+hSv1cIFQADL4FvQ9anYEJFwgTLRSE
SSKM2RYiN/O73RkSP1ojzQcxxhTDYEbkATBFgD0T9uvJIYQDqlaLXrUGJqwg8SwCIAk+rpn6wmzE
3vZJwFYG5A7ofIAHRBu5DG2oDD1LBpRg3idE0DAAl9BeBxkF4yupw2T7f60YvSCMsV7N+ctysCsz
0qxnZBCCYQEKEJvFksIyhr1O8Hm/i2g4gOMVfwfwimOLsRbOlOLQq2Fcx7tbwDDQoLHkYReAHeNi
cA9oEOE5E2E3hgXh/SyHo41pyUBSFTNMSRosFzozR6IXMY1eFuUwLRmnzbDfM9wOuBkWJmFcsM2e
28EdbJjIQ7zHZMJRQzpRZORAlAUEBurQEnQq0cSXGfbL82qO3YdJl6lBK2gQ0NCW3g/pDFNBWoCt
2otF7wCj2W4svcfgnMDhIUujAQbMOOnFRZZOv1kMeyeSkjEmtsxFrAbV5E8DsZG0m6YVGcVFsOWA
2PAmo9/JRnocs04Na4M0pvJSQbHLsH84fI1hFyVvAfmXIeUprIEMaGnD6A+h+xZbx5iIhW/RSYZH
zBQZiQLDYPAGqcvh7cHcE5PoDFm/hGXDKC/GF6YZ9Yr/ApnwHVw2i0ay6E6CiH0O2U28Zcad7c+L
4FUzBDBtwpxp7BDgIce/93czEmxDaaJnMT4Ofo+MUsp/3sEAFXMwTXPWSbUg7TWIg1TqyjKYJ4bH
CeRCMO+MURTAMLdgbcKoxqMCnQaVrXi6HSvtqNL95UlC0GyG7aLx7YoMFHB4wFph04hYUHhxfv1z
ECbkUIHfxnCUtNYptjCsE9LYiLnbHIQX0c8Rlkrz+yMa22jxkcn3s/iJ9hu/P6G1aEncYRMRcn5M
g9GCGZrWm1eBFJTOv4QVOkYxySARI7KLcgwJh26pJpiVqSpiapiEOXDnsIBa+orTrjTUD6QsiTTz
0tYEAoMImNUkZ0lZFkxaLRJU0SREI+isoNT2+A+51YbpZS+VYc8W4BygEQi8Q6Km0EvQ0VmzYahC
DgUoTYyBpkaOASgIg5AN/S4gZA1CZdZL5Eiwzjh+CLwkmVDkwHWUrFbKkk/Dlu6QlI6nGqFqVGE7
ejqIpRrWteUfHWPvarbXpKPLmESDlYlxwvYPKfkWdXHbU8MyHoSc4YNDL+E2WUzfO0EAkV3E/OJm
wYeHJDRAm8G9TFlpyteSdAJK3DmMS57KEALhvVKZ2P/QMtF0S6ClWBnoh4j2MUVHnAT+7ER5ktM2
Yo+JHJRMKik+w4RiJnQTXvIzys9kGA1lVKxb8eq9NM/I/s9oidYcIQdWHJVA8FiZ9pA0UQoLIECi
k0QCVaHRuH+KlA2D2cUqladC6sWEyvEIPmjK3ZbwKRFm3yomAypyxGT47jscd7Rs0hnDM9PsH2bZ
cs4hOgD7hWSCYIDMEKGHPEy9bU7BAMB0ppmSQiAWxNCw+ZEJ06Svgj1BfpUcXUr6QOQSYcMO7ELY
M0aYgzVUCO0GL8nYFoHXJ2QUwN8Rv6WFjIgwOmyDaCcjoCPHMDTvB5lAxawQNIe9AxIhxFGSIMC9
NYfQewr6JBwSJ74uRJFD+kmzay46ZUB8I2EC4Q/oJURRHFF1pjRLNMUmWQoUR97tgkfraOdq1tmR
cAgocGRuWcJlQeqq0vZh6v9ThwG51owxuighV1WKNh8MYTETlSQ2pCRTNsbSvBxOoGY2IYPqgNhh
ZgrhUnQ0iQg9ik5yrGo0THlS6iEOoySHqQnZ8feLFCOgdMlhMyi53En9FUr8+DWarMYxyDyZXo8l
bAO7Fq5bzL42EcIweJuYLY41iEiZzk1RUJNqLyyLSg4FIWPto6LSs7HjpyNFyhXB3gzlFzBLJe8V
wUzEabDSkUYh5g5jArl6haqESBPRxr5HODToV5AwrCxRHupbuJg2pwBDg+oEc68SvjgWkbDFhvDg
oFI4MVwCVCopP5fcntLg1YEVF7dLpBWgQeU7HscrVQRRMsPdLh06SYRHI9yx0pvgOBjh6KCU+e9n
jxRTIJoXuz1BkNFaocyFkSyOHuBgSFb61YAnhk5C0n8yA0QBrhGsCRRMYDLQGga5U9i2IJwBJksz
AhdR8iA8Egj5kXrG0fcbOIfKUiQqkLnCKcPJVSIoNBIxuC6K/GniUu3giqMFg4S4csirsRVphFNf
kMHiT4KZkpK815o4iG/n3VUQQjOSxVON1kmGtVeIRiCJj3SOiHOvSb2/Cvc0jSVYLpzYRswqKSV2
gJPQbEIKIcvR1afvr9BdCaBAqZmNyJNeEMNayiQQ57UPho5WVgJWF8JTtAmIPMRdVUCIw7TjW+9o
eAAT5CRckkP+J+bL4PzG9KbFRkQsJmPeXxFUg1ZFJpfA5mPeVVnGakBbGOcnC4gIiCMtL+91ZYLw
nwtxPEyuk157/u+GrbycEIJyMfzXo0woCSYnLkd6PwthRLDFwZJkPgShHnmRHXVaEIHhEydJkWUx
ViKvY7zdraR8iWut/cHEmCYv6fb8OCZKggYKTGBF+waBNZZiaRGKcBPAGW0RdU5CtgdpaUCFZHZj
Bh6VdI71r88KHYZM+GzsW5TDmCw0MPvhliDqzewRcJ+GJgK5POkGyIvtcOhUOttGOYTlYhVo8Q3j
J1g5xUbaCYUMOoGBBM1bVjnLYKP0AszofehAX+cdHWjyJPQQP8kSlOBNFWQ+Ya+B7jcE1SzpEl0C
YYuwJQTJSeGZdlSC4LiDMuokb70jBZ/DvySlYoo5Yc4ZfJNgIoXNg5w6TO4UgaRM+6ObEgetyV6G
cmbFehIS0iBGnigakmjl6T3JXAw5rNlEkcV3CBenfF/oEAxZGw0ss/ZPg1ZTjuzqhoTF0hYKndFI
5pl//P+YVRKj61MObgbEE3jNJSnL2GsWsq54GsTrwcAR5/JOBthzo1iyqmQGYuFtLNEw0NswFQwj
RkmrBAAtnGPWFcRv+Po4oL/glseZDjisQPyZpqxXhI3E/pCIEYqVYUlZAXd8KysDjfQy1T68039o
hhxx2UqgZ0B1JcJpDYgUMDcuJTss/T3wjmSovrQE+MHOSgF1limBunEIqOHyWDqfO/RaBcIK6gKg
yVRY8BwtbhhYDPQVuxcOED6btA9PtaNSUEvL3SiHn0BjQgZJaHdA2rkk/oxQhilprQSEUaS9TEqE
+R01sTj/sENZu5VpRJERWoJJ5c85kI4QquStAe1d5nUchKiWyCtC6BCCiWQz4MKrIsg4HNLwhDua
8kQRLojhkAA0hmRfmYYXAPSBFVanmOYACsOFH86YyMK60eSlAr8onhrFsonwiYDmPBLySu/wWeAt
vO6L2U4cJnFkaZAgLkCqcK/mpBVvnKKI+qTwVDv6bjT4nSh2jXpLgpQSQKAKNKk1QsQIth+2nWVC
BDGTHD7MBrZUNYhoWjb7Y8IEtPQkggkJFG//ayXFHRw7RERjKaSHWcNKDumIwPvrpAikTGJ1oWOB
49jI9Zg2P0YeNSRxwpv8B84tak8tu2KmORkDWuZIA8AxjH3sR1sSAoES9/uzvUUHppD7R2sWayIG
4RA6oYtrhGcIQQ18nvkRK9hRupEZew5DpqEHN8bkJQPmwooTCohH6D5s2fZXIB5IplkiOSTgv9Vb
7GhknY6LBApzJrGCiEYSzDHYnUqOjPSR3uqUroQIOjqXw0mW+J5lv0yebObQwKqKk45EdLBcCewR
VlDcizUnzkk33whkmimD50KOhjy1PNiO6vRMXJXoJGXZ1iinEDGwLLC0iDcoEwpV4A+isAR8z3S1
vP6x3iPUwreMeAFYnBRxdlqq4snPLV01UQLtz38OfJiKhPSp5fcyDkKGezC2FT/QDju4sREkMxSi
NH61QmOAXCv8h7S4H0CMxEwM3JjfvUjnECGbSjcyhD7IXpImpGVENzWAKduHG+zwgzK6qvxMekMB
vTigwJArgd6DX+QAQEjJJWUY90ATzTTNMWAP3Beg64bMYAYFsC5hl+CIFyaZbh9usIMPqkisKbUR
RSoSQjBKIzx75KQ/LAxr2GDwbkw+/g78rBXWYsn/5lg/J6F0ROe8zeZCK0hkL2RsiTDwWz3ceYf9
FlS5pTSH4YJ57wDpW0gWr78jZkChAdjjwqBrKrIAZPJkfJm4O3RjhqkG1naYVshxoHltJjQImogO
ROy82YMseyTtEzNBuSonZIiaTV4BdFLsrq398uZQUpewX6F0aoYfA5JmNsvJP/uOOieB8sHPAaEC
3p81MWu94cYZuK8xWafgPDq2jUGij7XX3paJEmILEI5EWyB0ykjoAgieHJPgjzgEgTB5eesMuAJ0
wkEowLI2z5EGlb2/FNKtCTtu4NcpgRdsK+nQlSb8VXpCOLaPRUxNSFW98PHeshJ6S5QDOuSulZNS
FjhyKC8Ir7vDZzRD/yD/OmDTi4EsURn7oCByA/s9g6Op2MzBu7wYI9JkAdsx8GcBnxc2PqJ0slga
SjPPiM4l4EzKcIwEJ4qxlgafDFBlMCYJAXPeYvJfFxGnAucZyIEM6B9Dw0lhejIdWH0KMqjcpH14
/B2eBrCTeDmZg7MCsjdtGOfFFteAwaMZgNAqaXQD0ppJwhyjfMjooCTDkIlNRfJnLa0HolQudhlw
bMS1aZSwCjddClcJiP1UGihkkEPg6Ym0wFWhdcHrlbLHvXd4wHUM8E9EFgTkNHXWPjz9js8C4mdA
6CE9h/cANFY0SwLNgSoEA+pW/8zsTN4+fGLHwf8o8QI0GiVPXqakqfTWSlnAi6pQTZ58QBBAgJcB
laMY5Y0xd/4Ec06AtUNWN2PRD32PhMycDBRkOZq6SBaDg4icNmnEZnukawZnWUacqGkfnmhHLXGE
SgzrMhATjHP4B2WuTEcAvkB2xUTao4G6htY5y1K8pPbXo8whE7Q/knna6yMhb450BkhA/gY7+KCA
nid0QVCD7EVNDgUWhoALQzgkWH9j4cBm2Vn+AzsquYE54o2TDKy9CP3FBMrAJFVABWUSaQO0Dvmq
/Af+U4ljtC0PsN6U5dCAAQA2DJeAsBDmXEXvE/dB19+Q0cmASVenzCzDJTCAFWQluT/DbvNpe97l
P5ZDRcRMMOGm2NOyfGaThoAywhB4ZsYskc6WgA6kLK18ZmriwFRsEeDfKl8JtYx8Je+z4xkZWMpe
WgJ4YdhgT7O1GoJeKBewqG4nTRCEb8bAgTUZDncEzI1lVyMQr3jfEGkJUvUD4G/Jh9k+3GDH5R8K
NlBthcQa2GldIsTnmE5IaidtEKDDNCQ1wSAmB62MrYqEvCXfeaTBPq9RcRFRXqZM1rUPd9hxtQ1Y
CcC5/n5EUlgh9ULkBGG1jI4ZpjgB9A3gF79bvWXtIjJwI7VBtl2U9QNLI71MI0Guats+3OA/tGOB
FeNEaekdQOyYEjA+yiURMgagsPh6hAaMah8+95+qvIjpAjE4CAQQWyijmliTpDojsjnJOTbdjakz
AOV0hHt4nRNLt4Tir4vAwpq2D1/7H3pIWAupkYeMQ6Wft4VY14BeVPg7SOYIH0TZCjIJhAfGbC+k
FTvdEAcDIJEm2kPKZhGt0ijjzEoOO/+u24fb/pfqfRWbuAtqzsDcSwWLB2GJGiSgOQDDAQ5Jk5ME
dRAGsKEo9j6WYvtjyGK29EULSMLflbSIwhjZTb6izmFMUjekpNhBHq4ZxmJkqES67wAmpZIkx/6z
0LEo/0uk14fi9xtp1oM0KOSQoRbPIcgcs5gwFpI++F+KQ3YtJbATdVop4K45KcAzxBQI9UoiMFiq
GMOSOCDQkAPyqwUuj0KMkIFGLUYsKFZY3iTnRX9aLwnZErpI0WKlUvPeSE6RVDJmxAUQJRAtg8QP
EDq24tx6HTq2RJgcjqFlDy1/azSTZmAsFT7URIpn8DBs7QqceiqIXS+Vcwi/A1qEdBZ7P7EBsOOr
QfFk4h1YqcHJqVhwNogsQ+kqzoTjTLHpKfDKgIhA0SVkrEFFIzEcSD0ox1JQMJWkqMRQwvcP6Cdo
ArZ5m//S3tYIInqLLiUmKKeR0PObJUWOGYWzStomY5zwvBrqjBR8eLFlpS/65qXAy+B8sn4I7UhT
MlVrxBnQntTSHy0C/wpi6BnYBWKUj6Bs2w8zAuBMlLKwOAtE6RgDY53R7sTlgPIlFHaG7dNTon0z
+q3oL+8Ifqbj5lUjbwcDm2Yyq6CR+YDsRPYYUDdASigTUYTqIlLB4evwZ6Ee5d1iOkpSLJWxI4+3
dlHrQ/NcGhzoWDi2MUb7I5AjIjQvb5PQOo6RIYjZCblAIXvEv2Ob+w2UBapIRD4cCm4dEwyYHRSv
Y4zvhSg3ADZgDDcVVrZOeL31zgdyz6gc0qFfL5xWL0qjhGIrRZsObzWwmARsFakUFJKLHq1ihQsA
gXPEC1m46i9HXgF0nwD9Ym7Y/9dyI7DTa6l91LElNg5WLjUk3/SfFxcmRWAJ3ROxyxF2gWXOp2Xl
rX8XgBe8qYAUM+YCeC/is4ygcvEW+DyokLTju3t7oUiLOc65gVOIv2u6YqzHYpzfppwMRPkNuTj8
0zCzmYODCDhASkIkRzWFvqipEeG3zdv8185myryrgiZA7ReBHTJEnylAESAWjWMrZOhK8Psp8oj6
KTfsgazwjrjcSj92hYAry7uFzs+7j0gJFYEyAFBzrGziPw0EO9r1KmkhjKMGX5VTg0Azxjph7T+M
JR5VkLAb9tbmt9FASNlVCwRJirEIhu9y3iQtFCoAx2YGqNBH0J2xCVAKwsbCUyKNl8RFeHfQR+MM
KusFDzsBZXTy00j2D7rw4e8Rd7tiuzw8LvcDytcQKtGxEDQhwB3L6yDXjbMHj0lrFm7nMCa/KCNM
cvYA7YcB4qDlM9Z9c9KtSXn2UIeAnUKChjh0bMPx0k7yUODRhvOC6UUIDbEkODdobAeHOxKebcCP
tll7OVDoJAVmKR4QiDhC9mM2DsQNYZTixR27nktFKCZOY/Mg+xuLREeJD+I2wD1oJUgYHBgUT+GF
wGcVixBREgCGbwDqd62kLSSOG3rzYTo0Ng+ZI1JurixzPFAWTd+dtBnXSFNq4VbjsNTL/JfOEzQx
cnVw3bGHbPCKOU4CgBKkIZmAZIDKRaE8hi7JWYJ9NceGhT/SBjsBktlJoizKyGySpDmpOsKXAfrJ
P2YOFyfchxyjRg5IfG8AY5zAxyC1Q8YvT0LaHRJJ0siWWXrvCxURkgOGFxgpSGdjH/vlSyNGPGjT
gGgkBb9MKlVN4CaKSU+Tw5AeF46Rkj/HeQY5VDGgNM5hjNChZbYc3OfYdLSnkDpO2a8CFxtCvTBW
YLtDPNXrQ3wZCCUsEweAChjqOwsKIdTupCy8LzKppZZGhCBNvSgBc4xjQADlowYlEyS/MexKA3OQ
lfCWBahAfnGawEMMGzwLRfOse3YCxEBZUBypHOpkgJyH2WHFTNXExivyqG+zQzq2xDwQJopTFSdF
MN5Q7I+bq9gvA3qeobwJyEgvBmzgvAPDHwhMLHthABWRsOYFwCuU+Trys7gifH9M+iTWuOUwRptO
AEi0AKtQdcXHRzKVZhfYgrTQifD4OXk8bEG4R5gbVHYSaFXq8f9r5yz0KESNGWpeTGBXx16M5KCg
nU4MfZZIgR67leBtNPa29JREm9dE4+ApcmADiidgNAB6gTkjlC2gMpCuQ0kLBDSaM0CRxLJZM8KR
hBoJmxUQHoz9anKzUlIBuQfngFBchDiFQQebFSkg7FkvM1jYBR4T6C8lxjsgVghAOAm4xcL6kemM
m5NhSM0UAbcj6H7IOImyfif9P8HdFWco6zLk2o+VRBhMJhW0AFOibsdAejAHiSaApmibmcZ+FXXD
D3A/4u1TfiE6dXnHMjQwiaQzF3hryN7C/iY5yZ2TD5Ff7M1XRK6JVAJJGXgZsZ+RlbXGFmE/I5dO
oFSqiwiC4XxQ23A/kxCe9aOyoYlSASwzbGfNjeDvUrTN0/+36LyiRBoNIU2FkkQkVYEoBz4iX4II
CnBN9kyWHKIwRrGcSCit4KdjjSMRPaRaEkuFYyBYFEmSEgKlkN5U5GGn5AIIj3kXLbUkqViozi8g
hzDumP9P5XLWJ0hzYicV6VTnymoi1SCTYS/bVO6OkaUWcPC3kRpBlUwUsxiH9FOofc2E0gVGDpQR
CqhdQowX+J78DXJAwbpgNAEnmkfZwhaxRNE6lvzAFvE2RY7sW3g4hP1jsG8ht0TbCdBLVNQi5a/A
BWZ1UULL1I+BsckE5IvIKawEwE2JolWGM6nCwmy1cB1b4gLkVRToztKYFTJoV4aQCljUXEovUQFC
kLCeGAZQhJdG+bBhRakmVwU41ILFieXFZCSk6PEvxz7kOZYj8+UTWmoo0I3xebjQgH3C71K0r3SE
PEHCsioduP9hCCROsm/Ey0XSqRn2M4OPEPGa9ixBe1HoxaWkaAdj2s1sSBcX4dWhU5WzpITlGCEU
QvTlesBGbKCrKz1T/7WTJrxV4J/NspgnDRAjjkEdB5vVCU9t6qSYFw3KUsIwAUmM6MpinIE0LxZj
Po1ZLCLkeWjvBWM7Njw87FyopAMfDwf5dGMSFJCqxBvlKY+iHE20sU1Rh4VqEATs0dQCaZSAeVRw
ob1YTlG3RWyIopMa83jB+JfoBIKWPLuaWWnHmmrNFnRIAyPUJkefaeNEPgzhlyFepAVzitLhjJQv
ii8L1K1OpAE5jCo0OQaqC1x+Efu8ZZr+CI+yRcoavIRa2PoQkMGzgX8KeSpwhGWs3Nc8mrA76W9j
SDvevynMUMOTjD4LKasi/NeBaAtDS9nGgw/zMiMSOYc/o0qbE5UIHB9FfkiUYpcm5HH01yPRoLxg
CQwQaYj0JYxR+DEaUaD6O5WWuqlh8RgPEyJ1KYLdoINiEaEWcxVzWXqjiWSABEohOqKUFXpocJci
SJdIcT5qRFLalhkPOx8AxnyminCYsfJZJHzC+DwK+IAiiaXAD4XKCBzhYzzMWvAGSkoxUV+ThTpB
Hl7E6FGiGcnl+BpMn7dP5DCnjlEzzVJOxSRiKmyGcpgzw3CEsyIYQaycsgou4/Xw1RGV06wMhI2M
d3dOjMOt5uK/dPZjRiuCmkTwFeB1wHY061BI6Q2la5QQYGBIvhr4ZkUxISTiT0aAMmgxpODWp1GA
vBvxZhNBvKcQvgaxMMvLqdhQ1gFcdp6g0Ab7C6pdUYmmeLSYEXroUDYJZkQ/pZak2Sp7gUpU+y8n
J4cS5AOrHCRRCS3KA41kfyysiYlFnQ08La2FwQxNPwHWRwAA+AvktqjgJajodS4Im4IagvUBcxS4
ZXBTRXDC8OIISACcpIpIzxdDiUKGIi3pj4yfZuuESFsJKBTmLvrSb7MsHVvC9iKzmhUoexyHTq8o
3dBSFsRmrEmopiIJuKGORVAUvA4ZxqnYNSkTPDGVPvYwK84xW0yTulwKLpfEEFrApoPImjAuEVG5
C59gymiXN4WLYCuinoBxJu+BYYwolmOsNBcLCJZ6D+hBwLvBo4m1isWy3Ort/mt73xbzr6esnUpI
4ypjQxJEYNYprtjcHd6EqL3UL4HKyEsDNYeWx9iPiEHBeSe3EYrvIcykf60cDkhj9vE2Uv8Rpwx7
g3uRux9cbnA6Y7kedeQZefDFe4mUKKY01I8AbEbNRDJ11gOKZlLizSAWAVWEGF9MoKOoKsN6E0Nu
1oymjjBIEp2F5wEdEHK4ikH+1CuPlDAyEa4g0nMkUoCWjaW1JWE2ltzrmeIJcXku9ohEhsADiXJC
uAaBNSpt4AnAywIYp6ZoJ1cgojZWQDwwVskI4u0+6iavtBNgyaAZAGVJwe4cw0VLcXAJAgOvcUZZ
7W3mHHC1wEUhAyLc+hmruKGaUJi8zV6QAweQIcWx9qvBzpoQ9qHICkYPVJFJSXiLAw1Rl7LSvYiK
SVm+js0MzpOCXYnZSIkVggmjOXuA7DCOiapxhkCsyAedMelAko+Y5f00FCiXcd7wd54zOW+RN49T
FGti8yiRNyk4OJFOJEdrQpsKzv02r7ejQGn42VIaryF6QXZjWBnvUE+TMMjFwnkIaidtyAgvQJFt
SkCW4AvQnSEisJPkGgCKsRUlqN7YzCrLAUMtFKdGmqMirmUp4IGkKFBsGZqGgnpQniIKI1Vw7BFg
WZxLcC0Q1sJ0THwLimYBX04CsxlccmBxBJYuXb3BssX6y1BwaSWCzDGzmZqZE1ZGSBGXQH9pNOQw
jmW7AH3Fv0dSg2cKxcGX1nL4XMxvj2xAAitJnRIIjByY5sMpE4iiQJsGNiIiDuGHAima0mkSDH5B
nCrSDfLboFFBPyzlmsAps30CUeeYKjSaw93In5CRFA+6Lgq8ckaCL8LrBa1PLDvIlL1lhxKDHDLe
SKMh9oxSjFD3C4YWFrTyiMR5sEiO9WukyDNSGmIl8o0xqe9QjhsLLVqCA0nqIzDbIipBaZuRAMZJ
d1tIUXQ/TclAnWPshsWTJBGLmTmVZ4/YUAJkugVkXAmGjJNXRSaVgRgjBHKWSWgEnXVgxESltfSE
9DOlCxMTCGvDDgzg+jgQUUR+zyRyODkOYRz5dnilmidEqmNYzeuX1QknfJh4LmsSCDaNDFV42Ah1
4il9WCFQA+Q6kbo2vCyW30nrORK0KUm4AyJP+hk2aXYMU4JZRfEIgPWdQ++J+6eP2G6VxCuoUrdS
oQIqRkpCy2KmAvK7KZwQTe+C/G4m5glJeADBjMFhlqd7y9jjI/CxAbuKu1NUSpUrK6lQACefBr4r
kT6YZNfDnAGHId/ueDd0RSF+DSlIoG0dw0bCpSN/F25nOHY4Ykloj0K1jpYmhWI9Oi4leLtcOAMZ
311KboH9RAm9NBrhmLyGig8RmBhBdByoAlHC6/eNY5ZXFjImysMlYSUtWZUz2ZX4eA5jtgtmfXAq
oBAYY5l4jTgi6FSNguGULIoZs3Y4kazGwj7UhrxDGZEYMXOL5CGKNOeGOO1Uim+xUcCej79TEMDK
5UaJkG7KMdqqKYjZiBXelykhpZRoZFjYjHLeCIuRLpRYpexa2EOKFSaarHWArft9kAoXPEmMYNE6
oTBjMbdhNawNXC9ggLQwGzIRXfg2kg5puZodY4y004xI8kLjh3UuLM0GRTl2BxcyLpBuMibMq1f9
CaFeIHaJeSXlFHLWSTAcKNVQFQYjDbymIEtEopERVlA9wQ4h8mZrTbmjajeJGOYG94/x/jcWgCQ+
oGIibb1ldwfQ0CPiAc3J9tAKTk5CTQo2U6OF/Vsx2wkmIwCjvUBPGTJDGyAwH2ekxQmJH1E+GaLf
IGljZ27pLwuYEOD6VG0o5ELOH4Vgls0oCxBNl3bNAIZK3sjwas0uUKEYAHBTYGHJpZFxDMMO4xjr
nTEBZ/LqGX6PTphpioLNAaY3osFYO6AYn8H1msQjRmiXjJBoKvr8YHID3iqj8gLthIkioVdH6ikS
rAqbmyLwQqRKBIko/dKRPScoH0BK9BNNtWC/wIpEriXwe0EXORZuaJxTkjRo6XGNWBL5soF8AtV1
RIr3mFgl/+7s6GTJcm7YCAD8BppgL/we5EwpOmch6hyDrAkWvxQ0o/bJGCcEboi4KkPGOK9iczHJ
Cw0phA3NBuBz+Dgxsw4pqRIN8TeWEhpoIhPnuzTFpFQEm7FKRMyQahs1iNAv+HxgQ465ETIGTXE9
e5egptSl4fYZC9vBBGLowWuKaFThGGTl4AhBPwG6BwcsEpGusZZaYrX8PpLSpiKrreQzMHYoO4Fx
xG0vJIukq0cFIanxFMUuZ8OJH2akPy/488iaBpmOgkUkHKxIIvQUMMDAwDBJpAodICq2tadRpvl3
KBwnvGeGvH3+aSBsgbaLBRcMMQnPHLPj2OhYoBpc/ETxkMekdcacUZeTuYw1FKItUyEj4zGJhRcJ
O1IJUz6CJLxcFdPg49vyUQXyHJKDIKOTA7ZkvioTXCi+s8QZGJdyY2ZkEcpIoESUoRWMMw2e0gJq
R2vsQMofSVWVAqcz4T+WY/TEUUqaonOcyBhZ4DDOKcDzjVzPrh6IJyMlYKRnAhIcKLqC6e1PKdqh
AfeVoMQ5kTZvThtJUKB2E3IQJPjwZ1BvRPKRlCT4IPFWxM4oASIAQwJKC0IP4KLmFEn8nCS90Xie
vTYkgIzmyIgWMCcOI80/PExDJ7F3BIrEoGCoPpZEXxb6tfjNRVPdhHQGYgcw1TWddEkUSt5UCPsV
TXv4xwxHw4llTaET/haQDUCRgJAIZKpKw6XK6IcgOZOAtSOgVRLCyBTBtmzbAnsFWFvZJhgbZorg
SDhytTLdwaCR4deDHVSRPjqT/jn8u2G/YMw0kFQweyJpbZMkGS93fBkgrDCTmonr4m4EcNktFsaw
7YQiyCNmLwT4j1rEEoYpiu9g22NbsWMUS3iRFiCzK/LdWhxEzBWkFBYKJh+JZG0sJb9OmGGBpmcx
J/AqSPnAyVLCdMJxgl2cMKHFRJWOpTiUiStwwGBM+AWzfsBwK2b1DBNZmtwZjphsbjsgj1AtB/wL
KFXlaifQiZQlQQKuBf4FaVGcIcQ/EqJq8TSOcwNCV+DJEJAElBNjBJV4hoRJBwWMCo4k+FsRD0Sc
GHXS6DoEPjZMViI4Qk49QNqJkLBgqVLSjaG4IeHLAdaGv6cmdE7SBFEjwY59xfJpa2nQkgQYDwPF
kjJvkRjLhUXEDDRCSJMAEo6ZQ0stzlRK6zshez4CCREdEbAMIRgJoxoLgSxIcbG15GAshB3Kx8DY
lCQET8fg3OUuzYSLIBPiNwKREO9DKJiB/Zi3pX+cSXoMSD/F9BqZ0LKwD3AkQYUG743ywAq+BshP
RnqZkAK4nOcL/CjI8ieadKEQHZKYTZi2wdgAgIrYWiaiBSkrQNdhSjHtjLIwdPVkXi1m9bHDP5K2
g1rEGLFpoRpRHCNqj7s7b3VinCnpnQUWa0Xiz5gdOoD15NfH0psryQQZj7UWohNLbF3MpgmKJpaS
Djf5yqNcfouyCQPkMB4T4B5CTQyjFvDsyfYCM1XCnngbhDsR0IF65paFtk8FfMzjjtA0GGQBNnKh
zzLFgGTF2RMos2RJQjLNO9C0JAGDQa2vZU9xxSwmtAqkSWkltcNl5SndB7BieBMqh+ML4BRM7YwK
DhEXS5/DEInvUBuFQAzsewT/yH0N/yxlNB78hY6x+pQazCYM9aIAMscsdSTBwRgOgI6Fd5x1z1Qy
lrgQyBBDJQMi+DiWdu5QKnEqgCJC6Vn2Tp8LDgCvhxsJRw9uJ75eAwyhqaYpti0iwP7YQZ/CdUIY
Ea0eKMZNCNyhWlGgRFpYbaEDKXiVBGGkiRYztAg4gaJaBDWLEGHdpY6izh8VpkIQ9oAgjdmzAakQ
Q3EhBBRUfpz7jJQukiZEaoXmbizWOY4dzFOIPu+sIxOTMZ8HCI/i+c3I6wOsPMaSK4P7g9wZ9ArI
n0GrC0hALL1aGFxBSAA8sVg7uBpOYnfMrYLeAJEGtPQTWnsa29i2yI7FZAHEtgXJqeVasmWZDjxy
hgUifDxaiPCug4RJJekggjpjyphJA6wthELolatxKpwYyexTqEQISP4wYUpPEamUsq2hQtUGwCRY
TKh2TDZ8CNatSHsS6ngllSoKFAp0hRTdQIJRWEqQiBMZCQUU8m0SEsnFAVyFKBjKTwAiZ5GBorig
vmbXBXiGluEplMAg36GIuGePwwxRs22O4I4ypsSiEEPQLMdmyLG4jIA6wmUjFA0kKHA6ENeIJeoF
vIqxkkLFGJgJY0M3+iTwJNkQ52AxXprD2Ob9YTTswvWGHiFi7cYKD3yMbI43Sg3aTkHosaWxOAZs
BpLKbgS/Lz1a9PVNigz9h4wxdQsYngmoPYhoNJtJyNhJGYlsBXFtqYTsvarIIXSAaAltHHiI6Cel
aU7C3MTlqE7ASY28o4fIgSK0PiJKG4EJJqvRcc1lnCzw7SnG/HKIBaDgH3sRDw3YHkIKyklDDmAK
jSSvQThpY3EfVeiYiHolGsPAP4FCh2x+MVOoESCK4BmA/kKBJuqZEKRDihQGmDBXsawf0HNUpWNf
OSlagPAldhdIcFYQOmLwQEvAWh4w3uko5KtRjKUCKFag83DWgfFjwhpNXWJCXBPi7skOBPveSQtA
6GwABuHLINntJTvxkqg+01pkLBGMmUDKUKkD8h2l5fu8Q+qvh/EqOHP0ZkCsFWhMWJHA00LiQxei
o1ekye1DvyCVU27QNw5gO+ckyKPJfcmF8MJAqOglO+yC345wFEJBEuVADgTLGHl7A9GqDPNOkcQ/
k4oHVk3Mr0YMD3sAuD6Dej46d4qrIzzcSixVBAEsGWq5h7wpUERsKMsHLTuDgknIsKWjdGEBozVb
SFMsCMm+FQ/JYc8hR8z4UmiBh0ot7HA2PEJQIZIaOtqefiFA34lXj6RRJl4uJQddSm5HhHSYr3RK
HgfJXC0HNmIICeHvmBR2KCvcRr7ssLTS7IqBOtHIWT4tSqccocKWASVofPKlIwIDKU7IOCbPUVrB
93Eol9ApxY0DPNIIHArSiWzhqPLQIqxgiFqp+zGBbcmx4ks+zu4SMHgweYgwwikGxMNSdqK4xIUO
I3g6NMsC226ScSeALsTBvsXDMFKsCQp3bAPPvD5B4XgYwN4zouHBXIaaftCuOUZBE8om0rGh84UC
Op79rVI280koydCUB2NSAECyAVsACHisyWbFQihAPXE5z6UfEvyIL49hCrHnnCX0Hj4is9OJVGKS
BDAmUbXEUIELAyWK9psYWiNjbjoCkp94L8lNo9WxQVWNVUyOg2eAxxlAJitlJKyIx9cjyKoM4coO
L4MUZ0qGM8W+8oKdj+hdpSh4tWkuLyZTQNlQYwqrD2+OsjgguSMpEgSkDSTINhY7KGNhnOG3o/UI
MuOIdLCswbACDX2XCV1WvBpOFHnOWJAm3QWIZNYhjZ6xoAL9KVGfxq4wKg8YSxkmJjIfGQ7ES9BZ
B5rGBfwdikwV42TEPKTC5ZaQkQY+AybGUasCQRZT7CqWP5EpBDsyI9uRYCgU5GLCHZqxojYj7puV
hoaYB0pdIDqwzMoS9p1InSEoUTFxWDUXWjhS3yScaPKvZdLtDxAIEDZRUqVSSkgOMoQ9AJGw0rQO
+x+wlhT9S6EeYZpZmOd+9eV0ALDAUlFNqQuNktqI7GyQusQXZFL8iy9Ls4Cv8HLKsNcYyhZR+wup
C4UAZCAojJhh0AHsFmtKXXgi3P/4ODjf8CxYx0hJ4zycfMSz2BhPM+TsMnYCy6FNAWxxjCOUKrOy
FNayCqFlMWdJi4n+ZdDdOM2kiAliOdNy2qGwpMQZogBYFkpx4HNpRKZs1oB0MURHPrKNAJZzeOys
yLAhaUZBBbMIISN/MyucPZCqoFtxnARpyWfJGIiSQKnZywI3J5qzSk1fTCmbsJ1MyppQdgrA5ZlI
JiPNlBG2B3oOQjomtVYpIf5fAlcZVHYaUixFYPuDSYY8mA4NjthD2B9EFNpZObdIVWVAuKJpLqJm
QBvBvjcpy0tQfp9ZWQmMHRvugQRCsxiFHVhoR0sxk2VqVHEbW7R8SKVRpt8QOcuOXCEnDiMDXiDZ
CQGoMawgkS695GqjBLZMvcK/J6MLO9VGrLRgox9FVhRasjkTPG3JC2fMgWU2sH7HHEoDMKRUrFiq
kQ5wBE27GbYeErGIPeA4sONbJmqYTQ0zNrNBXg82SkQ/PiIc2LCNi/+4YaYtZ5jA8UN/uf+uiJoo
C0HX0gvVsSWbEAEVy6yOfzQSeGYM4mR8ceTRkAwFipIWPREnmPAiaBZkspgxTry0jqz0pmPnZ9jU
cjDAFZJiWWFFxdJ7zoLxGnLZSN/FGPNGSIK04ABOEg6DYl8ehv65LI5gNb4aooicB5nO0q/yX9z4
EYs3WK0htJgs/cgIlsbOh7OiAZhLpMYPHSxZ5a5S2flWxqiQIg2CkWbZBiQN2PlAnjo2apQyLNLv
I3mrufPFEhTafhtJ7Zsh5arizjdWepli6g1ImYLVDc8bK4r4MsylGG2mUiWuohFXETvAsNVLTF4b
bHUU/zOTivd1UtkFSxVMviTYQBZZSZ894wS+aJh491sGni0KOmCkgEwA4UEnyVOU42O/JmweriXD
a4UnGRSvFq6MZW9JP1aiamxGnxOl5Uyall4P2eCgyMcEWyeHDw2GScwDLxKBe9C1AW+WOuaroR+R
vQWxOJt6wQiLRIcZdm9KKWd5fSruJV+YzIiZ2Jsw9TEx0FlO1ADiTDgzKFxCftChoBVnBjUm5BGI
eWbQJRv3Z4ME+Jd8Xv9vjrYbClQQuzMZW5QZdmKJKUC3edv/VkkJ2osjSArpCtYomiiKY7hFKWxG
APoBeofliWgS8gARGbJySEshnZmQlAlmhf8Y/24D5B57Gr0yUZiZ5gjaS2L2tiTmFjk1BHFj/gFj
+NoJ+xfropR8+Am9ljjHvmUoF0BDJ+gMlK+wlYPXSUQ+Y/kTdhpzOeBTkb4BvbwE+5gJSyUzSlxn
ItmXyHtAyAXAM0IrghhWccoWRMjDYY1ThsAlLxcleO1YM3OVMSQO6BtC3XgSnImE9a9amhxG6JHl
rVvEtolVRLYGWCZLakcSwgH0gGA0vVKXY3N4TLsSqiZFPkt/PZxdjPE2/Du7t+RI3onnUFJPifpw
sIajBScKYGEdsxAESlOn6PGhgfFj/0ugwwXCl7B3AEQAvED0q6Q0L9pml3RsSUanTFqOKrQOxR5O
5fuQ4TWE/Gk+D5x2Ft1wDLOyCJoMXN8Je9amRUQeRpJH9AubA6IIeSGkLZkiQFVCIsSZ5I4tffv/
1llBeIPhdYRqshx6DCJ9icWC/ZaSoIiTr+AQYe8jhYvWhd5aRJNszfgRLOGYHHvIO4J+OSPZJgKo
7AJBX5IAFulvipr/jHk+CdqTYgbJafK/QZPjYTKhg3MEpiKojR0KzC5g2Ujwo8wOhkqkHPrGm4wu
PIQ1Wx+SohA+CeJPkVCXgpMn1cgHIn3IDIU2Qn9Oc5z97NgjJkNwGua0d9uxv5SIYoC0oQO8NIhk
nzkiROjBI5Ke+P2wzcx2bInOc5CJKcngc4g9Q2MCY5tknEHUJiekWsK2QF4fGTlEH5MiSS/DM4Xx
RqHmlWd+pg0i+zFypAkrw7zBDcpNanjY4w6YdZWSOAlvEXP7IXqKiJVhnzmksVFDgXhjWoS8SBra
TkXKFJV++v/S7kxoW4YG2+hHlwgjtaJ1kVIUGTJjAItjmR1FtA69rrx2R0ofYbeEksiyVjUicxiU
d8KsGzxmyGBm3ZAVF8RkIbqvam5K7F0TcuoxWycb8hsl5BUwYS+n7NYa08x2jDsmJH+WzUxOCDbF
kL2tEtaWqjCmNgIQCEEcxtJA74vG5bCHbOwfHQk+9GiFEa6l5xlKEACxgTCFFLPSm9uftxyGKKsw
bN7kqMrQHhlGeETVZSnDEOBDdRhVF5hd0YwJsBGQJ8EMwBEB/gDC3Ya2SkoVbbMwHf1KGQbl2KUs
8ytlCEnEF1pAzBNFRm726kbROaQe6kUMW7qaIlwPpYGoK8rbEiPgcWxrpHrQiReJTsSmmOfG+XAk
9dRo9YFxTKoi1F9Lo1+4ZMCUAAqJB07IEAHArp99mzJOgU6doKxBwpU929iKM+b92A1FI6ScsGdN
zMMBZErAOzE9BZFe+uX/a4cDnriYNbGVgklwkKClN8wO4BbYEVsRxwL8C3PDKCxM8vtPOmZrqnmW
+3NrEBUBaZuJlaNCaTMARrDkXRKACI7a21KtOUFLQP6xfDNjUAVlnoDt4nSQRoM9EjKevTSAMaB4
ePbQhSmVU4YxWo8QCOMElIEAA6ssHY8yuhXBtCGEBNBKlMrBloHSToQujmMv/si5ioOQptLDmCcj
46Fkfp38ocQEaf8wzPZnRF/BnUG7HniEzKsbHbqkW6p+MBfxuOGIKyl44ZxDiINoApARWJZauo2j
Eptd1VXelJA1QO4IpkwWi6WZBFNHoWidKS2xbAwPJzLttGwABsK3kJKb7Z6L8NSID9CyiWWvs/c6
NgpeFk6MCmMYUKU3Eg4zgnxiiWBpYDph58AQws5QrMYSoYDPx4k014Yh5LxwABIUZiexinKWTSz3
JdKK+D/ZcfASeJZNaKjlfRyeZSUILhCSJ4ywZzSgFezyUo+3ozBmtkWOiTdGM2lQ7sXE5Gb0LAGk
SQNtPoByLJkykqHJVBFhfmkS8AGWRJBI4yHH4ITwAa0jUbIK8U3GEeQsITG8Da0CMyewRXg1gIg0
m/UlzDhjjLQBEkYGlFLwcyOpvExhhxF0hMpOIIkF25aSHEEDe6MF5ce6TODS0Xgb5ApEiznpm8D8
OPv3MK1PyxwUwsicEuMoFbU0AvHSpD9AusESNQRvHjRyiKcpNnB05HaIyNWYsFMxeeUERciO00AX
IMWGOtNMaOZAmY3bgUdFk4tdwGY05BmwlkQu0lg6Ft4t4grJq4U4e0zME7JkWvpMEkyDSQdfF0rx
2UoJJg/EOKC4KWo6EhblsnAJpdb4fiMkuFKCpMmroZiszxgEQQ2wCmk2Ph/qaCMBy8XQmSRMzuUb
KyBWkGRhB2E2EmYJiIdHFtSxVzwBYXh5ADmQFAcGIiY3GjjtAFsGW6GW9ocxg2whxRoJst8FfnMQ
TPJymwRqM0Gsp2TpEEwsvp0rqQJ8DLqC41RQ1qxkdKydRsu02AmqEfljB9A4Oswn5LUwkS0iDQ9m
AhH0rAj7iuhE2jKaZwotyBUKERVv7kgEpsUCciHTjuIq4idwCAKrqZZ1ZOIe0GxNsAmRY4jBeNMI
RxKlHdj1gO9hmwAZrmCjBFCUkSOF4kTsGnR3RVW5UtKPi8XLpL8xkuwEoAjkuXyaiEhrJlETgXQA
QI7dwJbTpQXIDosjKwwx7DROYlYoIg5RCeCET5RjTh2KKrSMU6m+cvLpBLUATqoakXlgZR9YtHB5
xj4bOaAIgbBwiJyyqC7mDkcmJCO8LCa1A6qMwVAn0FvLKmJg+glPhQNGrGNC8eYyof5MYxFvCKDA
HseWN/CBmYdBHoXCjPEVxLKMXI08DFYmEnomVAQhj6PBkwf8ACj1QSzsLGE5sGxQZsr2fdKfgAyN
MQmIMobRU+ofR5yxkSpVWvlIWaHCGnlhwkwSQipYteuPO8QBoyYAevB4x2yRkMJi0YGsNQJhRcIU
GKQdnI+UobpYpCGvT8VpgTQEJoswaJGGmLuM3bsEQO4VD+klIJSVlCqicYDJ5eGjKOGFDscmR2wa
ZBzwGgh3i6StAOKEJKpFGV3EKIkACwOrKskRnPDcIfsHQFca82HYVYAIgUwuh/7howDflAHrnOX4
ZMhjomAM4DKCShDFtyxhwN8RY8wAWtQprwemEukWst4iLQG6aqSgnGDdWOllKU1I+SvpFz/RcKBg
y2XSqgNwrpjtF6203ogcKxrZ8B6w9CBfYta2O/KdQPihiI+crSyDlZw7EqExaypSBr0z4tjlejLA
whgzlJ0QbiT2gPxhTFgJJSvrDGBvSxrXovANlnEkaV/EyyhQUPhGI09qMMj8AXMLshbxNvKqEDGg
2C9Bircp1nBbK7woBkoXuWhsWzTVg6KAUke3Yih1RXAUoHQpcbcpK9ksd7HhU7IeM+OmNokIdsm7
AlThL4dTa5m2RX0si0NxJJGsZ4gkYxw9ZQGxZvFRgkJ6Gxoww+eFG8YOIAL1MqyQh2lp+fVQzSmT
RZa3h71DFhNjZVsCe4CtoqUMD3T1+VLFNGHvCJx4dnSD/LIiEVIYPLC74yBBUgE5w6Umd5VsVEvx
BBiFokAgJwrMcoKqtXTQIdZUcaViJzgKh14dsJMANpYG41xZOOEOPBbQqn4MQeWITMLbkqTOZYFR
xOlA9BeFj28t63cULYMiYYekFniwshzhKgRfISqaMKuHBH0iKBZE5im8YGo5gasxfJexSi4RViyQ
ETM9g1qKSNCoNhXsCzBTKNlBGYAh0kEK/QGnALAQcAv0+PVWK3LGsbQNpsFkIiEyRUWaYfWRXw+4
+hmUDHIzwDOwRAFIGqA84ZJnUpOHxYwZ5POnDHE0Q7wejgNYzgzbwhsGBRFqJPKGxxcOf0ZwAFJN
7PwMpIKWpo4ZKyu11KUJyUjiJ46gKkQQ2Bk6ljo4pMAA1EGtoNFSx54qAQ8gjO0IlU2wd0wsxU4o
R8bMsiMkJxLVY3i3KAQ8BRaUEZ8Xk8LYEkYRs8uuxNyRX0KFRAaLNSwM4MhkzWR+Cq4hsvkI0wbY
kcSBDF4OtVMo36CkypjliRPhj0DiW2eySUDowiI4ZkTiwC0oYAHUBbHuFGg4rDNRyRH9WaMkY0p2
EGShoMFjISMBwNMQzsHLZamcdM0Dsi9JCPiEWwLstNMEdJIgntlh5vh0KDhEJQG+nMXWCNCm/nIl
zjlK5gBWNlKB4L8uY8cmpMyEyiQi0xirKcmsIopXM7IgkGrUe4DfVmqEETrQOZ1KT3FETok6gZEE
GA/iKoRwlTqBO3yeIcryfbJy2JXIPSWgRjIBT8MRPGmkR6GgcbXFHg8s5VIHkDItaRHbQR9HHLjg
ELLFNRAsEOPimDPjj1iLk5IpAFVY50ruP/II5yAeonwhDXCDEA9KYjPIzLD+T7MOJwaARYjBEmKw
UuZmHTlyUeXKPYPu2SRPBsovxIkACkVUnU1K5csQxDAkCc/kXkhwsiWcZoYMGciI/DGJE+Yg5qFD
DgseLhCKloFiib6z7hEBHfhLCJ8CisMQAxRNxj2F8wITEYcZjLmJVOkZppmZquLfExw32L8SH0Rt
qexY+TbHUwjlmvFuBotqhPyWoTkjWe6UARE5FzgvOBeIffnzInDSSKq3Eoo2xCqEkxHBUkoPUJ8h
t4Xr8Ti4H5hnge+GaEOJUvHYkJwH16MaBa/H0JsVlJW40cVPo6krZFdwS7KNLMdEY+BU598GoV18
G2LHVDn+adB/OZXAIqFBMNdZeEdZyJw8fE6E5LxMI0wK9MZ4exDYYgxZyLV1ApOK+fQZIzf4PJrs
kLEyEpgWS6jQXIEltYmEwYB+BDhXS/yeIUInEDTgiREiBCssV4chQzi1OaDGkOZMKAaA3bWsY06C
OwAoAFv/Oql5QOpfkdEyZQkdoASWNHIgXjOByQVbwyqAVROJ2QE8aQJYVZFTzxDfILgCJAlAn4ud
AuiJhNoczxSjstgRWCsl5MAM3QEBFUsBB8Ke4HrFMWFKG5ysmFuwx0VCaOnnlEzvaSi5dCwV574A
7I5KA2xjOIEpjAGUQKFEK2KjUZ5Yw5Is5hIFpZwojjWehZxnhmOuK4gmWKrGsnag9VKyXMcMo0BJ
kPIJl2ehXFh4GGGFG86QYUEY2gCyaID1ZglBULwcRhdrHVLqHJxNFIh5szIHDQvHCSTaoGg1Rury
2A48DVBE/h1YLqDxLIMT7B6ehjr1VArANFp9AoOb8GkRe9XABEqdLcQ2uygpqXiMteiYVKo92VEB
wW4V8lIJCfJTlqpGCP9CO8N/AhEj2u0Ss4EdpjOpQACNBOKlJL5TBaVVyH+rQYERLQqCZ9TTg04P
NTboJYM318IuynFCxryEcX1rMEN+ChLpGW7J3yRQEmDTbSL08NoJH6gVJh9OGSD3Fhg5Ink0TVLL
uYOJIxx5lm3ZsVtJ64eIu6IFFHETMssRCc4GGcUEBplz7EkAOs8Ezh262yE2hUkFgQuYX2nDIzbN
WHpOM72hGIsH0FhboRlA7JoBN1JyKEb24RuzlWIsmYCIrRRSSXcoKUFiwE/J9YgSgiIQWyNRgghH
ADBFvou0o1JTAUAXns+g4QOEGvC7yHugGB7GE7BvKNGJpS0kol+YfoeWAOghjFaNsBjJOZwwJopO
QeydUHp5kdUWZ9/a0JCCYtJ/ANA9WFUmYCIzou3RDIbpP0X4Ez8NGYyzn0pLDsUESkI/UtPysFyu
yJgiTY5O//iALSnN5QF7OBYdm8VK5NZaaYSwzcPtaCtEAf4w7gFuBs2YipWxFYgW8NpIBSDMTT3i
GBYBiBlbDfhqyDe0xcqkvhFRDkuxqgQdLvYkJQfMUzCTkXkSPKqAczOzlVI4APScAZqGgwYfAGEH
J/T90p4hIfoRRoPwgcgY1qyTlFQWhDqygWArTYSqhDFteE2k0/D7CIQBJJZhezj81fFRoFFxhkEy
wEfBd2MZUIwIdB4OFVmWLEnUYAdhjygiTLGq/lVNmDmwUSDqjM0GoCXcfXQAQ4A+458NziRqbxGO
wuInUuSE4GhGuknpkwEMHZ82sWyLwfgSjMBIqKmBeePjpMLejNrOjNUWGdvgZGQykhorRLUVOaeI
xhJ2aKwMeSlNDjSbuL3/B4lT1h0Bp8/SUoS5s+BA4vdxDnVIgL6DOwxEWhgjOkryMITynGUg2nvi
7EDEbA0dVGHGQjUjohUgE2OsLmFgm5RY3qVELZEzAc6LmKwROwVUaDqklBg9I72tZtSVHYaweOxV
ltBeIVUaW1qJ6vp/2nsbOEvTsrwTBMEMwUVgo4jBMwVINXRVv+/7vM/70T09DBzGmcEGZxkYFZFY
XXW6u5jqqvLU6elpxlEUSAQ1a/iZaAhRY3bVEF2XZP3Iz5+f8Wv9WqMYjDEQjRhXJbsGds2uX/v8
r+s5p86pqu4Zpsb422SqYbrfOu95P56P+7mf+77u6+I41t05FeXr8SsR0VI6yuZeVGjELYN5FjjG
3a/EsyoML/hyE3O7swjSyzkwJLc3fXqvlqIoHf5RGgabSpJL9KiVSdrg6hN5LSRuZFMpYhWHdy8s
ZiNqhZiHNBt9ws1EHTg99c9QVZ9GAxNCV7tpkAbT15NOQCcKd5HYN91HN8I7xXtC/NLV+b1NKA5V
HA/fB4pSCwWP+sakTJXaKwhtzKRR0o12A22cRgWDDfnibA5U3UbLZJR/EF9wrUEbJZ5UKE9Ot9bS
eGnk+XE5ihXEpdoYjVylMa0SsFKXJ7EYJPzbKCZbSyi3UxSDY3aQiLOwQVKMtlNeqVDPmBdGkjyd
Oz3iL7LM9B5EdEmQF1XKGLVKqQXXrqBHWaUpSdFVZeMV4GwR+CWzNoq6vpAPSQi57TA/pbw8jKeF
iyq5OtjWKAtUi0Gp1/JVahkmpSRbDJNsDrVhEiAfQ/cS+jj4/Kh/1jpSeuwoz6VWDYJ249QDxy0V
AQeoFqWF44i4mbe5HqZHtp6vL6wUx153gsWc2Hh13LyX6nxo7JuwkhRNTh3yML3A02biilpIytYY
baASkmGiDzvzrbAu5fWnZlWTTIlZd0qLLsFXwxsjcYrpZ88vyG8XzmkpyI5Q9DpRaHWyXDpSz0H7
clMFh9pUHjV5iTTHQ/Cmjg1I0VsrSTnXzlE32XIGhHZZnW05TyuZNn8u9iiMXWlbTpCuEH4pzSq7
N+wVe2W208upBVRG3isxyzreYxBYrrhGL3C7ZmglrHTpJDztSxklSUdVrudNKIl9KjuROeglYJq5
lBv1TfpbVpMsD8eiOsFK5oCcUqNZSIK+BX+k4ynuW7QxJufnWXGbxSegDUStzbasMCWZgJdVsg4i
W73WK7nZWsirk/crnIDOrkS9ZDKiVlfTEka6mBBA1Wq7qHrWPm9IyIQDq2ecQ85GYB2JkOBeaqQf
5jVFrUGBfm8WI7aOuo4qgg1i7yxLRwqD47TKybYJVQ9rBmOr8Mu0xo3Qx0EYdJXpDCVPpcQ7jPCV
q5Kzx0QhuNwJBnwPbiQZh1p4AY144QNqlfGoyAEZGBkfOaMUmGJMLF/GSBe4vdZ+lbaVd4MtabL/
12BL7B7QGFXlPoDo3o/vmUTckhoMUKucJ1V0TV9djokDTJgmXJz8xzQlsS9lGigt7Cowzr32/dQW
ssOvFVeWd99lshoWlWhXxkggUIfC+bPTbGUUIhmOYGRQT9klWUnwmpVVNShTJbhBFAL2AwGRSm2S
cIUj0Ya+HQqana4OLFh7HgtLcnXhvEWoEzsT2oMSUkVCMGAiNq7TVfFV5R0OS0sEdknRlZo7XZ0l
qKu0gQRVEEmQFbwjliodpl4achOVDIkPrdITMmHYRoGIEWCLXSjziYahorrqdXGKfprShRDsWmvj
wVR+CrIpbVppEKmSgoTIm1OVsxIjCrlBar9TTD5dZB7xcbM6BXtqj0xZRef21aYOG5wGeOyjXAxe
qdLeuPM2CJeOpiF2SkPjv9d+W5DsUey3bf7cjxfURL3wP1G2vh7Gvpzt0VHuYW9HbtFys96dUdgf
RbJYD4UZpOtcn6mOJSUTlS+LQnJR+BghZwGwBuKWTWivign1ieC+mA30lwCK8b69qoCGig2od8ye
E0F16rzWQ4K6PK5DCqlN7xtrAdaQ0yViydCgklZKW5AvLM6SY9PoNPJ4yW0GKKTJW5gYVygYvNoo
giYI1itpvUTV5CPHY6Y2Ew9ptwA3h5hpWwUUqs5OMZeDapjNCCIvQD8EmmFzAsReOhK9/Mo6GOqB
ZCCEJLXRLaQ2wVaxIRdxEUaMOEQ0e3MtEb+ocI4StVnaUbsKTQDHC3qxZgCWiAoH6C0r1xGzVUTl
AzBEkAZnoXWc89NAD1OSNsBRqrPqBQGideRk1Fa0yQgxyZujkkrKJto0Y4/EnkM0hD2NPseuDYXE
Eitao6wAhl/LFVFVhHRCo9QigAWEvURokYFnbJ1DcAKXtqNgHrRUDw+M8qY4zYU5aMl0BOsv4mdY
+shyB+xbSqWbh8g04jpIVTVYHUFwp15cXLgnZoRKO0EtuegvkQJn9RB5Gdkr8yhrXAhlUuDbwHHD
ODAtElgaVnT4RgrjZBlWU7IUVHQhBApmkohiuWsFr+XZmtYkeUUmde2bTBuX270zR4qwUKzvrTs/
s0cGQdt6xWoZVNDY84yiHqWqSSpuCzPkMZhvIL+BKNDKeJDIjVPFyT6NTmpE26B2ZOWDNQIKntqO
FvOpZXmJedOJvgpZCCE6GzHktazarTGWrBStiFkyBFNJ/agJofmc1f4isx8+LAjJKNayJIfC140F
WOhmkFotu0KwMMA14B+Loviwz9oFHUv5u6tMaiElVxzeIJBKa/hgpfBmenizYDP5Q3ApeSE1YdMJ
topyDvCWJSWouloLnAYfki8VV2R6NMpr2TeQmUsN1zQWAMsRSxgv0DhnBwnak4bkhYPIEXwcxQ5T
mV/D23VZFlLULYsS4PraKqxtb7lwWRagJWCvCaehL1SLw0KGBMRIK+QasYGgxEatYwqVKMAkaY9o
Yq7X7AXNCKp+D6oUMU6OiUzYkU7EEyFKTB0j9Hed/Rt2VqCo+JyQDnambIyzY2EKQjSaAUDVnARD
qYInZNMiKu2y3LY3paApSmvh8CR86+JM6D1QJuJ2wFYKqYI7KNpnvg5sMLFcNYVI7WVEsYbAWGS2
GNooLwmtYZ24smwygYdlYIup0Kc2+40FLXFgCWzieJGBcRGwelZELBxXIa8ZnUZRrz1blGPMkE+b
L8UeoKGRtqdkbBSbzq0NvNjcEWotJLGDeVymLJG94HuiX6CnGeKtQTYyjCqO741pBEenPQxym0S0
hWUGUcGwSvN6yARCQqttpoSBZCl9WJl/iX0dx1UjZrFa1VSd/D8wp6iBtVOEazT4U48OJJFyK5pK
mopmFyyFDxLND0gFDZtGupSimiqs/JnXSJuOQikLwe50c0x8FAdcUeZni9aaQBKhbawMKa0J+kHs
5LW0J8BLasZ1XjXFhSgv06saTxdFja7ToaDC9GgJriUP2aowdbBoVR8DIrJCWu29dsOkjsUaUpje
XIlwOEnyyALPoPJwkSTD1TNN5jWKwNeCo5Uqt1ZSjqRfmem9wfAobWrqmnaaWK8t1ckGn2gW+XBF
dchsq4Rz4GLrXE1eNL5cYfIelj9AVIWAKqog1O2BwfJYRFpI4mLCnEmuDNMAbEUeX9l4vFThWMRg
LZgEqVtQj6SvGxKaQIGo7IYwk22oRANbpVUhklaaoTYJcxU7RYcAAMLTUGS6ZKWICarquBV2q3YF
zRCm6La2DinFcAJY8NKAhIKSik3IGI+cZO+cvia3K5rNyuTelKWX3kILuoMCeGnaQjqQdi/FEa7+
IjxYi2+4FWxp+q5BT15rNMCkEJ1Zh7eF8ACwCmk6BCWeBRGpNWBrFTI5g1vlm4HHFSqir4Q/oHSO
3oSWh/YnzFOLa9Ml863BLpQT600Fholmo2M+UOKPY81tCsNYpEwcYEIpM1dTterCytrdK5264MgO
DdkSxteS0TJkorW9qc9szCBWF87egDIzAKV3EK/JRAqKd2Ht/JKxdMPPzahjz0+zsCoDwvyUSpR4
N0C9EBWC4aO3bkktzadGyg+tEHa1+J8lxaDeLdXbyBsoOAdYtAvmL+lKYR/YXpZFMAVbtL5lWTC9
g/l7RFjCQtZrNmchmt7AsEokD2UhUKthN8AxOYbghAGg+wmnZJqzLp+fp7cw0gUhBANbSpWBisfM
MBvJN9Ri/tX9pD2Di9LofaUZAidoZcyelCiCEn58XKlOVBrZmv3WHNF6bDYjCbYQ0te8jtLvRaEk
CnDQ1lnRZDofLQ9BQrqeMs0WwDDIb7uoRukfBTNxf61QonhjLco3iXw0MhZFa+aYkENYrWUvNGAr
oTYlU6D8ZRDbCi/YKnwm/TQEfYLBhOK4Rf+njAIT1lkOSJHPXjEPHXeezW2fT++zHdLHqI9oXMcs
HlSboD6IYZQltTd1pbSKhJCUHAAMUelYoIdauh4q3oUzRmCiUp8rMKtmlN50EUSEzLwyv6s6bcj9
qiJLdmAV2LNJAITkYysrWev6lvSoM0+GBEOCn9+6ZmJWlaWj/jQdw80gw1hKlQfmk2BkpRlUBcXD
EnqMkrWqhPWIEqKBaMn8/nHaOSEbP7W2sM6CObTN9PqtbWld+/7B9qOUNBQkjL1saZCyTdDaRJlb
qddD3b3OGU9rBNUaZK1ql9k96WFNMERdiN49q9j0kmOn7Ypuxj9E08dMT4QJpIhIrw7kxgibRuag
klvEuuiuoqkNwqulngL6rpTz4KZnnFqZQTSihZJDsuvWvSH3FY0v7m1NBBONWepF2Ce3vC6PM9HI
rgeNDPHLO3kg9aVG45hpQvWDrEVaZhSBt8iWrBnh3UKyOrXiPqHNuhl63EoxjE5iMjS1ESZtm9We
aq/3CM3KHrS9YKuQxDHbpI5g3m2S0RJbWDTdx40XUxfSm/OjSsOKyGBVmTyfcBFQoypkhCGYTi0F
weKsaZg3eE4GZ7LZ5pBkUeP9pj4F7KK4QDnk22yrQNwVQOvMai06E6FZg7QPDDPl4vYTAOyBKcFw
+kAM2YWRJKJbCQpFl+Lpb1Uo35AR6kK+V69i2r4z037X9eeIaSLVxJulfbFKfIvGZCnSeSgzGhGz
hjqBJZqgNS+ofwe8iPdcGmiqyl/hwnJFMTkL/GmINXR+q1A4hOsS06WymI2G1gydLvVjfBSepnIR
W4vPyFvCZUFhF7i/6MJjIrgct/ABEHFNh1RM6XJB6hE6Lk2hgg4Vx9A0qaK3qvV16DvMbFOJNV2C
pApOVnq6msZCZYdYgCg0umHMLLaA5hikxNhJYvC4segUNlclBDO4IACtwO+grV3rQsAaB7t1ulUZ
AbUOgVsI2siq8XmmSY+9087sdHClo3TWKsUiyOzFXCPDTolAExkFxXjMpMflyAa3JtcfcjsR9KH1
As9jJ7UlDsmKKAlQzT4eMkmkw46HDfKp1kjj5nyZLFIocxxkGFET0GGhTTLQJLat7MLY0hAzVwxG
dJjpfBWfdn5VmkJFUd6WKSRfuOSEyxTtMNauxFB8iAh3L/BHK31BHSrGIowRF8c2ieIUkgXuVSqY
VIjVK4o8BHI/Es6pGaN5nsWgStoCCEPQxQnaqh2IkkhELfVSa6UNepFdWRRJp1WtSfZHKTXWkvgO
NHtjAGlbmAud40ZSyI3TEiT1eXrE19SUrasZRWPaKLwvGZJa5cWxNfupVLBDahpyM3QTUjnqRpNU
cXuQamRB6qwwnnpiKAsQrAguQWeylKWBpkrxlCJIbB1VGYojQDDXQtlFkhWsyBJyhnqtNyC1kTJD
pTFseHHvZIdUOmurdGvGQDhAyTJUdiwitTlIcDuYYFKPAB2pTEqnSHUjkj43fWUgObWrfF14fyIH
JEYWzfpjsEiQPgEYnVolPay1EsTl1rth2Zh14pCeYhGRSyWd3irdI7gXo06ES638BdLw1Ek1yo1H
VehAJ0CZqIqRCpMkBEvhmFgl2vLrGHqEtExUMQtPNgLnV6YJLqWQZH4oOXJANaLsPiubuP9YwYin
o6WmjJ7JDlTaxFVrW16pFGAyGhlmyRbihvYy49IuEuyxth3PYnmQ4XIMKBwtPqJSIpCwhKNuVkUL
qEJUWbBKVCq4h3geuAotTdlCqR1NUPrR9TPEizQfe12MbTQDDIw49YzQmsWpPy+gl5N6PCrTpDNg
s3XJMBURMpm1a+q5NnTmndMR0BZhIrXJUdFMpRQiuFFRDLAidGbU4Ji9GKYmKk3VKtWPJWrEBa/9
rewYuFapUWIrMEF62FqkPLJk7B5cXGlLpuLKUtQFXJ9l3QWJlUxZrdpR6E1JAUbp+pFFadRuocgV
er1NQ11ktVjmKu3auWwe/m0sDQWFiHe1svG2QFI97rGrvQJIyPVBI8jbSzCrMvw7CmVsnVBYEZGK
z6LNrLbMB9xpYTp6WZqgj9kDYGkczUISmnIbJnsvTfGCwlGZ3WBxBmpYohQ6I9V2LUqJMYcXNSsL
I6fnpu9xsy/U/AqnTVCaeCt7/y4fg8AhBZuPyRV1EnAWgWQfINmq2Z8GRUlIsREhLQ37JnCPgjlR
L8K4aU8KrEswGbPF4PawtCiIReyYYlhqDFy4PmRr0FXeLvZCVeA/9Nou4gBBSypFMykbE+5ygZOo
G4g0UKPUKDZHaQwbfxGnV/rHUOxBhbcozIogFk3XirSCH2FjWtOeEqkXnKLNNJMDUhhd6/opgI/U
gnSSFqCRYNuEV9islLhblGuBnyFgpoFQi2yS6q4oWtpkH4mP0HYDIeaIHBFJStaUXbmA+WQR0vSX
GLq5asmQwBnbK0TqUKtAKmyccbXS6qhYf2cCSYL6YKd0tUrRMbKVuNlcLi2wQ9dEtyLklkcn6uXK
fJIE6bTElyL0RlGAmAkdgtCA5PLIsIp/Eu43+qkAYBSR/WlQsiDmyeXNX0pAtowmSlfAV9TvtTUh
gMUjHhityKhQDjOIbXhrGHQpV6FXUDQiq4dqNJoSJH5kkMGEWhCS4CnZc40fUK2IIKoYtFZ4D4HY
StnXUqEyaIlAtlJvX5tvlVnSh1xDxVYHam8QCyqs5XloztLlowU6Q8ietw4PKpxDkEEB81qCo0oO
1ooKwlwiMQnGa2E6V/EEM0nJX1WiuqtBoUlKD3E7NivKp5vNxrAT5iQG5MAUP6bBoPJC2DMsQAd1
WWfAoeDQpUoDQG/72JUYlH8FofXMjUTFBMetCzH62o9OwQKFEV1WCWwNMRL6XoBPMzuZtzpooDSS
QggyEJW8ut4k94wQEzJJTlFyT95nKTRd1TbNlRHsUpfkYdm+Fe5H+BEbhXMtrglJlqJUDllLEQ8g
DPkLCc/UqkJRWF0506inVw0061BjX6aXVkHnzayoNm0wgBkRixKjYetNJRkH6br0QuPqGOtHZIOm
Dypds4gqRSqoy2nOVzK+Ki+1wQCAFRz1iXA7sgMmu0F4NQf6qF3rs7xH8q+HlLZFGxDc49hmlnq2
pK1IoGQqe6ptxU5GwzKhgQDqdABXZH+pryG1wp4j7wUojGtE4F9YB1HaI73sCwwoTRa6k32pagHf
tMeoKuuoVQ6fROk3udwGw95LZmkoqivxExsvp/IcaSH0ivVqex+dNAGR1JRGFClDxP6cqIzK7q0G
I/xYb8HZ9G8hsJTIEt9LbQBdZz7hNiOfCFFLZCZW5xjVGlfZfjBQpOuJ/cCKK5HscYecvZy50jWQ
Ne5Vb0SLqOt7eRyE3ARNJNKyOCePm03IPpuIximRFzQpN4Z1C6jssvhuLdptNkwkUiqqWAGXMopV
V9EpaYepJe/CWtvmgdQ5eshAweKT2ota+zqNCwPIa8FmKgvY8CzROeioqn5nAnHYoK3vDO+lthud
CFWPsTAkV4zL4VZib03D2IqJnW7RqCpVYkBUF+mhSNUUTlDvgtyoSKS9Gko4oNWmuDC0hlhE7SJa
IVpZJridKW077S6YgiWxQ5ab6FlQCiFbKGilVVdeFWnpUp8XIccaWTYLU+7KSMoXcDwH7GklpQoA
hS5HZE0OrpPprewbVQzg1AKYFY6dScQ1gB6fxVpBYzbAEvDojCgX6FFKbI3isE3nORXKKee3zzeX
dqsCKI7TtkEs/liA0vl90iwSKGhd4HlglB17TxtEtBSsRaXAJ+rVytMxADrr/8kv7ZpcbmiwL8Ba
zudlhGNnNyUCLYs2S0MPyGEwVr+HTBlHgRVX4kXB5YzRJAPMSMUD5Ng2kjXmWPlAPAv22LL4FoPA
IRBUMwsUdaBfoyUzaDXaGEQJX1f5R3QkJzq1mgap7EOphHqvkCuhG/hcJL/NeI8iybV/VaftIFKc
ZMhFSd1oQyQ9FSF9g+4Hn4zWCrxNmlHuYLDcFchN5plqlly92cgcW96W7SYKDVD0w1+m5tby0Ot1
2E+xb2Oa0jqiXq1l/TX+iRTXXk003yCa6LJn3KTLRw9VEvyFcLh5WaeXCBW1ucxaasuleksWDGZC
7S4bxXIkKRQNfC0rFxsH/PZWm1llLgrDeike1TYiGoqsdVkqzFFQ5Ric8udqDbR8lXI+hPpjnGag
CxLcChEq4wwUtFP8sWhds0JpwIGhfMyJ0Upxp9XWt0qzuJUqTafjUnzFrtvlWNG0afSl9n6QCDYO
PVEJTBbHwgpSUFE4wo2nXarwqB5KkTRa17sh0KnsUadj/LpWFrhTVAOyCUX7CJFkBrs2x+kJNABv
aER4DxYR0r7kUmWwudi+iPJ1DoWXveXeGlU01cZZ9r2oYMWpqHhQr5BaNJ5VTBBsxcQuh9vZiZSV
TBnAIKClTS53Bo/ZV0bcS4+1URmznSouz8YjmnOz7S2bCiC/yNzp5F/wwQp7T0IFs/+RSe5EdoeZ
wb0FywN/bZfcGLjvRDfpOg85y0FnI+WB+0nNO6im1B8KNzFOK2mo9w7EVSKbhCAF0tRS79ZplyHO
3sZ3A5GFj0bcVtyYOEHRcb5KaZ/UNnFacQhxragPIJczEZqJ1AEDAeBM67D8x7bOctPRlwOoIqbO
xrSg8MODnE7j3S4kcUAQtJklX3zOyhClgRCcQWUfEYMGjqh4AA2wE5CibjpWXWAzODDwj8vzF0yP
q2kDF2VtgWbJwcOgIxx16cAgydDa+5ZS2L0h8UTK1pkFAAcJDTFIY45jQSvEr+U+Dkvh7VthxkV4
0wneXioQVJnFiYRpJ5jasGTHVRsyXonwupT8Csf4yBR7SNFVTGXlECg4m1ShsnvpHVTib6xUOQkz
UgERD3OCeprOAmvUXxJUE1ULcDdpZAxAYhYa4nJZh1rIgmdEI5hBMnatySL5i72Ia7OSYSb/REGF
VYl5pXQLwZ2lGT8QI4LU18XdM6R2RFta8WliWtN8AO/cWHZRI701zi/NHxZhInHg+lqRHhvXR5Ci
MId6Ie7YKEYiFQbRmXj3rVmdijg9Ns1SyCHXtN9WPyGXIYI6OqS0TUJ3VOCDxUFz3CFYS45KFrpN
m1F4lPqcY0QGhxA2XG8cI6sjddOqcRKwb4alCoud1HPIW5Kn5AyBijOChe8FUFE3GrLwZ7bArzRk
W3ksHGvBCEEc2yhJ4asSYEdqBfk+sbcSKhcSujd1nHQdSkEzQZmWpYcVMlim1Cq0Nrcqp5byrpGb
hQT5qCRAx5mqx0JjNpJr6Mz7IE0QIiWdmK4q6PZ72Fo7nlJyWjjoENWVyqiADyX21ikijL8FtWxj
PTPtrBB5aExsh8GWLeozdyUwcqZG0PdVLYy/A/tjXWcuWgJSrZjtBGMtKD0vdf8gEdTUmJwfzK3I
+UQUpHkm5k6WpVLUd1qPaCTek5S7uFXJ4/tYWFMqG9Ig0LGIYElANKLyZMcAqiXqfq1VnoCXiOqz
V7V4VMK/1/PJoyKQJM010XEgR0DhQCcK9YFEEWlNIHuw3NP6vXlJqTsT/ln46FpkT9KjzAhiZV75
dW/EcRpbUnDBVgubLmRXELq3FUt4dDIH+XMWNigeYYoEGRvNFccxqy4iaKqGYT8XJGIGQQBDMwCM
Z9vWWKc4KJmf9TMXZ9ZxPa7S0nmal103ZCGi2EKeVWOmGim4VS4ob5XMb3x+wEMLhh5U5pTmPDUy
cbwmf4/kOfM4dvLQWFeZyHR1m2UJmcgSyORzsuWoLoTeHprAA42qXwQCYGoFF+Ip3QtsmSBXka5P
yE05ZLDLOPSI3UHARWlbb/WwNtNXNmRJGSHs7krjSkTrH6X7CFOO3lms3RD1N+K/7c1DKGopIeWN
6cE7wxB3YGtRAWjMhtIFKwE1WZMSRtpatPC9XkmzsmnlnUXRWQYVZTVSRK81q4GoT/2rTohF+1uF
GG0b1RjijpHs5zjErChUm8E2GX0lG52KiabSItolOky0SRUFYtfTuTxzyDE+KpPMt2c8eg7qoBX5
ZQbAFE7mdyHXZAZFvpnghAp4lFbkvCrDcBi2qnXc9I5gEcnuVL3WO67adTpucHQry55x8xgyCZEM
YumuqCVgosdp8OaYWlXmBqYpCZFAaAuLnhredysUkMa3Q2gK4mG2QviCbIs7dkidfUcICGHmrNpG
vmKTawg64q7RTHY2GJaTAJLQZnIHUdFHQ+tFsdTlWhdKLRh3KiU2Nh6YRdObNBqDUeRRK2BEVLlU
Wyi5IhXENqYpWLhkWFOmMzuUFCRlZgcHZvhxQxegaAkZUAJEqhaQDZtjjtMeWJXobf5Y5bNSapNS
Wam9qkJOcMiz2QxO1sfGBemRwRUdEUD1BB6nmGtTFRkQu59LghUYmd4Oqkm2zsHEw5S8UloTg8HA
Gq6U4YYcawbAmMYhinU4n6p5rRzKUryl1ksSoJUAEU4l6xC3IWjUeftH+op13ipQFgEvVKkMrRTS
ikHOS1OZvYSgozQSpEZl8Hbt8DBbHEKXsbRQg8IvrQMEfF1sn/Bxw5TI+kykM3g4lWZ3I5yCOyrs
CDGrxpAT7ESEjKyxiWVbV/aWKFbYgyiR8gSdG5ksfFmp8KAGGUPVV+YyLQw9qVszUlatUyaB00Om
iczcIdQ5kM7muDfyGPSUDsHXV+aZ4GmJfSm2VBn6ptixm7oRXsb4eipXsRy9cqhZSAQ1AHDOlYud
MIK9APaWFBKuhtgRroxqqFvnSGpzgURRVZcZ9u34RnCRRcGAJGdfuBZEuXXXuokAFz+R06OSGuxm
XHuuSFZvoi2hRtqhO942VJm8zjWLPI00lQUZc81yCSC3d40WtciUtyGfi14eATMiP0L7GCkQECYk
8kvKluqCnCSp8/mw2xGZ6gqXdKcxOyQw1upmRW3ZYoIjcSoeTxMzqXCjesmv90IwFdIRjeKyc1SN
d50KCyuqFpEx7iSoIFhCZR1jspI8jLjWBEHvDNgiW5BL9bABykuDmSY6R86GNlq0OMelO9Fkic69
UkIsUVTnSnrRnASXOuDJkxhsouU6O6Weh/AoiNtTIFPTOIiPMreGjvU5SV6C6K0Ig5Xp7mvxMEhP
XKFaM6DoeYhT965Rlialytc6BekJh9Ti97LWpvNghTawcNOo+Ijz4X9AEYfJLxk+U7Cp3AXQoyje
3Du1SkBa0VmomqjLlHLIWxAKlhaSqXqU5me7Tl1lKxQdg6DvXabpDEIV4MKSq+zAaXQtngKwUGEj
AAUWj7w7nkw855rkzjmZrk3HrcISUXyGvViL4MRVgoLi2t6y0FTOp8lVMco1nNIHw2oa2w6m4abc
VFMow4Ap7EMPIIphqlQpu2gNgkSwVMwqHCDRXGJunX1GiZbCF6WEUSNQAEXgbZ2TIZDAKWCgYqwu
yxEyDIj5QjIGi71momvC0OSplEeY1vNQiRu1SHNMFATVEtWc9co7UwQp4rxCKfUhzY5ptt2IIi2R
nYCwBTo2Mky91XhbRqGKxDuZKTZoFFFOFUwRrTswK467pwASRLxD6DVtbyt416NQ0jjQRC87HeMd
wB0mRfJGpYJk4KLMCntbsS4oym51CcnkRluF5Iv1ytM3gmBBpk6JH4eQCbcWvIytIY193w7Zt9dT
QkftvSoFJacph1Kx/EyVobiZ0JXEf0DOiXTWHCLwG5YyVWbYSD06FDauc2AURLLCzJUJPoh5wCPF
kOpVWimpAMFOeleFl9pQtHI/2H8AJ5OIvRfgIcdwvgnRZbSZ8caibVVQWoQmrUBxpQiFSkdtxekQ
tSvmWPIdeKXK3kKEjYpLIwUZtgmOmYtvT2FclQgBkBcZJPIcaVfbOLlrJichFoOhpURCHAb0kkSe
FbAah1pPpWJas+aYjIMgXqgyfUraVg07qXnW9gOt3Ng1ObMp2TY5a8Ilpi0fyS0WDAAFhfbv4mZH
fpjkwIHheNzAFi9YW7Qu9ml3n0P6TaZsLTuH9EnaA3MmQNwYbImXJIhiazEvlQx13jBJ3KjLiMYo
KCcNwTFh5kbSTbXixWL4hH6O8SpoZyPqXmATxMUoEoV7m3pCjiVrSgmljoTMrTUEhkqbxMxATQgw
uhQVCmnFaKO1wBvliBCfMO6UkUPkUWHRaDk0YnSMuFqw4a6zVIUGkGqo/aydyzPS1sVM6uLWBljd
KEJIKQo5E2lJUBjHXg9fn5Bcbd+pMTPhkO/j41Mj0UpYQ9APIu19zti0igAUyaag6qEqcMOvhdwU
0F0E352lIkCTS7kYaZxaqUVXWFhFiLrWFowM5Xh2Gx2OaGuJNxTU4IuEyFhPpro2X6XFHFiGWwt2
aipT4s0xMQRNTkq7K1ehIvvRCf/dizmVyLyJhhtxLBDfJGLXTnWCskg8jVGnzTtY0bY1HrwwdDRM
SdN5fMp7i8xGjZYERK+M0taJZw2jxkznAbrHaHYp6eQV6fHrLLaGN9Q5JtV3xtlUul9rDJB0ItJQ
IBTeiFvYt49mqyZSgakJpgiCAaqPlYZCZYQQjcywFEt7yGVwKmsVHgm0DTIgbXTVSy2yGrOhCR6F
4VucscfWUEI6uVZlUvDsZy+F99g5yyGtAaLJU0AyO7e0PCMmI+hzakIyRdECMgT/xbVCzlISrclO
9GoDMkUtuHXpyPTKfxGLosqiFKxKwNrUs72lWGoLCgDekYpCaYFRtrwKoEt9oRcWVilR2r7KQ0L5
syDBAmKrPF4tVHGjsvVSpPal1kAsVClJjKChVEdjpSkKYijEKkq8pVRGq1TUgk5T3SslhQwxUGe1
BRQKerEWUYBwyYQISoUryCcF6QmWCgharRcpGSA1FWXCkLw1Mi54OGSROtJPjNjGoiPJOGrEUlhB
+qjOj0HdnzY1rQYsXh9pIIi7NX96IUkbxDdLVQ3jihJ/6vw2wgXBv2IdL5DnxB1jX2YGI3L4gGat
lTUbNccFQWPCkOkzGRM434AcWyVD2WSN4CiPlyg/MTZyHHjEHYIpqqbPnCkERdiJQISrxRaqdGDn
ZhuEIrYVEXgvhA4DuFSlvDGSRZaopSReFJCkbnAJCoOwYy6dqDrXJhaqEmXeulSRJQsY07SUkYFC
kVuZGfAw1YVd5wyq1PmhMrFiU+RKjNZs51EjxIJ+YkMndZPjFUEVINTUWUXa6g0IR9LFtegh0B0k
FIX3JXCMeM/wTk2JDOWMmPmDuRGr8hyo+ijekQh4BBB4J3SV0FnlwHHwKF5fVniByOFKgvQN9sJG
bE8izyF53lqhXVQ7pPIXO/sxGDoBsL62DeDh0+JS6xhQLEpXNS52MNUhQTIC3KYNGqpigFKbvDgS
bJMaFGUUEC/jUnN1fBg4psFuIEnm1Dj+JJYJVTG2A7VYTtIULsTieQ7KCNRnzFSMW9fUosCtFZ0t
FZ9uzEFbWy6IMggob9PyqGHHzOaYvRHDDG8aiutGaZperFO94gjK6LGRgLRVBgQGjMaMuoXsZCHK
pV6a2R6mQENg4A0qMG5UuiPGbNUDK54E83CRnJ9ePLyViIwJ1ZBkIkVG5ayKVYn1V2Y96ICMAqWA
YLtTUJdlIGJeoY2moqGRPn0UT3NyXIZg+qWJThq4lqGq2aL006hJKX03KG8jsUL2fzQOEE6wfqQC
pJEehSzByMM/jO5Xhw4Y21FC4K1BRZU6g6GRxTdVn9S4rzuN4qrLOmGd6i4CBaqMHFbsxXF3XEw3
PdfkUYt+MujLyocxsyNi2YnotEolUCvEo9QSo67FLtrlTG4jAGHQIJawtgQmgt6sFSq6U06VlsE6
itQSTbPOHPYEY/HIEeKrQnlORVnSgxP7oouUJXYHGqY16yVM6+K6kUaGhongiEoxUYipQd8KL0TK
p8/1mdQTs7lgjLNnw3+T2lvs7PIoaGFa9wAAXZRSHvPMKXxraEUYJVSAQXEoFulK+I/9j5Up0ume
I414i6YSPIx5op8kMiCVg+gYhYlGQbPWrNXSua40l3rFVkrtO4IGLYx5MH62EvruMxEmuxi4mxj0
ZIWI0YqKHZb/boj+SCOq9rCay8Gpf+pznk0A8qbTmC/FD2q+PsY8W1IRgKoSUPI7zqchiQ5xUaN0
GpFASd+pxLLRho4hX/cG80PbxcDonXzTsDGqnUhvqwnDLsRh7LlB+hgMeWh7KhH+UmgQRKHLko+x
UDF/7UVD+hEZOtJrB6ZKAIH0ED6QEnRQnCJkDUPtNmtTDqbZfY5BqSW0N5DFgkVBHoAA41RYV8ar
9sInWMfBVROpo7T0uqoCYLiGZQYka0cH/sVlVi1lEAy77AFIGDsPS/EJk91TrNNlFXWfUXWN6YpJ
uKrq3gt+WVvUG9AgaNgAEixzHsCOTCq5iSYYFX6aXQmuI/kPpRYYZvgzOsQwMChVpEGat7XKTSRU
R6aBMgtyVLURyTIg4pkJahzmLrsWyv2CqoGqoQW1S2lXSBodXFxvYeFGwaNWOJ3gFKtGGsC13sVE
DEMkTvAf4L2RmAVlNCIFK3W61FZ7DxFVuMD5TJaHxl0cSsdNBzaukce7KVQOWJkOHEaQYNJY9tkc
s8mhfLCTygH2jWreWrsSWNqqzrX5xGpEME/Bek6UaKSCvZU/PwiVKYRVZUqlHZVM5BHBXWbhEvS+
lKPAsxFGtp+VJkMUHpQQaa1BLdW3UkXiEpEWNbGht1R+MTFUGZ2xs3BxkiOP5uiSSDSwcVEZSxS6
MNVxa8b2SmJFLhLnsMnA30rBAiimVZ2fSbKIyVdld46r4X+JzJA6jtZcnhyjsBVdQKWPRWQLww9N
UZS96nPZf4lPry5nVadwmvelA3Vkf0S0SMeVsl/w4+EDEhClBeTWEhGN1qnV5ZLpdjW/7q3EKh8T
WA6uHo3i/DYjewPHcGMAL9T6wL2EeGec4E0rJFqbEF4acq04iYnT0pGoW4oTgqYLFtVsRP5k3sbk
ig7F6UDGgQrcylwEgEqVPokWmIH3OghIO4xS7cv9RqorSsxDXOCtuHwXhvWxJwkuRa+VhuwbTd3q
SPQSrQWGOW6iwfhWAkYKUENY0IeuE0sOb8p2CeVeRUFZ4vFniPxQC90L1CBBWOUEWXsrC8r2revl
iY6iT4sxZQaSs0Hvtuhzmg8xBSJVLvquszwuRSSMSda1vrJEsFKMnT9XyZQEL4BxFuIr14yy9C+7
e0H9kUoQ41JQ0i8Nl14sCKKvILbQyxI7/NvrWBJhYqiWsm0nXmZvM/vCTAxRmM0gkWK23MxN6tN8
3Mk0gRnIx5qrUIHyfew6c5Uh2VNFQMNQLN7JW9CLZqi2diuV6a5raRyTlzgXVSpuXd+KLCgJYVyh
MicYWtedIANc6Outcv99aepj5rL0REpYwmQnySD0WWaSXmHTqpZpwtD5i+y/w37RGaTDy9UyLb2c
YWR/y85l2iAQOqceXJLRWf9ZCk0ijKulCxyCDRvbj04IKZN5sxnmGE5uNkXayoFNq1QA0klWOAp4
Dge23kahgk7mARW3XhAlFxVUEkkuzWSeETcSTWaYRJPmMyjJX1FwAgV875JrU5fTV8A2md9A8dje
UAMRPErxa7GMwWMeZpleCJlSlCxUOvYKyrdicIG0o0cnKzO+BA3LXnpdWKOgziGSAT9BK+FiNKCp
bCWlIjWXslVhHykV9EokLxGEpCp0uU6IdyGt2BKAq5T+VCUHlSlXUd9HTrHU00S5ljCX+mm7DMBg
D8bLtyxCPA1yIsHileL+KNjrtTZmzHB2qqF3+Q2LEgMfx0Wogag9Xl87AENjk/nsqX9n1aKKDYsS
zOyKmlfJ2KxMuIxxrSyA3YOp4bI4/YrrWNyL0BjzVjgCUe22EhtPY0JjAWYNlMsFR2E/D5gUqtXB
ou08rhvNqhKm+meNgFa1pQBKcbtYzVrSAOD+cFq6zMJBokmCtebZILrLcSc5tU7OjY5xh6m/7QH9
pzdXkLtUKqIUtzPJFMC5beHCGuljNuEcd5d6LjUZ7bCVmWrE8AKUpM29Dn9NQ+kJMx0AtbngdD4c
c6C/8CJJh3fKX1SSQ3VNkvIXaYT1kgIkW0ESjsWaJxQxU6dtmjCfpcvTcJCZZTrOwq5VN8Vitt62
6WbWHcZDZjFvVS9eq3YX7E6bEekcizBJtm6oQ/ibpnA7JBujczVsHmqXk5DK0Z63dtZJRD6E/XMS
q5ViriuD28zEky6hQhD2xGLmAXwVFWcXUJRcF3F0CUSKd/gcmws45zmukRfoTWCBhKwuz+akdtpK
4CxsCXtXSaGfI8MiDFdtukory/ZCKLKDxn6y4wKYVg1mn1JazcYmKDbAgCN930imyZkMYg4Hxu+x
g4HWZaE4BJASbP0UK0lWiN0dHIrik+AhWvnwKquTYxlE2S2ySDxB0V3QchRwdDpUeJhtN1zZ0Fj3
VrUQWs27PWx8LTKH0qSkhR4nsgRRvKjy9UYsYUGBM+BGFKU6HEt9iek9ewmjKCMnQbJS1algpeAF
on4EmTiJNtFdNTpvITP1iFvH+A+WMNITipaX4oZh7BtfUiqQpxAFABD8L8LI8peNN5lrzWP3jWE9
2qmnFYqdPMFRHTf9jLa6yQtilQk7Tc3WW3khU7uREyNzg1kiGUU/Al0iXlI1pSixg+RbKwlrECUQ
TjDaBwhiqzR+melNy1FgImnexqqQIGfAQ5cWoYS9go9JdQbJQzfKDUrjMqiYXVq0ldMA2FR4Sjlb
FPS9JgjhckaJatozWZz0b4SBJKMoPkSkvhqLaSgq305FQILGVIhOxuPshi5rFrvwwgWz9azZNKjY
cTVioRgSMWAX0yioH7NCkSdv5jAVYR2oZU4X3tdoYykPdSaebqSyYbVRZSDQoWjVMAU7dBxTVT0E
R2fa/DDs5GhnudylQD/Ao5o2C0RIV71TOh5QNGOiLyy0HWJj/n1hATorTFFVrMfP4gG9qycwPjUx
XMpgu8w55dhSn2miymh6/7kh+RgsxSRKRTxMYJLdi+Y+nHhe7GSJYu2FtRGTDVnnUgurSKdEdFLr
c5wEESrVeeEGz73KuigNCip0KjA7nEshoGThe6+MFOKRAS9sgsU7qz5134FDJUUtboa8sVRGu28U
/SkEHIoqIcD5AbzAvItqehGhqk0JpBnPrBoPuiJaMaDU+OtcQkBSVLS8nRYjGABUrkRJQRZfw2hF
kOoMUNY+PD9GGmJGlBbjp5IlwBgDS1MlQKUFhSFDCCtUXlD2e+G4mXH2dLbnLJw8s3S3iEmSBpQo
LYL2XSHAUKlHa8TJ1J4rK8mcgPWJpcrVzOOvSitaoHB6uDTLSKmdgUmudLey145AkCzS3qXJB+gX
pblVyRt03IVS6Ryon0R7JYLWoDmrfiarRFZeiWF8nXPTpKEOxdySHq4wG1oZ8lvoJS1uRPygA8Kl
jh+S2lLOin5vhEiaDoPW8KcqirFL5RHnlPLsQ+721rmqKuec9DKUAJF4I/PJcaloSSMxkn7IcaOV
NyrVjrqP+BoJctQqUEIyAVRCoVRYpTC/NDJI2UMIJG5pYinlYLFjjz1KGjHYyoyIbKj1pggnnKGP
nEvGT7GboeO7zmQ4ncqjKu1WMNGqKxVYPtpGq80qy9YLL1DrfIVZa+frGHdUgLIc1apXZf3vJXNf
haBxp2oarST62FnjkOEPhXa+mJWOQsJS6rEqDO/8tKVZH8kKaFQKNqQie51dqSQtuA49i8XiKZsH
sM2eMjn7YWnCJbnppSpAK7n+WUpD+D8qQ+23k0NsO3+s+lHmn6XKGyUUKzYrXLqmpIYoR9u7xF2c
sB4cPFrlo9IuOvij/U89DfVt2Diz5Emjquom0122Q+5dt96tAANUKUJnrxtEcCPCHTvlZKLJ1fWl
vW7o46RLWtqpV10Pse3STnpa9nGyRf4p3vFWueGyn35eKtfbeQtAuEHzhzFFLK10bpcQGyun5lnp
aIp2HqCzNGF6oe6E6SsNedeYcoGfqvdJm3SaPspeMXvhN6czs5fOkFgc8Md1DNlmlBZFqhFXlG5v
0HFpCUoCzyjfEjCp5AC1WXcXeeBONYsIBUkQjMAMUWHitIhTuRZNyYnUYkOqqqXlKIKFRlKPQRKs
UaIWyOAq4I7mBZWgxAogyCpcQkedNaFqFVT3UXLEMCJVIiOs9TyIyFGlX0ihqNdesIJ9kPdYfN3H
oPFYDDqzgA05ZoOvYzRPSA+U+XO8agxzyJ+D0ga6WDfT76fPo8kPiy7LpTV6y07YgUqdw+6bY+ov
1Fl9qUrUXr3Vilyg0559yNfZUiCdA716pcBNq4LCUp1ZyUvoqASN1TmK1gEZdRIoCeeoOw8K/XJ5
iUFhxgnEoCJPSbw0wEsREae+7uSWEseRXlM9DbJFmZeqdl1RD21oqaFBHKMnSdi3GhrQKOdj68+A
UGAJRL2GYmFEgqnc6VCm6+UN90LAdBo6kiCvhLHysYNesZNwdHoAxciIzCNdhSfVAdgOGke1SvRU
w+hxVLlkD5+XcUQMrBPoY3Cg448bz2dRj9KPUZEa3SF5klauIbhjrIqo6MVgBF15aRUBlcyVli3R
ymZ+JrHvZE2Q/eMgsL+OKekI0pOhICEWrmAKfb5dY3qYFjrqSmQeMBVVAt23Ak+qVq0zCroiwgxJ
GEklXkbkOVCn4FNTZaiSjUaqhcHRclGPl0PIm0g7QoYDrKkWwDRaGDOXoXB6IaDCUJRmYK+1p1Q5
RCGWpmjqS3bnvZ6FYplaPI+UQ1n3NkqVpnY9E8UWpZBFKoMIJBcQ8pNUThSyjIeDMRVmHDSkVKUi
3iIqnXj4SpgeekIstOyeg3sKIuvFjj121qcS61Grl4rSkVQlNPE+BV0RMG+p8XOYk700hyR9xetN
SC0DciWmyVKfBzLHlM60kokth05+dBKGK3oXVxGIn6pgRXEL9dIIq0W23atQErGohs+je78rjMok
BkwyqiPGU5pztixqWa6gsrmgLCK1z+AmlV+Ief6ZQAoz35WObE+Tj13poInysLpclBNIrRiy8Z1k
hxq/Xqty3TK4FIzxIH4CQsYQaKhUmWq8XuUaYGyoZJ5Ki5ahnlZCD11GAF8CEHPnWSm0plYqV+Gx
vedjIDtR1XuUnlifW29DtXHMEeyudL1wVF2vqZAVahLtrz6WWQa7nxN6mC4JnPa6PJ5Yl0E6otTt
dah4OaCKNE66RkufUjGQEnYKr/XKvbBkdvmliZezxiAWVleWH228KMCfo/A6+cFoWiii+aReOrGM
UGLbyoMTd0NbTzNyXbDMjar22JZVEuvV04j6ATecnBxFhHQFfnLrRBIebQdsqhFXFus5h8SQeHji
MxyrWqsxZxbHhbiyGhduK98fXdYDuqp0YW40N20nic6gh6caVMp7FAmBbeXpJSFSiYoLHotCKlXi
fQYVr1kQW416vCFmUatZszBlHwMDUIn8qTXrNNg4AKoU6JBpFa1SL4qhJrroiBJEaaNFntbi6F5Y
y8FUSBdlNhHykuEHIgohRFcrxwcrMXUQyodKyEqESb1ovRpRQbEP6DShgxyyUllPRh1FRDhqIjUz
54ElI0WxXckAVK25n2KO3rLwAq5nDrW4OHCZBPW7mKXIW5JfBKBWWgFPFIWScRTtTglBXV362zFr
Cmu/IWKdKNRIkd6ykvRoFMmlRUOJ50zzsJWrk5WfhnRWSjSYilLbRClpMtkY7iHK2xBOkggN7SJJ
2WZo8rZKjQxVC+obVVHmubDQocetRBUMthcjFZzHQYtc5WOJbTn8ynEnel0nhKTrl9wCK5B1dpXB
D0nPvLOrD2pE8o8ePpDAWDKsFlFSHTM5YGtx+UJ66NWq6YeIiSqYScyBAYCZkfYXSFGkYYA7oZbX
GLgcEb4hkELDUyhKnJyER2FBRdHR0X+9z6cYnX5odLU6hFxvHRWbBnxHuTapOGLTLeXcrATeVoho
UEyjxmvAK82CLoH7wvno2vrGCot3WZgq5qA+kVP88NIiuND1SERdRGe9CDjF/y1aJvhggmo01U4V
eYnOHAOMKNKoksCrSgks1oMDvXrsMdKrUKbLKhN15uBgdxWsnEQ5J1qdFK3TWFhHSV6WFvcDz81+
FQLP3uqyXY6dqVUgAIGwpHPGBRvRwZoH1sfJfhZlhLIVDa9N2lE2UZJdjdlDNHxqYQZhL2GR1PDl
4lJN6YdWtIMYHktgJ4soN7jbQmSo9p45jhJeKg0pEIKsF3kqrMQALqnqYXyJI0iVFr2Ezwp/newx
5AU4QBw34v/0LOrISkGmDr8Uq2pW8RbhZxsNeEa4qXZBVidPprYMW5FROriQsKSo4FTpK8u4sQFB
baiRyKO4W3B4IQQgAaHLmRAFps1Q+evES2qpVFS6PfgMuqJWa/Ui5wqdS2dZ5VulGlyD0an+z9za
eh3CnXStSIpqLdu1dBujtGNRYYV7JkjjxoxU3VQ/bX+gHXefLRmxzA+ats21OfI4pACAFYp8uwgl
SExE05ZKSi/GcxgBFjaZEGrupZBtkxJEFxWyDmRhtJ7odX3ckxQKUpRRnxQ0BrVAMcsfUlPPcW+b
k0YaGDRCetL17JQoJChbSxSiF2StKq0yiWiycJvgP6Or0SQl3PlzVU0gQyV6DRhRmnPTVB3HzGGF
ZCqrWEIKVok6wmypJHsrFaAEHUs7O5osWtxeNs/kKfUx22iWzs7sHSgXi/+w9tsUmQ9R5S3Igjbd
YLFvjt3RpXA9UltDfxpOhyy+RsoI4jNrMeLLCuVZ50PEzErxu1qbDbOrNEVWeiPhHAsTZEkIbkhH
wOOlQ4w/igSSXql0V1EhWDWPdLn6FZbudEwYUFhDFScWoIZqnd/oaVlBh+r3Nov0Ye5g/Ykxi+75
aRSjRcSuQNi4Vl2RjkvhKqvp6RAvAOqRpp41/8i+9VIkDNIcrMR3nz8352arlgzFsIrm8ZjqAxKZ
qaXHx6NV9ghj1g+ET01ib1nljTU2dFnPT5oQWqo6vznbPcmKW59PJZL63GKMAhbYWbJyI5sBBWPq
LOTYWoW8t0AfOfnBgVFwbEJv0VvnNDWsOGYCDErcmVYX+rZQmJ2ybp07o+AK9iS+j+dG2po4EzQ4
RDgr+/iw3as+i6hNV5+THicRzSaaqiVYYDOIHaWXUWmLqSZIo4WllZqlBF+9kDQyqIVIec3WBlQe
DDs2h/C7pDGrIEdGBhpvK2aN29o8IJ1ocER/E5RbR1myVe00SQGUN8D04eQ0Yh9faKjjJmQxT3Ae
waDYwJ8KhNn6pYheNNF1nDpuyxmhaq19YzukyrvtvBA2hXW2Ym0e9t4pWsFR1YuV0rJNbY5lGDeB
1zTi+uiV4lJmszfXB9taQPxVdMimqwy/CdEhIvH8KJltMpuqcEJZrMhdZZQQCyuPT/5RZGwxr+Mq
7xmS16VYhEXBqYAsD0zIAZKlxeY5dvbbWioWCyY92CMwo7YkKoOpbmImjIfcLpkSHoZ5ShqJ9BKk
LcQ7oOzUkqPoGoFD8nVi3inFLzYkn0elvcJhlPiynipyWAmfpfSIWjaEMBQrItB9iNklfNtpm0pL
K7tRKF8kbYQ+5+8KU+I3VvG0snFjmbtO24dKy18Hrk3wtcoND0JepqSuc5ZqoWGObUkKAStU4QNN
ElOaOA1jAv+htcxDJ26fVuwoIqegvoip3dpvwacL4t8iSCYfLijC2kg/HB8v9cKQY/lY0hes9Lmi
TsRAeePsinaSxooyVERiAUKCYUHOJQooGUzOQguCKiV+XwVZKoqnagVsZUlIlfWsktoywfTjWi0d
mt6VWixpEZC+pS6N/ZwGeiXCRo4lgCCNsUqVZw1Sv8ERPY6lYRIsIsZxnvalqjOJiUWxf5Gz6KVZ
0yrkyjzrwWh0kjoogYnXkiqRYi5GvCcKRcSX8FGvd+MmOiQ1USu9LjZ/wshAVM0cX2vQdUILWCt9
rqePDb5CC7nV+kFBrzWR29L1xVRAwBQm+UqVKESrX9KunbwUJYhDr8FERQLom7Y2174RSo1VElFc
NQEIMoesUsLoSOSwlAgCFJDSX2wkelya2Y+daeWKJpF1El0hC9eLN0V8l3F6PiwS1LhmNVnyTYhH
VjpulbdqVfbSaB/cSKqydgEWHpQeR9CNwJTVq/Si2Aag1ElWkyhJkCUuJbtJdBX8EBGlVgmHxvCi
LOuJocAhUrm55K0qpS4ZuK1hz85skv2m0oBQAbU9lRlJ2es7eVaaYiMn26CkQjIROjuu31RGrVK3
t9Crxx4hBKaE/qjk4hvgreOqHqosL5rnAmCFYiCico25ditKdlNglFgPqYaS3nNwQU8nL66UzJUH
gTS7W5Nn0quV1OoaNaR6vTcJPVOPY9EJtcKD6fwgMgorjQcJraOeVwn6wu2kZk12kzAAWczWx7jj
EurAe8Qsim24lixvqaB9ZV2RUhQHbdXmGIsJJzpnpEUPrkxy424SjW2l7ueYCJDoXnp3s/gkmOo+
XXQWodO0qqQp7iUvtoZt7vfEcbuVtANZZykmIC9XqviFdRNYgbLXDF0JJAZFN8WsEBSRU36WCB5v
KI6wXutGkHpZqeAn5C2Z5UQ5TK0LIusjsgqdq0oniNtSghGluxbAcpmkn3QikVSTkiuHxYrJYSty
fkLcNXhV1aVbnAxUr2JbuLXE11rFfcEcKsyWPHySCTjZDKXSHOQwAwQNEeMHVKcHlppezALIQcxU
MEK7ah5HBJ5tBA3wWYMkJJOX0Heu11KFG593Qu1QG0k2Qse4xeyNgs9nB1QJAs4RKyGpTCJQZY5W
EKeqaRrpi7N1xvUICthSMSF4FWOMCopOVexpYqS2Eak/GxeSafBht9oJVqLDziFW/hZ4XplrOOKp
ZQ/9wHl1BomctgOD5thDsJbb1KhaolWvN2WcMZRWkjLMArAkDzrzmMDaJTqJzrBlCuaYxBxXvbUd
4GzQsdh8kaoMhkC0rkJFZITrwwoG1AWpS8K/ZFIkedVDVFeJV8XF1xpGfWHxr9B60KoCQpDhoQZd
NGKWgi5nF2rVyHYSeyDNaCmwgjEbBd4Dy8XmoMqsKtQzK2jPoOXypBU7DVpgFRyyB6gkV9yo5L+Y
blMt0sbqVhEmAgeNxENda1T0Zk8lFgz6XWyqwBGSj90rK6eTIYBhAAcfsy3kmH1eI7E8D9gil9dK
ShSNrGh2VFLOXE4l8BBSFVFDFk9X5bsIEoilxMfsavVwmdQ5eTYasm0mdZZtIUcNOLiwtE+lsRyz
xFw/9Ja/thYYqx/gj2AxLqIcB8bZsddD18m6MDzIZ6qiub7oZuqhgBZ37naVNlMqTbAUEk5FIc0v
QFSSUmmUZ1sp7EQBp2sphhdifGNvXkrPHLIL79Xrxq4DKRGORaFuTKHOh2dAYgOlhKyq3loDYJ0a
5aSgS05Okhk7TVhOpWlQYMZsykGEnNap4Mtk3QJZXhGj1+JZqlxaA15QciUq6TCrGfgoPINgYga0
u8TZw3Ts9AyVlNOsI98I9l9JOg3gWq3UieijgUW3gwON/hhUg5AqYf9Wi3xTbHk+Vv241Z193OlY
MR+RoavHi9Lbv9i7IAHoVKmaqahiEmK1oqcKtbq8VEzJjM4SGwudcNfRPS4fBpomgq7SGqvkJVS9
ezhmIWQrkQXpmJhuLDitKBeE1qbDpeoA5UzpUvzSnFFpQzKkcEWvWjtfAlsmlKGgNVEfDUplGNgX
CYeR6uBZyasIXdSZykrgx25woCmPjTZiRptGFzgApQnQ67L9IIGp3xsWVMsfyDJQQT7oMFYuqBBh
pr+mem7sd+nLMoVEk1r58sTYo6UX9vE/IbP4ogcgom+Y2GEqbhxLEAGhNUtZj1Q/XjbalVa1IRoQ
xbDt7FW2U6iGrlYat7bslGL2ZgEiNd+LhJqYf9T1uhzjj6KCrAVAVN5FFdzK9ww57qd8oIqiBzOI
K3xl1FSXK77FWs1AU8F4LegPhgs4E0T1QhDNN/5xoz5sqzK1Wgk1DBXKuL7AEGoXggCqkUiQqgFa
SzFT9wxDCZkHAtqtdjyq1EBIDOkcoLxa80vcHcAWFIb25pAqXOVCGSvgIK0t0YWlRHnxriDGIVEQ
pWAEbE36nqIy68wFyAaWeJBK7EvVMkAwATEcM7xRKKeVjDWUDQfe9pht12l3XflqoRmC5KX4lONC
FFbKhJYihyKmAmAziDWva9phZ4xcKcEsqVf3pOUgoRNrC1tFqj4Q2GrjUDQ6lTlSwR3DStGYeFAy
Aq1K2twxiFS0RGIa7dgqK/ckM9OJI8/8sfRbL3ZAhW7gLcGgUGxC6ZvK2ysRfpBoZgb0uRvLoSgj
yaZAJs5LtGIczkjqUt5nqU5NS6MqOku7wHSOCMJbeTcCXCC9GOWN1ORrgJvzIn0t6y1uZNGQ9vJu
agJjbNa05QvScZYkfOvUSiNjYjo84GkHeukxmC8wykvro0NQA10cHTaNySepSW+D4VtNY6ExhFRU
bJNVEFtlQxiQveqdicwIn4132VoTqA+VpiOFa202IRzrfHauuIKcn3Vbkukccr066zIopNy0it2A
bFB5XJSb2dba9VllAqeG0YCnVpsbi2CMChrYGwHRA2GVRrh4YijwJazIDkClvNDZakMozy5Kc6iX
h6gdAPefFqaqSKrRcUEFQ2HBtFbkSlFV6cjEcxxDlgUAU6+qksa8wL0QhX0D80pnPwj4Q2MxONXN
UoHHtrUX70g6rqxSLw56i6cApS+8mwXA2DRWZKD6uRUHUDdsrEbY4smp6KwUbgjJDMWFA9kIBbba
XHWFZSQwFSQGVzn2RNCzsO2ZGznHtz19mQdeWgmwPX0rTRrmHpgCIhqVBlotY1JY30dLl2yPpMgI
lBGkBH2BnhCY+SBjFNTxqj5ItoqdGQXOtaNEojHSwIoi+e60QgdFFJuqHQL7IvPYRgMDG62c6RhD
DB8AddGNVW8CoVo2PIVVb4K54GLIPQkNjWhSmUcMJFw7jFrwQCrR96ZWg4HMMUctaW8Ns8DeGp+q
0rBig1FKA7SfDStA0b3EUcQdNsR+QZck5Got49ZoVAbtGEspj7YaVn0H3TJuZNbk6SVN1bSaJZZI
NYa6NZBWWABEByrNKurBaFOiiW1j7LyWXm5PcrhR4UoBTz8xTvJQ0sztbBRUqrU4Fo5NJlsJyteK
+7UUjTCYLWyIqtiAsbPZIJkP8qxzIIPjDm5LsAQ6BufErtRFzJoXeLhsLxhqEDtDU9wrragAsqIu
wXsZ6DvIhKvks9fIiW3qG76u49KpcOLNiidXQrWUGe3NMWU2dCmTWJSJQasGlaNcDiCVKGOJnHM7
mDxRv/DDqDjO7IA6BpYLg6xkdJQND6JLD7pc0KIMuzoxJWuyOeDYyGLVYvVgN4ClYuR1jSOQ+r6o
NE0oTU1f26tYaShm2kaQ6DYT0+IHtZQClqZcptIG2bCqqMVpzM6d45CDv4Jo99lrYzHt/P0atncA
c9gkNk4K9laSe2ozJQvHlOoInIquYlARHyJCqlMjHpotpEpA6zqrjnG5RgzRscut2cjT0cDpVVxx
YKAde9gWipmUEk0u1ZG9FSDVEZ0J2qUISUto01vKaxDtOHtjOqC14AzHEPkRoFZsF/eMDuvMe2XO
9NoBZzOs45CWmvKlhhW871wuoAXYOlOl+LjcZbO68Hsskbi/mRzUjPQaVmxouRvQKIZVX/mpUUVX
HJuSJSBaBIYYVuAkC0OUGUb4Y1UhbQAKiTEsFekiFAcqVcRJv5IK9VKLRrp6nKm5qWyxN0yOPWhT
mF6ZkAWelPjJC4XlDrT8sbeWnTQ12Uigm6wtpbnptXBUfeY3aZTRUeVJmT+P0cotuRYfx1VbTPGl
tCLykOy5FnPGQ7o+ak2FSzUbK3EA1m5EQ9tZzInFXFV2UadXZRb7ilb2oCRXwcTSfP+EsmHYhAFb
siB13qg01h0vaqf6yXYZGuB6+QYIKlEpaMZBFINwJW8ijdBS2yjENJhhsBt2yLMTd+l02EvMKYgY
SscUnUg5vs/HaP6UOdTTGBApSqegY2tvdCbw60A0uPhFbqdUUVqpPQkJgUOlnbXKdfV4lEzyfQkq
TcW6SfdAUArSgSxDq8pU0csgLpVVrPGK2buwcYf5upGKq1XbJbgUDaJzgU9jTnb8OypbCa6ir0KF
yMLYeQwGolLmRLQIcohBB7AOk6JxMKPxseQ9iEZLnp04ce+hAjrDgRiNrEK5kEiUjWMAg4IgUAfA
SOuUamml0qIkUi6rb0IW8ylFMdz1UT3PjkOUwxKVr1VuSvCqiB4KeGylKWYMHOh8LN0vccm2kJX3
VDfUqhCBxhWkYGtdMZZxjRAL3tDmjTKmjvHMNc9xI30Qm1UWZEq9qTxUYaUOiYG2JrrhWEWK7P8l
D1V4O9qaiB4gPkVXgvhDQQatXeekWMz8agWVfKJYt7CWaiYLBQhhoeqUiOrVNtHbHFXydQSkKCzo
nHKjEATUV+MkWe3DrnVSTBxUuBawWrLs8TKdwXrkagjVqeCo7c5hxMvSYlWBDXBhQTiOSZKROOr9
sVxdkSy1It1rlRIIlY+0kOSkFmSGWp/wDCQYT+azck5AevK1g5kktVorY+EXlcKKc1ypAFNpLWJz
5Ggab9pjpmpE4E85gtq1Fyy75AS62sVX8HJXwO/A/dB0lWuCu6yq0hWNKjY7KQ7UlnUl7ikMjiAi
gwMD47hzmlSQMPcEaMzJRlQU/QAqO6XEBjenpSN4yFYCVkjqqViGTRLoOykIthnlAtEno63JjJ4q
hmjEMxi0S6ZoolR8ED9dTLS8I/ICFLcyGFlcwAaLMI8am0osZSTbOyU4o1jKqL4Q2LBtxVIGmRp4
bOnINbUZI2nK1kptc2977LbLBef0sLgIK0Vhp9p6tA4AMY5JIYvOL1pHE5lF2pKFOmtm09SVEmW2
UyIfbBVRYBchWlIiAGARYULM5J3NdI9ELNUqL7VbQsSyCv6UqskSCTCRX9Vg9X42Iqv0e22gv7VD
WrVs6dN7EZfXpsBSdCY9u4SgW61TaAfTMWKtwePpdAhhOcGeljCDSgAbkxGVucAMGjW49lxHiAcC
81hQlaSl6Etx86tKqcqahGFwoNUfA6U5aVTWYoY8J/oeEI4cp0UIwHDrQ9H9ChFV+hguZUAHPCP6
9kUroTokWAi0B0HgK12MYapDcgDaNnY6t5Gqlar+dW3IKEWmJ0YnV+NHybv0Q9h1KzoehEe0HFjM
PIgEjEmISP4FijqqCZATqyybWUs+rFJyhxCT2APgI8lSUmgiBEkt5OPGsnCtD2Nh5FCr3GitEQOS
V3erLfwA413+dhC3gN5ZNyMZSNS7ciaTkD3HKPgpwiTasmjCD6wpqaTC1QJRBMm9Lo+esvQKRVXc
yc0ULytPUxaZJlHoP72bShEb8cIDYi80MCVsLFB7LJwQsRRbtASqEwwHRsWxl3JiQbXeoVA8F0xU
62PSi0CCGh+yVGNyo9mWtTTnpZxj7VG6UmEENQk63p05o9UhJP/BrpVqgla1f70o1aiIwEPV0g1H
F3WyweQO0GRFq07pYcj+KvjQqfABiAI8WJ2eJo10HwVXRYgguFeluHAIhfUP055COAR/qmw5oVkQ
/c6iKn2s+5QCzrSaDeD9o1qhUq00XVECG2Bhat2zpbgEqIwvPRCIy6MMIGrkTpovBxr9MfDGovQF
2txojStzTHqvu+FUdLl+XwANKnU4xgOiDyGi77w9EMCjMwpVoolsH6irkrBEKQ6LmFGondy3oMQY
zK7KI3DciAi2FwrPUehO0eDsrvUmAy1KY5pg+evBY4Hya925fXAxKq4Hoh6kD1s1pVR7VLDQSvYQ
Z1DH+Fs0dZOPBfiJAonpmMIFSd76c5LRldaU0rjQXMDHKt2LJrqUe0jipZdcVhD+hKQ+T1sKf9Ip
+9wHkSD7/MYcFoQYKiGxW9HoUpbI0JDktqjSPFTIn9CYBEH1/HCbEgxlJC527nGHClJOOZcqf64w
oEVF1Mx2DGPromphg2CsL62+XIKXMXmwlVWZ3qVmjTiZGdewLUhoVVI0Q44leNNYzlqfd15FKmWc
rKUmrgL45opOG15WWXaUPI54yRuL4fK4iOCKNJ3ACxD9kDcSvZNQMIBxXDYOZorFgU5OS72Cn60r
foPwkLWv35pgVrJgxAla85mQvFMpc2syd5J9dZ81e4l+ztxfVjfLMer9VEIcc2rR+5rKKmTEiXh8
yNw5ji6QR9DVh1FvD0sfx73q6ZW189XrLlMVR90dtSZalz2qtPXEdRAFOpOaY2cpbGJrgryEXNVd
KbgllutGyp7nDoyN4yLny2ihVnbQ1J3C09DZt4PdlPJFFM3lVYPXB400PR94txyMfIz+GcEDoQRc
8yY4eGlyAph1OSZbL98SaL1IvZzVd/lkZdADKOlkJDlfi6x4pyXlFEQ+0CtkR+GrmJAp1mwr1Z6C
2OdYdROApvCtZBupba5dMCEdyjCUlENp2gpWDo4RnBCTA7VzbMQaMzfggnAMDRX+FCCrmgILvLNo
gv8DzfnoOufURf6zd3/66wn/5f+sntq8vHZxtHfqwtr9m+s726u72xcf63sU6adpav2dfg7+XRVV
eELap1dQJYYm/b5Mg6Z6wqB4rB/kqJ8re5O18WDwhPHOzuRG5z3c5/8//XnH3a++4+k3fTpD/el3
3fmK16S/B/z/k56S/rv35jd/LP31l3bv/IK9Jzzhac/i/098wrvf82lPeMKTfuKuV7zstZ//9o/c
e8fWs/67Z/zVn3rij37tL7710jNf985XfPeLnvGbt529+d3/9rbveOrpp77zLU/6jGes3HTn4Gee
8+SnvvKdH4lf173tXZ/0zDvv/J1P+htPfuLNz3j7s/t3fOCDf+NPt/7g03////r023/zCc//2vs/
8Kdf/sE/+ui3f8pdb/vh937sm9/ysaduf/QF/8+D3/CGr7jjodMveOp73vii97zrWZ/8kR9+9olP
/EcffO2Xfdar3rb1lU/74qfsPmv5c+/5vm9b/YQPP3P5pS//6eYv/ZMnrr76Hz/p2//oKWuvet1n
/cL7v+n2Vz+0+utPf94b/t/Jc/7oQ8/7kY/90nOecvMH13/quRtPveWbv+7eX3zut7/p1f/wxK8+
+SV/EP/K2iv/19d+cP33XvnTT/n+4j/dfPd9b3nb1z/jK39j8Fv/88+994ee+g+W3/m+z37gxDtf
8Zon3/Jrn/2pa7/+1j+49LTved+/+IXdF731bV9fvPydW295+98uNm7/7T978nO+6O+87uTFZ37p
1z3wxm954B/91s2Tj95/x+s+Jz73l5/+1b/8e0svuXnytjPf+lXf+IH6Z1c+7f6r3We+4slfcu6Z
z37rfxt+4flbD/6zs5/1wBf90R1bX/a+T3zW8879+Dc+uF5+99at4x/67feefPYLf+ZZn/q7q6//
a5/4Ez9/7akv/nsvefoX/8nku//1B7/ly3/jCb/4qpWP/Mfv+fqfe+F7PnbxT773h8pf/aofevuf
dGd+9Wnv+KTux5c+9eZ/92VP+YHPP/v1P/ajn/WKja8cfON/+Jw7/o+vvPXOl/zOP3/bm3/9d9+x
+cJffvqpd5w9/Y7bP/zVz3/f133VW+7Z+7Nfeuf/+JM/eNP6m9/2tKXvGr/k9b/1dz70v5x9//Z3
rv/S679l+6F/9rVnX/De0flPeOPf/pGf/Pd/7y9ffffX/tqnfPgbup/+ztf/bPOvvveLPuH33vuB
Oz7lF3/0J77vzp964MW3vf2dV2/+rvFzn/KpT3/fZz7pxOv/4Avu/qHid+vfrv/pSz7yG5/8nd/5
hr/7hr/SPflz2vK+H3zC333Se3//jud88g+e+ZrvfPfWZ3z0m7/47H946Tue9acnP+Palz/7wQ/9
/j//m5935n3f++a/+tnP/u83/s/vj7f9kxf/xPaPfdfO9/3Kj9yz8fxv2f6X//4t40+a/P33v/bZ
b37rbR94/2vf89EHVu//4Q++9a7/5kX/+A+/6TtO/K3bb379f5y842U/8vtvf9e3vWbj3tH5z/7f
z63+yj993s//5C983g/c/cE/fsHv3nTv2S/8+9//mV/3un+4+6xbnv7M5/7yW3/mM576rS+avPtN
P/y8/+Er7n7Lhx760Fe////+4xf9/E//g5/4sdv+2uk//opPf+vbBoPbfu7sy/7wXW984u1nnzH+
8Ed/5c7PvPPXnvRNd97xGa+v//LopT+z/n3rK7f+p3/9/pvve9KVT3vdLe/+wy989Z0bH37eQ5+1
+44X/8unP/WDz/vxb/ibb/7Z9z/r2qlPf8YffvUr/u27fv5v/Vzxrjt+58qLnv6zL7l38AO/nV73
Ez/0tN940+5vvOHfXNv6jg/+9Ad/8ykf/t7+ua9Z+oRve3b1v/31n7z7d//FN735897/lpW9l25+
wmu+5n2//tzn/OyV8bf+q0974gdG97zv2d/8NR/50A+85y3vf/sr/+z0V3zzXW971mu+52P/7t9g
Cu66/dWv+J9e/sVf+RdnjB7/+c/+k9b/7Y3RA6uXJpe3/rzuceP1P20zivLA+l+2Zfv4+v+f4+eW
mzd21ifXdkcDRkDyfG9eWblpMLh9ezIa3H1pZ7KzN9jbvLi9srk92Fsfj0bbJwe7O+PJaGMw2UkO
9dpkc31w52tfde7U8J57BhfGO5cHk0sjf/3q6Pxgb+fKeH20l664fHFzcunK+dX1ncunRunjlc0d
/X2a804lF/w+uaFr6+s7V7Yne6fSebs72yP+uXZlcunUi0/qxLXd3b1Tu3qwU3vj9fnT/LgvSyff
c2m0tbU62XvgZLrxwuXPr+2N5r+jJ7m6M964vDa+L33j8E12r5zf2lyfeskvPrGaLjnc2b023rx4
aTJYHp7wy752tH5pe2dr5+LmKF3kru311cG5zfXR9l5qqStpho3VLne8+nWDl124MBrvDO4YbY/G
a1uDu3X96cmD+8OZwd5oNDh17q7h7a++5/bVyQMTbvmqnY3NC5ujjdOD14zW1ienXvW6uwb77zEY
j66ONyeT0fZgbW+wu7WWumvaK6deec8Z3ZyH2x5c2Nq5Opisbd23Rw+upd+up6e4vLN+XzppbTLY
Ht0/Gqcbjkfro837R3v66u7a3h6tNFjbTv/furp2bS/9c+/qaLw3WNrcXt8Zp9Mns9OWVm9aWUlj
iSE12Frbvnh2abS9xC9Gaxvpr8ujydpg/dLaeG80Obt0ZXJhpVua/np77XLao92/ObrKOFtKL5ma
dzuddnVzY3Lp7MYobVNSl3FwcrC5vTnZXNta2UvvMDpbHrjIeJRaejwaz11kbzLeXJ+s7KTe29xe
uXpptL2yPt7Z28u/4QKTzcnW6Na5CXDLKf/qplu2NrfvSw2TdpRslZYGl9Idzi4dsYNaGjCl0ml8
copfpG9r+3nrTbddSA+zcmFtfTR4cJD/fXlz69rpwdJd6abjwb1r482181ujpTP+WN87PdjeGV9e
28q/29jcS72cvrN3dW03/+7qiCF5muw6glBpHI3XTw+ujLeWT/H5XrL06fIrW2nOpldPp674kqtX
dy5cqE6ki6SjyfKSDlfu5ykmmzvbe0snzgweutFjf27qwc3Jn99z7+j6j/bBT2O5Bw+mIb2e5uc4
jZVLo8vpuba465n065UVDMzKlc2VPExWzidzcXGc7FCabs+/cOHCmblzdsepU8fpDZ5fdOtVFY/4
bOXSTppDnNH0G+XoqDPSFE6Ti1Niu152i49xYWf9yt6RN2AAHvnB1bXx9ub2RR63CWthbfGCk9ED
E75G4y7+duXylQlG5flN0xz67EIyI3yvb/hz6OPUl3Q3395o+HPgLTZHW0e0n0Iu0wbaGPHn0Mez
1tmo+DP/eZrAO/fx0ajgz+Itz1+ZTHa2Z408PXd88fzachXjyen/V8v6xJmH+970IQ9/O1SP4NvT
dzj89fRtPfVusg0r59VnNX+45vraeCP/zs22fmWcjPAsRjVYDWduSpPx8mhjc22wvCsTt7eyOLI3
0lp2QiN+f+wfHP2cc0a/f5jhX0X+HOz8w/26MJr6vr/RcKk3+HPw9tMBU67x57pj5jofz8ZM1fPn
yDETRvyZ3ne//Ys1/iy2//57H+qCouISD6V+eHGyhed3HljZ23yzZt/5tPglE5t+heVh+TuZfrdx
LZ2WxkZaYE4P0hS8tG/wXsh5+YwbrgUnB3tpwV3ZG403Lxywm1HTOvkt9yUjact7OXX7JT3R2jYL
5GZyezbODOY7NpnJ5VkbpPGs4TH99XzH2frfN7p2YZxW1eQO4ly9JnkJyW140C7fg4NZ46RHmYzT
k2KTT/ufyW6PvmC57HYf4FJ4HXPnlwvnbyd3hnMWbrievK1Hcb/q0d4vjaadR/l+Azkiy6t99+hu
vbebPLQH/b25c8c7ydEeLae90cbo4gl/66bLazpXntB0LM2NrL37L50ZXE4L5sHfzZbgC1ujNEx3
d/Y2WS1P49isMYfODJhp+ImnB5c2NzZG2zceOQ/dtOopkp5mdvH8eumjNKNu8JgvXHzI4tDz8d9k
O/Av9ZRpnF65vP3onzvP8PTca9vJYPsS82O6qYrLadBdOb+5vnJ+9ObN0Xh5tapOlsnuNyfLE2k+
Ty7xZjetnh/jDj/4CB8lTzDbzcPPdcBDOPGIG+JNaQe7eeHa1Hqnl0kDLnXNaHI1bdewVHwzNW36
U/bNLn2+trEh68CgHZTpd4O62JXNum3vyi6O995gOT+w/lrOD7OyGwYlf06kBWYwa4H51zl0Phpe
oR2stg34DViMyzyG/f3Tp8+P0jjHr5y9w9LSfA+vnd9LLztJzbqZ9kgeJrs7dmdTpyUfcTrg5h9E
HmT2zdW6O9vnd1Lvpzdf2djZ2dgare7df/FE+ubKeLQ7SnuflT61Qpp9u4NT4KbSv9P3ds4M5kx/
1Nqdje3ltb37VnQH3Mnt0dp45eJ4bWMzPdFymsNppEx2Lp/0TN5dG6dfD0LxwpPyxAZdfGFqhsfg
EqkdpzvY/YnW1PTndFpV6t3pEkSnMxo6fslN56ffUYP5zSsKEsmEaRjuXRrLEy0W756a88ZTHXuQ
rPlsOVzZGl2YnPaDPNyNp9+9VC6uppfXHliZ3rLTlW68OzliJU3Ld2r+qjnUHqGeXW+62jastluj
CWOPmaZ5tJJ8gtHlZN9xdK6O13ZPD5JrNplcW7AycwtZfBgj0/Hx1NL4vXcPm9dpK5SFe3Thdcr2
0OtUep08rw87pl134tE+b9kefuArW9d/Yp7ETzyzRcX1TdxFGpQFnffZm9tZTtcYbre1OX8728zk
+RC7mowuJwuxTrBnvHC1R9Jcj65BFptia/P0NgbowgpxgeUS4zm77srGSI9c0ekYxiO/Ux35nRBv
9J1w5Hfqyt+5aXWyuT5nMqpFk+GhP1s6fPxI2vfQgjT9IHvHmDf2txGLMG+wr7NPSw+KS7aw0O6v
CGM/7ooez+YyNYvswNQqtHH+xcpKPX14gZ4Zm2Kh0+fcweRp33gWhIVZoKfevHxxflye39pZv2/2
aDAjNv1Cu4dWtnrm/eXI1GktS5jLBS8y+5uhPWGXJDkyowlu61a2mgecq2x207VSk1XdgjOAC+CJ
eWRf33By+hsPZ8Knbb6SLuqV9cCQmN3dtuH6XtLhraoHyqXkT2yNDtud3N6hmW/q2QifX888pPdG
WxeuO3DT7laD7bpPN7chzf6x2urg2jjfN/w7v9SjaXmdkh7mal4q00hQtH6+JfLlPfX98Rd67H/R
kZ77pY3xYYt6w2fp7EPqm5eqxWX6z39RPmLxvfGmVs+5e8Rj5hUhHF4RirkF9PBVHf84ceSj5NsR
i9i+KFf3+o+GQ7VyfjxaS0NSfylFwTWY9X/Ow2jqbCkcs3fwZh/PNcsmjwdd6jhX6hcutLV2frQ1
DZjkvqoO9ZXv/gj6Cmu6ObvpzpjnS2Z8tLY3SrZr/76nFZdNviahldlDPMwQO7/zwPVc4lgtmN8i
P/EBY+NfPmK/pns4y5Re5MQZB60urW1gMLSn0hqfHiGZ3sVvOHg2e5nFRnjw47jQ/sZ22qCro/E4
NTeXPTk49KtHf6ccDJ898+o09Hhgp3qE0VaQ8UD7zAwifbm5vXtlctQMzL8o5ibRvGvrXtU/d65M
GKinD65wc3s82yHe81KyiJNFs1RfxywdDgo+grGp9zl9Og2u9dGlnS0SlTcY004JnDizENRauNJc
U1//KtOTTuzHLX11uuARfS3dc3RtNOe7Foe3u3O+a7E40xa648B8W3R9NrfV0I/K271e1z58665f
Ge9xSo5xTF83z4j7N/c2UzOkKXN+sn3od0oRLfySGOR0yDFZkue8uXFw8POFE7OxmXYQFxRoqbLh
vbx38REa3INNd3G8mVYu/pve8fIuwdKV5KekFiwujA84pDLzDx9qxddPz6rX29zSuVMf/rpht+tY
iJsGC/b/8GMml/GGPv/JuTd4+HPzuz38ibMXf/hT95thUOzlGJK/Neu5W4kJYkOvF2p9+GGuxaWe
X4anptpD46gOLg92cHHmxtHw+R7Ng3d+fZ5tYNO7nTziv4Xf+MLOzkRm7JiOy/yTe7eCpZtcN+h+
YD0v93dS17c2tkyPhbk5au/1WCwi07z5xxO5fuRL9ZG50yMs4IF5uv8QK9lla6Yu28m5uy/8en9K
ld0Np9S0n08747i9M1meLWsnbuhCLOT/j98Os+tcxwzmDJcfNuc/H8XTzjaqx33c2YUOByj6Ls4e
dXVrZ40pgouQu3ljdGHtytbk0BmrUy97flHIs3A1J8sObFyPihHdwEmYTs1qNc6WxvRUrNRDRtb+
jOVbU+dkYT0/Kqw1n1viMVe7mWne3L4AbGl0+GUPvlCOFaXT1mSl9h75dvwGgU+Hl3A3dNL+x+k+
u+Ody7uTRxhHva4p0n2ag/HV61mch9+hpQcT8urBR7dgXc/v+/NyvZvrut68xTQ6sDFa3xnnIeKR
e5TXxzdWx6OLV7bWxlMHbMHFz+fYVpE1PnhtgQ955Hzf2fHMxwt5Vec6Rwyxh8kvHtjqX9rZmxxw
NMpDQ+Hj36xPPeOjx+0MDzO3EWsIZxoFkzPlC4FOvjYYHJG4zpPuxsnHG6YZlcvPqJGDGUY/8+BU
etX7efaZXcvJ6QWoyYnrZTn96E6sHxFBzSdMk7P7+yB7MfN9UzUKGCR/bWU+jrsQEtZ/mmLxunNJ
27nFeL/V8osm52m+tfIAyC+vqx1OXbbt4TzEXITOL39EFnExF5jWnfVlHLTBSrpGzEvl9Ks5iTg7
O3TFgUEaDs/1utofN4cycjNjnT7N6YqcmnCYfZqaqOu51EQVFt61bKsDGae5/p7LJhxeX+P07aYJ
gIV9VTjgmSrh3+X/5C8ejpzPv9HBAHZd54zyfu7VkRDfVl+des1HRdTn4tXTLp0Fjec7oTgc/Z17
5By+nTcth8PF+zMiB089HzJ0OF9qtmc4sF15aA5sN2dcEPC7nnUpPt7lcn42z67vLpsL6y63DNGT
aucThxf+1JTXnfa5s26Iujn0dM6LTNbGk3l7UC9Yi+K6c7gLC3O4WZw4i83sV50bSvNG7sjJWhyc
rPXhFSUWhyfr/F0PrUrV4bFWdYvXWMxoe3mcn/BH7cGyEZimu2wEsiE+tME8aqpMX7pcbNKyP2Aq
Po48ZVfP5ykfzrY0zUHjkh8p9tXBffJ8Ql8WxoCjY+WJi+taqIWBcsBAFbn/j56/TTHzDg5OvWpx
tjD1+mJ+6h2aZSvn1/Y2CR32++M8j4hp58WFFHRV94snXq/p20N2fbpG1osLdcSk5+VjsT28rC8a
zUNm9vD0qQ813xRrPB5tXFkfbaxc3pkOdY7Zar745ODFc37BgWVscPPmZZBla9uTxaTLoQ+Bht1y
KpdL3HIqF42AkqW+I5nbW9OL3LKxef9gfWttb+/skt2mpVtvOZV+eejD1L1LtwrzO/9rdWD+/eIn
U2uWrgegiVKUl+88cHZJkCmYXJp6afDA5a3tdO6lyWT39KlTV69eXb0aVnfGF09VRVHAHrA0ILe5
og0s5S+TUbrePsWIxNnE1FpUd4r8uK+H0CJIdqmS3KQE8UToUUqyu6zCKpzL+XgIc27oqv3P0QAU
o6rV/UpUgsXnChN6fw6q1AKCe+RbAsQgVvdDz6eE2LVBM2QgcWF4gREDLGfH0HFXDafnzyNkj6hz
QQoOuz68nPD4IGhQtcMSseHC/CVIixUinkUEPP0LYuWqHhYS0WwkcAIND3w8qzXsULBzVSLZTn91
QziFIowVsHR1cZCbintCjFHyan07PR6WtSn7Zp9DiSvtaahMWjURFH2N1C7qYQX/dSfO7xqBwwq5
DmiykU5u546zlMnsOMLzawpA6KtLcbRUg/n+LcO97ufXvwqGFDhHS6mrVneKdRZVo1iJMKyUipBV
2KAyR8y2QUAYTjP4cnw87NHOhVUvf47+AbJi0+8fuM+MCGM+srF0am48WunH7deUaN+JAnN6LGYN
CDvhG0PkOhTiYE1vX0g7uOY94cdGaCOdx/uk+/dICVb7xyWiKkV7bxVhmyzvDFLYKO+F47lsy2E+
TuehajII4s8r9fpwJqFWgzgt2qgdiuLSiaj02ohnBek1IhBTiq0SwizkLPPxEAlJkbpMP+dxyk58
o+hKwN/WwDGD7lVTmmOM21miU5RkqDCkzofxf3ZMsxS136qMdyLj3PfVvUgSx6a7M593bwMJC8xo
6J8h1Yr2PFRnkpfNg7ewzJLk1nV47kDfPHxnQruH3rskkbv+XvRymra9E8qbZCfSaIT2tB/mY01L
MYtC21dbPkMcN60Iu8UTnVoPlhZke8RWnmndKtM3i9vPN+W4iI0bI9RDUQNabb2FpgdhvEpS9NhS
pHOl1FgjIZceKfUMXMGVKI/7tKQGy6kh5wUjTD6Ga7qtOr9aX96JhmvdlGryrmrvzOfdW8xeevpJ
fs57c+M8fGt2SCOhQmRbLUWp2A0RUi5DNTPWrbj69o01IgWtyKJsrFENkJbh9HNULNAez8YaIn3x
j2dj3aHEIMtiY91hRaWtZ2PdivStnFnjNk0hS7/ZWrcIn6Hllj+XCA5UX9laI3IDKerUWjeVReGn
1hrSSvTupzZ7dpwt9+w422++3/RT883VISbM1hvSySDxW1vvaeNNzXPLy3ZxZr4llBra/c+R8pXY
rs13lzoR5uyp+e4CuhRhZr47yCyZ6Nl8z46z+Z4dZ/PdMRUZzNl8L/T5nP1GPgyO6an9hiQ+NcKQ
zpTQ6NT+xiAi5Kl9bkMpUY+p/W5TI0Pulj9uoKYXz7G/fuA21x2jYimaOT0H/Ri2LDMHJ310qbz1
nrULo8Glncsj9sKDaztX0gY617imT/dP3b319u2N5NGvjJKTO9peH1/bnYw2VgdD1cqS48NNXR18
7u4obVdU4716y6nduStc2do/SIdbm8mZIgeZnw3kafavXNe7VFZL2T/2vxfcrgq1nmkr4C8uDZxz
ONAm+bcr+Zph9gt82/W13bNLCkMt/PpNO5vb09/PTXso47dSLw7S/8/Bm7oa55qcd/Eb3VoWgzte
PrgwHqlRqZ6efnwqvfV/JY3w6p3B2sbeyeTLD/Z2r6UtyX+FbXDX9sYozYeN9BBb19KGfiPtdzeO
bIdbTu1Pj+tOXzaG6TnYGu6N1/fLzBVjTluu+66tepuxlRpqad4MzP9zzwGi6UW1jTxy1+Pd9dKN
zAk7yvTd/deY+9R40qXBZmqyvRVRDSwtdPz8rTbG6T6Xqls/b7S1jjEiQJwsUHWrDA+BOJmmjdFk
bXNLPAXECDa3r9jKLDyiLq7IHre+kG+dBuL9a1ubG2uT0fyJi89hhOPS4glHnOK3urC1Mkqbz61D
5zOqlaZMT5F2ej7ndv5Kc2JjPNpL1lUnHPHF+Q3pzgN0t/Bl3M8XylQG+cCsAvmAkBEUEFujSfrl
lb3RmHOXBnNYrjRH0q9uGz2wxmlwb/hrgvt4g7oxSl23eX60cf5avvLK5b2LS4cbOT/x/OTlxP1n
1fcG4x049ta2RuPJUp4YC7O7npvd9WMzu6t0o/XN8frWaLD+gI3G+jX/nVqgLBbcueRYd/fXl4tB
fSkt7dezC7MJvmCrlmYTfuGvg+PncMsd9av5Uabo8+GB6DT7bIBMtqcjYO/K+cub0/adfq4xtnTr
OSbAvGGaTdFd5uTs0X3xGw3+nHU+asDPneWc8bSvX7Gz/aLJ4NLa/aNBunNmc3np9KaLL5TpNJTc
nL6Zz/CoOr8C9cyV3aVb79Hfs2e+3tictzE7e5PrDOJH0j+3nMKkzFtsnfAITB8cKEsZffawBnDO
2E25U6Z2kFcGFbApSpdbMm6ce1y9tKNu1G9ufViD6Ae6rj20wVkwLAsm53pWZjbtmWWjtY2d7bTo
TdbOq9rj7NJKOePbnIZrNaEfQ2usF7uxMZ4R0tx696x5H4Upnl0mN83+sdtt/3ixtbLRWpn7/JDJ
5TNb3EOPdMgCjK6Njp4n+mA+3njPpZ2rg+Tip3G4z96TT2EtTVZ6b+G5+WCXtWpE465t7Y0WvbKq
2Lfb/PuxsdvXsb7zgdJyFUHg1XJ9Nflf6U/aV672eyuracO2wj+HVZG2cauoYK0SOh0gfpxO6FbC
ar+S9rIrTfryympIZ+t/rf7b761WK6u1/jmsB2m/NWhXm0Hk63GvS85eP0hfTt5e+WZWg+uvL2HO
Gzzaph5pcvTrIxfT2Yh4fC39i15LMcKDR72aPuyq8giefP4EAXSWjlpFj7YK6WYXd9Kbfbb+nlth
psvoI73QetocXEwGYai/BzL7N1qMH8FCfOAXi+vrwl4m72CU1vHvbznlJNAtmNHdya03LV+4su1t
zrJzeqxTA3N9LYEdPXVq8Np5GjORnA22RmsmONvcG+zmCvz7TF73or3BPa+525RpJwda28gX7Vwe
JHdn58IgLaZXRnjQ6TZpKp0UMRpMaRCp+YZppeQmU5o07ph2hRMw0pMBVS3XYU4bgAUavGBwdrD/
VpuCco5Hkyvj7cFGct4vp5uuXhxNbt8a8c+XX7trg5PODB46ky/wsrvvSpdYOrW2u7k0/Z06jt/q
N7PL76XrjMfLWl1PCmJ1InMG8aUL6QsvWJ4WDl1YVb+e29ybrE52Ll7cGi0vCQi+dHJw882uLdFX
L6x+yZX0xveMttL77YyXlwQUX50snVjlrKGTvunaHA2+9EvzQz00/2Dnr+xdW2bK0AXzz3Se1iEC
dfAezGuQrEc8ZYZZLulanDIrVTmbfpMf+tA1X7a1tbwkTyA9ePr49rX1S3PDbZN+2TxwqfQLYwlf
vbMxOuJJpmdPH+WhE4fefLy9scwb623X0mW3R1cHr9vcnnQvG4/Xri3zNUXldhgFr9HQvFdjcnkt
fZRHyvnJztryPWkabF9chcgmzd/xkGda293dShe5srWVRu6JnGPeHw9bo9Hu8uW9uTHH7e9OV9jc
G829/Zgz0uh57ebl0c6VyfL45ODynl/owBWTO7JsP3najS9YnsUJTqzaXU6vmatWbz6bBqk/POMz
5exd50R95g5MUzl12rXV8Ui74HvEm+P3XKLI1N86O/vW4KVpiqRfErTZTF7P0uB0+sVSHsPLR52f
Hmc2W0+k09OxXeUTDJC0r16edWf66MLsHdc2Nm4HxcdQgPtxebrynJyb6KNp84xWd8cC/b3C0Ojl
/EiMh/s1I6d3XZUtWk29fHn5xEmDnM7KqPkbmxcGyzfff2Lak3my74czUsu8ZvQlVzZTI0zfW185
9cYvfOMb9m77opfclv9+w2r+xwtOpSm8N1m+/8QNr+rNzdpAG49Bflrf4KjTNW/3J/xkfGU0NSWj
SZp0GLSXpM5hCwL35+6pZEyTG30lPctLdZWzS+mEUbKpG6PXveau4ZQdMz3nyTROgRGkb55O/1z6
/JXhFhQrK3ebGHQp9frmzipZ+lUHxFevjs4vgUQ4kdek1WTdtw+OfTXUeHXnvhOpwcfJ5R7P5t54
9U17O9vLmg3XuQRXmJrk+zXO2dodtI/+JG+1cm/Pfr0/EmcfQJ0z174atrl5NQ09kBeea31tsmDV
8rQ+1EX37FweiVdscJVnu8oG9OQgbXbW0nI7YXm7uLa5vXjtC5vba1vJ2Cxefa6jtdnYt4L6ryZO
nvKP3byZmxonB4K2yWK/ItmI1e3UMvOj/4i2PWqwT1v34Ay6TgccPb55tkvpQdLAzN2+8trkhTEo
MdSb60LRnGI8caFHPHhvPHuSaaNUay/t+TZ14QcH9O7ORrrc3Z97z2vTb2ZT5pJp7E4PXnnP5756
dU8ryuaFa8tpmIx3X5cuedcrTtvAjndfdlqrVyyrE6k3H2YCPfLJMr8aXe+V7oc+4NqxX8lf55X2
VmcHdlFOHvHCryr9xmH6wjd4i8WXhj/5yp6WF4SwXgrr3yGPkBXpEU68dOOTC4744qTL9/04rna9
10iu3NwF7S+8Ku0KVy+vPbBcnITGdbAyWN6fWekoT7gTaZk8wg7mS6ULn7lxC+ZbH2FAPh5zyFUO
fmO6eB+0RA6vHGWILu+ksbexc3X7kC06yg49kiuub5EPOzk4uKGxkdj1wr//zDiQ6Xe7q2Lwnrkp
+vDM7NeclMYWy4pG09wp2MI0xicvmy6ly0vzoaD0JHYfl5OjerBV8q7wEb9GXn6yP7TQHHmn+nFc
6rB9vdvjl53fjII8mU+yR2lCqTxGgdYckz7wBDnS/KieYH99JFxwZXeQ9pOzHUE6XxtMbwcX7jp1
4A7f0huOR3LLhQvODeZHcc35hcqXZCWEH5zTV4n6EP60z5185Idztu1HP3SCdTVt4/Ne/ZZTGch5
yoTzf9EE+I//PP7z+M/jP4//PP7z+M/jP4//PP7z+M/jP4//PP7z+M/jP4//PP7z+M/jP/+F/vx/
2JswOwCwBAA=
__VPN_STEP_EOF__
}


main "$@"
