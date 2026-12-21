#!/usr/bin/env bash
# 이미 운영 중인 호스트에 호스트 수준 기준선만 다시 건다.
#
#   실행 위치: 서버 (ubuntu 계정)
#   로컬에서는: ./scripts/util/provision-host.sh --skip-apply --host-only
#
# 하는 일: OS 패치 정책 · 계정/sudo/방화벽 · sshd 전역 정책 · Paseo 유닛 · 감시/감사,
#          그리고 보안 기준선 점검.
#          herdr 서버의 유닛은 여기서 고치지 않는다 — 유닛을 만드는 04-herdr-server.sh 는 바이너리도
#          새로 받기 때문이다. herdr 호스트의 유닛까지 맞추려면 그 스크립트를 따로 실행한다.
# 하지 않는 일: 입주 앱 설치·재배포(08), 저장소 클론(05), 에이전트 CLI 재설치(02),
#               Tailscale 재인증(03). 운영 중인 앱의 코드·데이터·예약 작업은 건드리지 않는다.
# 실행 중인 에이전트 서버는 재시작하지 않는다 (유닛·설정 변경은 다음 재시작부터 적용).
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

case "$AGENT_SERVER" in
    paseo|herdr) ;;
    *) die "AGENT_SERVER 는 paseo 또는 herdr 여야 한다 (현재: $AGENT_SERVER)." ;;
esac
# .env 의 선언과 실제로 깔린 서버가 다르면 감시가 없는 유닛을 지켜보며 매일 거짓 알림을 낸다.
other=herdr
[ "$AGENT_SERVER" = herdr ] && other=paseo
if ! systemctl cat "${AGENT_SERVER}-server.service" >/dev/null 2>&1 \
    && systemctl cat "${other}-server.service" >/dev/null 2>&1; then
    die "이 호스트의 에이전트 서버는 $other 인데 .env 는 AGENT_SERVER=$AGENT_SERVER 다.
  로컬 .env 에 AGENT_SERVER=$other 를 적고 다시 동기화할 것 (provision-host.sh --host-only 는 스스로 맞춘다)."
fi

bash "$SCRIPT_DIR/install/01-host-base.sh"
# 계정 비밀번호 잠금 · sudo 정책과 I/O 로그 · 호스트 방화벽까지만 (에이전트 서버 설치는 하지 않는다).
bash "$SCRIPT_DIR/install/04-herdr-server.sh" --account-only
bash "$SCRIPT_DIR/install/09-host-hardening.sh"
if [ "$AGENT_SERVER" = paseo ]; then
    bash "$SCRIPT_DIR/install/04-paseo-server.sh"
else
    warn "herdr-server 유닛은 고치지 않았다. 유닛까지 맞추려면 ./install/04-herdr-server.sh 를 따로 실행할 것."
fi
bash "$SCRIPT_DIR/install/07-monitoring.sh"

if bash "$UTIL_DIR/verify-security.sh"; then
    ok "호스트 기준선 적용 완료"
else
    warn "기준선을 적용했지만 점검에 실패 항목이 있다. 위 출력을 보고 고친 뒤 ./util/verify-security.sh 로 다시 확인할 것."
    exit 1
fi
