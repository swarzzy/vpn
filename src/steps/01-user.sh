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
