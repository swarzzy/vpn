#!/usr/bin/env bash
# Assemble vpn-setup.sh from src/main.sh and the step scripts in src/steps (each becomes a body_<name> function).
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(git describe --tags --always --dirty 2>/dev/null || echo dev)
D=__VPN_STEP_EOF__
steps=$(mktemp)
for f in src/steps/*.sh; do
  n=$(basename "$f" .sh); fn="body_${n//-/_}"
  ! grep -qx "$D" "$f" || { echo "$f contains the heredoc delimiter" >&2; exit 1; }
  { printf '%s() { cat <<'"'"'%s'"'"'\n' "$fn" "$D"; cat "$f"; printf '%s\n}\n\n' "$D"; } >> "$steps"
done
# the decoy site: index.html with the Ente wordmark inlined, images, fonts, licenses -> base64 tarball
dd=$(mktemp -d); trap 'rm -rf "$steps" "$dd"' EXIT
python3 - src/decoy/index.src.html src/decoy/wordmark.inc "$dd/index.html" <<'PY2'
import sys
src, wm, out = sys.argv[1:4]
open(out, "w").write(open(src).read().replace("@WORDMARK@", open(wm).read().strip()))
PY2
cp -r src/decoy/images src/decoy/fonts "$dd/"; cp src/decoy/LICENSE-ente.txt "$dd/LICENSE.txt"
{ printf 'body_decoy_tgz() { cat <<'"'"'%s'"'"'\n' "$D"
  tar -C "$dd" --owner=0 --group=0 --sort=name --mtime=2026-01-01 -czf - . | base64 -w 76
  printf '%s\n}\n\n' "$D"; } >> "$steps"
awk -v sf="$steps" -v ver="$VERSION" '
  /^@STEPS@$/ { while ((getline l < sf) > 0) print l; next }
  { gsub(/@VERSION@/, ver); print }' src/main.sh > vpn-setup.sh
chmod 755 vpn-setup.sh
bash -n vpn-setup.sh
echo "built vpn-setup.sh ($VERSION, $(wc -l < vpn-setup.sh) lines)"
