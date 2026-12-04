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
