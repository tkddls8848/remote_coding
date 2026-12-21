#!/usr/bin/env bash
# New host only: install the current production revision without starting writers.
set -euo pipefail
: "${EXPECTED_PRIVATE_IP:?Set the verified NEW host private IP}"
: "${APP_REVISION:?Set the exact source production commit}"
hostname -I | tr ' ' '\n' | grep -qxF "$EXPECTED_PRIVATE_IP" || {
    echo 'Wrong host: staging aborted' >&2; exit 1;
}
app=/srv/stock-chatbot
test -s "$app/.env"
test -s "$app/requirements.lock.txt"
if [ ! -d "$app/.git" ]; then
    git -C "$app" init
    git -C "$app" remote add origin https://github.com/tkddls8848/stock_chatbot.git
fi
git -C "$app" fetch origin main
# The initial data copy contains the repository's empty directory marker.
if [ -f "$app/storage/.gitkeep" ] && [ ! -s "$app/storage/.gitkeep" ] && \
    ! git -C "$app" ls-files --error-unmatch storage/.gitkeep >/dev/null 2>&1; then
    rm -f "$app/storage/.gitkeep"
fi
git -C "$app" checkout -B main "$APP_REVISION"

# Keep upstream installation logic, but prevent timer starts and do not create
# cron jobs. These exact replacements fail closed if upstream changes.
python3 - "$app" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]) / 'infra/scripts'
s = (p / 'install-shared-host.sh').read_text()
assert 'systemctl enable --now' in s
s = s.replace('systemctl enable --now', 'systemctl disable')
cron = 'install -o root -g root -m 0644 "$cron_rendered" /etc/cron.d/stock-chatbot-backup'
assert cron in s
s = s.replace(cron, ': # No cron migration requested')
(p / '.migration-install.sh').write_text(s)
PY
trap 'rm -f "$app/infra/scripts/.migration-install.sh"' EXIT
sudo env DEBIAN_FRONTEND=noninteractive bash "$app/infra/scripts/.migration-install.sh"
python3 -m venv "$app/shorts/.venv"
"$app/shorts/.venv/bin/pip" install -q -e "$app/shorts"
sudo install -d /etc/systemd/system/polymarket-shorts.service.d
printf '[Service]\nUser=ubuntu\nGroup=ubuntu\n' | sudo tee /etc/systemd/system/polymarket-shorts.service.d/runtime-account.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl disable stock-chatbot.service stock-chatbot-web.service \
    stock-chatbot-polymarket-refresh.timer stock-chatbot-newsletter.timer polymarket-shorts.timer
for unit in stock-chatbot stock-chatbot-newsletter stock-chatbot-polymarket-refresh polymarket-shorts; do
    if systemctl is-active --quiet "$unit.service"; then
        echo "Unexpected writer running: $unit" >&2; exit 1
    fi
done
mkdir -p "$HOME/workspace"
if [ ! -d "$HOME/workspace/stock_chatbot/.git" ]; then
    git clone https://github.com/tkddls8848/stock_chatbot.git "$HOME/workspace/stock_chatbot"
fi
"$HOME/.local/bin/paseo" --host 127.0.0.1:6767 project create "$HOME/workspace/stock_chatbot"
echo APP_STAGED_WITH_WRITERS_DISABLED
