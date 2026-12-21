#!/usr/bin/env bash
# 최초 설치에도 통과 가능한 호스트/봇 점검. Caddy/백업 산출물은 앱의 전체 점검에 맡긴다.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fail=0
check() { if "$@" >/dev/null 2>&1; then ok "$*"; else warn "실패: $*"; fail=1; fi; }
for unit in paseo-server.service stock-chatbot.service stock-chatbot-web.service stock-chatbot-polymarket-refresh.timer; do
    check systemctl is-active --quiet "$unit"
    check systemctl is-enabled --quiet "$unit"
done
check curl -fsS --max-time 10 "http://127.0.0.1:${PASEO_PORT:-6767}/api/health"
check curl -fsS --max-time 10 http://127.0.0.1:8788/
for bin in claude codex paseo; do
    check as_agent "$(agent_home)/.local/bin/$bin" --version
done
check as_agent test -w "$(agent_home)/.local/lib/node_modules"
check as_agent test -w "$(agent_home)/.npm"
check as_agent test -w /srv/stock-chatbot
# 앱 백업 cron 은 앱 설치기가 만든다. 서버 이관으로 세운 호스트처럼 cron 을 의도적으로 두지
# 않은 곳은 .env 에 STOCK_CHATBOT_BACKUP_CRON=0 을 적는다 (그렇지 않으면 일일 점검이 매일 실패한다).
if [ "${STOCK_CHATBOT_BACKUP_CRON:-1}" = 1 ]; then
    check test -f /etc/cron.d/stock-chatbot-backup
fi
check bash -c '[ "$(stat -c "%U:%G %a" /srv/stock-chatbot/.env)" = "ubuntu:ubuntu 600" ]'
check bash -c 'case "$(timedatectl show -p Timezone --value)" in UTC|Etc/UTC) ;; *) exit 1 ;; esac'
# 감시 타이머가 멈춰 있으면 장애·드리프트가 조용히 지나간다.
for timer in herdr-watch agent-host-resource-watch agent-host-token-check agent-host-verify; do
    check systemctl is-active --quiet "$timer.timer"
done
# 호스트 보안 기준선 (sshd 전역 정책, 노출된 리스너, 패치, 드리프트).
# 설치 직후에는 setup-stock-host.sh 가 따로 불러 결과를 구분해서 보여 준다.
if [ "${VERIFY_SKIP_SECURITY:-0}" != 1 ]; then
    bash "$UTIL_DIR/verify-security.sh" || fail=1
fi
exit "$fail"
