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
