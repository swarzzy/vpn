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
