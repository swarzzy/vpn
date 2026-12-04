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

VPN_SETUP_VERSION="@VERSION@"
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
@STEPS@

main "$@"
