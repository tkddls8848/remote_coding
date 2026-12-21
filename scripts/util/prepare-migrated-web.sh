#!/usr/bin/env bash
set -euo pipefail
: "${EXPECTED_PRIVATE_IP:?Set verified new host private IP}"
: "${SOURCE_PRIVATE_IP:?Set verified old host private IP}"
hostname -I | tr ' ' '\n' | grep -qxF "$EXPECTED_PRIVATE_IP"
sudo systemctl stop caddy
sudo cp -a /var/lib/migration-caddy/etc/caddy/. /etc/caddy/
sudo cp -a /var/lib/migration-caddy/var/lib/caddy/. /var/lib/caddy/
sudo chown -R caddy:caddy /var/lib/caddy
sudo chown -R root:caddy /etc/caddy
sudo python3 - "$SOURCE_PRIVATE_IP" "$EXPECTED_PRIVATE_IP" <<'PY'
from pathlib import Path
import sys
p = Path('/etc/caddy/Caddyfile')
s = p.read_text()
assert 'bind ' + sys.argv[1] in s
p.write_text(s.replace('bind ' + sys.argv[1], 'bind ' + sys.argv[2]))
PY
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl start stock-chatbot-web
sudo systemctl start caddy
curl --retry 5 --retry-connrefused --retry-delay 2 -fsS -o /dev/null http://127.0.0.1:8788/
curl --resolve "nunchi.live:443:$EXPECTED_PRIVATE_IP" -fsS -o /dev/null https://nunchi.live/
echo STAGED_HTTPS_WEB_OK
