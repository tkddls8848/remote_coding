#!/usr/bin/env bash
# 앱 저장소가 소유한 설치기를 호출하는 통합 어댑터. 유닛/venv는 복제하지 않는다.
. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

[ "$AGENT_USER" = ubuntu ] || die "앱 systemd 유닛은 ubuntu 계정용이다."
app=/srv/stock-chatbot
source_env="$ROOT_DIR/.stock-chatbot.env"
repo=https://github.com/tkddls8848/stock_chatbot.git
branch="${STOCK_CHATBOT_BRANCH:-main}"
git check-ref-format --branch "$branch" >/dev/null
[ -s "$source_env" ] || sudo test -s "$app/.env" || die "stock_chatbot 운영 .env가 없다."
sudo install -d -o ubuntu -g ubuntu -m 0750 "$app"
if sudo test -d "$app/.git"; then
    [ "$(as_agent git -C "$app" remote get-url origin)" = "$repo" ] || die "앱 origin이 기대한 저장소와 다르다."
    [ -z "$(as_agent git -C "$app" status --porcelain --untracked-files=no)" ] || die "앱에 미커밋 변경이 있다. 덮어쓰지 않는다."
    [ "$(as_agent git -C "$app" branch --show-current)" = "$branch" ] || die "앱 브랜치가 $branch 와 다르다."
    retry 3 as_agent env GIT_TERMINAL_PROMPT=0 git -C "$app" fetch origin "$branch"
    as_agent git -C "$app" merge --ff-only "origin/$branch"
else
    retry 3 as_agent env GIT_TERMINAL_PROMPT=0 git clone --branch "$branch" --single-branch "$repo" "$app"
fi
if [ -s "$source_env" ]; then
    sudo install -o ubuntu -g ubuntu -m 0600 "$source_env" "$app/.env"
    rm -f "$source_env"
fi
# 코딩 중인 수정이 운영 봇에 곧바로 섞이지 않게 별도 개발 체크아웃을 등록한다.
workspace="$(agent_home)/workspace"
dev="$workspace/stock_chatbot"
sudo install -d -o ubuntu -g ubuntu -m 0750 "$workspace"
if sudo test -d "$dev/.git"; then
    [ "$(as_agent git -C "$dev" remote get-url origin)" = "$repo" ] || die "개발 저장소 origin이 다르다."
    retry 3 as_agent env GIT_TERMINAL_PROMPT=0 git -C "$dev" fetch origin
else
    retry 3 as_agent env GIT_TERMINAL_PROMPT=0 git clone --branch "$branch" "$repo" "$dev"
fi
# 프로젝트 등록은 코딩 편의다. 실패가 운영 봇 배포를 막지 않게 한다 (비밀번호를 건 데몬은
# CLI 에도 비밀번호를 요구한다).
as_agent "$(agent_home)/.local/bin/paseo" --host "127.0.0.1:${PASEO_PORT:-6767}" project create "$dev" \
    || warn "Paseo 프로젝트 등록 실패 — ubuntu 셸에서 직접: paseo project create $dev"
snapshot="${AUTO_SNAPSHOT_TIME_UTC:-19:00}"
[[ "$snapshot" =~ ^(0[1-9]|1[0-9]|2[0-3]):00$ ]] || die "앱 백업 계약상 스냅샷은 01:00~23:00 UTC 정시여야 한다."
backup_hour="$((10#${snapshot%%:*} - 1))"
sudo env AUTO_SNAPSHOT_TIME_UTC="$snapshot" BACKUP_HOUR_UTC="$backup_hour" \
    bash "$app/infra/scripts/install-shared-host.sh"
# 토큰 값이나 인증 URL을 출력하지 않고 Telegram 인증·롱폴링 가능 여부를 확인한다.
as_agent "$app/venv/bin/python" - "$app" <<'PY'
import json
import sys
import urllib.request
from dotenv import dotenv_values

config = dotenv_values(sys.argv[1] + "/.env")
try:
    token = config["TELEGRAM_BOT_TOKEN"]
    chat = int(config["TELEGRAM_CHAT_ID"])
    allowed = {int(x.strip()) for x in config["ALLOWED_CHAT_IDS"].split(",") if x.strip()}
    if chat not in allowed:
        raise ValueError("chat not allowed")
    for method in ("getMe", "getWebhookInfo"):
        with urllib.request.urlopen("https://api.telegram.org/bot" + token + "/" + method, timeout=20) as response:
            data = json.load(response)
        if not data.get("ok") or (method == "getWebhookInfo" and data["result"].get("url")):
            raise ValueError("Telegram auth/webhook")
except Exception:
    sys.exit("Telegram 사전 검사 실패: 토큰·허용 chat ID·네트워크·기존 webhook을 확인한다. 비밀값은 출력하지 않았다.")
PY
started_at="$(date '+%Y-%m-%d %H:%M:%S')"
sudo systemctl enable stock-chatbot.service stock-chatbot-web.service stock-chatbot-polymarket-refresh.timer
sudo systemctl restart stock-chatbot.service stock-chatbot-web.service
sudo systemctl start stock-chatbot-polymarket-refresh.timer
retry 6 curl -fsS --max-time 10 http://127.0.0.1:8788/ >/dev/null
for _ in 1 2 3; do
    sleep 10
    sudo systemctl is-active --quiet stock-chatbot.service
    [ "$(sudo systemctl show stock-chatbot.service -p NRestarts --value)" = 0 ] \
        || die "봇이 기동 직후 재시작했다. journalctl -u stock-chatbot 으로 원인을 확인한다."
done
for unit in stock-chatbot.service stock-chatbot-web.service stock-chatbot-polymarket-refresh.timer; do
    sudo systemctl is-active --quiet "$unit"
    sudo systemctl is-enabled --quiet "$unit"
done
if sudo journalctl -u stock-chatbot.service --since "$started_at" --no-pager -o cat \
    | grep -Eq 'terminated by other getUpdates|telegram.error.(Conflict|InvalidToken)'; then
    die "Telegram 토큰 충돌 또는 인증 오류. 같은 토큰으로 실행 중인 다른 봇을 중지하고 다시 점검한다."
fi
ok "stock_chatbot 봇·웹·timer 기동 완료"
warn "전체 운영 점검: sudo $app/infra/scripts/verify-app.sh (공개 Caddy·일일 백업까지 준비한 뒤 실행)"
