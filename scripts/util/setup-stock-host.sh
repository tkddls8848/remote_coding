#!/usr/bin/env bash
# 원격에서 실행. 최초 Tailscale 인증은 표시된 URL에서 완료하면 계속된다.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "$AGENT_USER" = ubuntu ] || die "통합 설치는 ubuntu 계정용이다."
[ "$AGENT_SUDO" = nopasswd ] || die "통합 설치는 AGENT_SUDO=nopasswd 가 필요하다."
[ "$AGENT_SERVER" = paseo ] || die "통합 설치는 AGENT_SERVER=paseo 가 필요하다. provision-host.sh로 동기화한다."
for legacy in orca-serve.service herdr-server.service; do
    systemctl is-active --quiet "$legacy" && die "$legacy 실행 중: 기존 작업을 마치고 중지한 뒤 재실행한다."
    # 지금은 정지했지만 재부팅 때 다시 켜지는 구형 코딩 서버를 방지한다.
    sudo systemctl disable "$legacy" 2>/dev/null || true
done
bash "$SCRIPT_DIR/install/01-host-base.sh"
bash "$SCRIPT_DIR/install/02-agent-cli.sh"
bash "$SCRIPT_DIR/install/03-private-network.sh"
bash "$SCRIPT_DIR/install/04-herdr-server.sh" --account-only
bash "$SCRIPT_DIR/install/06-vscode-remote.sh"
# 공개키가 등록된 뒤에 sshd 전역 정책(전 계정 키 인증 전용)을 건다.
bash "$SCRIPT_DIR/install/09-host-hardening.sh"
bash "$SCRIPT_DIR/install/04-paseo-server.sh"
bash "$SCRIPT_DIR/install/08-stock-chatbot.sh"
bash "$SCRIPT_DIR/install/07-monitoring.sh"
if ! as_agent "$(agent_home)/.local/bin/codex" login status >/dev/null 2>&1; then
    as_agent "$(agent_home)/.local/bin/codex" login --device-auth
fi
if ! as_agent gh auth status >/dev/null 2>&1; then
    as_agent gh auth login --hostname github.com --git-protocol https --web
fi
as_agent gh auth setup-git
# 서비스가 실제로 떴는지는 설치의 성패다. 보안 기준선은 따로 본다 — 실패 항목이 있어도
# 설치를 되돌릴 일은 아니므로 관리 PC 등록까지는 이어 가고, 크게 알린다. 일일 점검
# (agent-host-verify.timer)은 둘을 함께 보고 실패하면 알림을 보낸다.
VERIFY_SKIP_SECURITY=1 bash "$UTIL_DIR/verify-stock-host.sh"
if ! bash "$UTIL_DIR/verify-security.sh"; then
    warn "보안 기준선에 실패 항목이 있다. 위 출력을 보고 고친 뒤 ./util/verify-security.sh 로 다시 확인할 것."
fi
ok "호스트와 stock_chatbot 설치 완료"
warn "Claude를 쓸 경우 ubuntu 계정에서 claude auth login 을 실행한다."
