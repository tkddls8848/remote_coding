#!/usr/bin/env bash
# 호스트 보안 기준선 점검. 에이전트 서버 종류(herdr / Paseo)와 무관한 항목만 본다.
#
#   실행 위치: 서버 (ubuntu 계정)
#   ./util/verify-security.sh
#
# verify-host.sh 와 verify-stock-host.sh 가 끝에서 이 스크립트를 부르므로 일일 점검
# (agent-host-verify.timer)에도 들어간다. 아무것도 바꾸지 않는다 — 실패해도 끝까지 확인한 뒤
# 비정상 종료한다. 고치는 쪽은 install/01 · 04 · 07 · 09 다.

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set +e

fail=0
check() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$label"; else warn "$label — 실패"; fail=1; fi
}

# 관리 계정과 에이전트 계정 (같으면 한 번만).
accounts=(ubuntu)
[ "$AGENT_USER" = ubuntu ] || accounts+=("$AGENT_USER")

# --- SSH --------------------------------------------------------------------
say "SSH 기준선 (install/09-host-hardening.sh)"
check "sshd 설정 유효" sudo sshd -t
check "sshd 전역 드롭인" sudo test -f /etc/ssh/sshd_config.d/01-agent-host-hardening.conf
sshd_effective="$(sudo sshd -T 2>/dev/null)"
for want in 'permitrootlogin no' 'kbdinteractiveauthentication no' 'permitemptypasswords no' 'x11forwarding no'; do
    check "sshd $want" grep -qix "$want" <<<"$sshd_effective"
done
for account in "${accounts[@]}"; do
    id "$account" >/dev/null 2>&1 || continue
    account_effective="$(sudo sshd -T -C "user=$account,host=localhost,addr=127.0.0.1" 2>/dev/null)"
    check "$account SSH 비밀번호 인증 차단" grep -qix 'passwordauthentication no' <<<"$account_effective"
    check "$account SSH 공개키 인증" grep -qix 'pubkeyauthentication yes' <<<"$account_effective"
done
# 선언한 비밀번호 정책(lib.sh 의 agent_password_action)이 잠금이면 실제로 잠겨 있어야 한다.
if [ -z "$AGENT_USER_PASSWORD" ] && [ "$AGENT_SUDO" != password ] && [ "$AGENT_USER_PASSWORD_LOCK" = 1 ]; then
    check "$AGENT_USER 로컬 비밀번호 잠김" bash -c \
        '[ "$(sudo passwd -S "$1" | awk "{print \$2}")" = L ]' bash "$AGENT_USER"
fi

# --- 방화벽 · 노출 ----------------------------------------------------------
say "방화벽 · 노출"
ufw_status="$(sudo ufw status verbose 2>/dev/null)"
check "UFW 활성" grep -q 'Status: active' <<<"$ufw_status"
check "UFW 기본 정책: 들어오는 연결 거부" grep -q 'deny (incoming)' <<<"$ufw_status"

# loopback · Tailscale 주소 밖에서 듣는 TCP 포트는 허용 목록(ALLOWED_PUBLIC_TCP_PORTS)에 있어야 한다.
# UFW 가 막고 있더라도, 의도하지 않은 0.0.0.0 바인딩은 방화벽 규칙 하나가 풀리는 순간 노출이다.
exposed="$(sudo ss -H -tln 2>/dev/null | unexpected_listeners "$ALLOWED_PUBLIC_TCP_PORTS")"
if [ -z "$exposed" ]; then
    ok "예상 밖 리스너 없음 (허용: $ALLOWED_PUBLIC_TCP_PORTS)"
else
    warn "허용 목록에 없는 포트가 loopback 밖에서 듣고 있다: $(tr '\n' ' ' <<<"$exposed")"
    warn "  서비스가 127.0.0.1 에 묶이게 고치거나, 의도한 포트면 .env 의 ALLOWED_PUBLIC_TCP_PORTS 에 더한다."
    fail=1
fi

if command -v tailscale >/dev/null 2>&1; then
    serve_json="$(sudo tailscale serve status --json 2>/dev/null || echo '{}')"
    [ -n "$serve_json" ] || serve_json='{}'
    # Funnel 은 tailnet 밖(인터넷 전체)으로 연다. 이 호스트에서 쓰는 Funnel 은 없다.
    check "Tailscale Funnel 꺼짐 (인터넷 공개 없음)" \
        jq -e '(.AllowFunnel // {}) | to_entries | any(.value == true) | not' <<<"$serve_json"
fi

if [ "$AGENT_SERVER" = paseo ]; then
    paseo_env="$(systemctl show paseo-server.service -p Environment --value 2>/dev/null)"
    check "Paseo listen 주소가 loopback 으로 고정됨" grep -q "PASEO_LISTEN=127\.0\.0\.1:" <<<"$paseo_env"
    check "Paseo relay 꺼짐" grep -q 'PASEO_RELAY_ENABLED=false' <<<"$paseo_env"
fi

# --- 권한 -------------------------------------------------------------------
say "권한 · 비밀"
if [ "$SUDO_IO_LOG" = on ]; then
    check "sudo I/O 로깅 켜짐" sudo grep -q log_output /etc/sudoers.d/55-agent-sudo-log
    check "sudo I/O 로그 보존 기간 설정" test -f /etc/tmpfiles.d/agent-host-sudo-io.conf
fi
check "sudoers 문법 유효" sudo visudo -c -q

# sudo 를 쓰는 정책인데 에이전트 서버가 NoNewPrivileges 로 돌면 그 안의 sudo 가 전부 실패한다.
# 유닛 옵션의 암묵적 결과라 설정 파일만 봐서는 보이지 않는다 — 실행 중인 프로세스에서 확인한다.
agent_unit="$HERDR_UNIT"
agent_pid="$(systemctl show "$agent_unit" -p MainPID --value 2>/dev/null)"
if [ -n "$agent_pid" ] && [ "$agent_pid" != 0 ]; then
    no_new_privs="$(sudo awk '/^NoNewPrivs:/ {print $2}' "/proc/$agent_pid/status" 2>/dev/null)"
    if [ "$AGENT_SUDO" = off ]; then
        check "$agent_unit NoNewPrivileges 적용 (AGENT_SUDO=off)" test "$no_new_privs" = 1
    else
        check "$agent_unit 안에서 sudo 가능 (NoNewPrivs=0)" test "$no_new_privs" = 0
    fi
    check "$agent_unit 메모리 상한" bash -c \
        '[ "$(systemctl show "$1" -p MemoryMax --value)" != infinity ]' bash "$agent_unit"
fi

# 비밀이 든 파일은 소유자만 읽는다.
secret_mode_ok() {   # 그룹·기타 권한이 하나도 없어야 한다
    local mode
    mode="$(sudo stat -c %a "$1" 2>/dev/null)" || return 1
    [ "${mode: -2}" = 00 ]
}
check "호스트 .env 권한 ($ENV_FILE)" secret_mode_ok "$ENV_FILE"
if sudo test -e /etc/agent-host/alert.env; then
    check "알림 웹훅 설정 권한" secret_mode_ok /etc/agent-host/alert.env
fi
while IFS= read -r app_env; do
    [ -n "$app_env" ] || continue
    check "입주 앱 비밀 권한 ($app_env)" secret_mode_ok "$app_env"
done < <(sudo find /srv -maxdepth 2 -name '.env' -type f 2>/dev/null)
# 설치기는 앱 비밀을 /srv 로 옮긴 뒤 전송용 사본을 지운다. 남아 있으면 비밀이 두 벌이다.
if [ -e "$ROOT_DIR/.stock-chatbot.env" ]; then
    warn "전송용 앱 비밀 사본이 남아 있다: $ROOT_DIR/.stock-chatbot.env (install/08-stock-chatbot.sh 가 지운다)"
    fail=1
fi

# --- 패치 -------------------------------------------------------------------
say "패치"
check "보안 패치 자동 적용 켜짐" grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades
check "재부팅 정책 선언됨" test -f /etc/apt/apt.conf.d/52agent-host-unattended
check "apt-daily-upgrade.timer 활성" systemctl is-active --quiet apt-daily-upgrade.timer
check "패키지 갱신이 에이전트 서버를 재시작하지 않음" test -f /etc/needrestart/conf.d/60-agent-host.conf
# 외부 저장소(Tailscale, NodeSource)는 기본 자동 패치 대상이 아니다. 대상에 들어 있는지 보고,
# 그래도 밀려 있으면 알린다. 색인 갱신과 자동 패치 사이에는 하루 남짓 차이가 날 수 있으므로
# 버전 차이 자체는 실패로 세지 않는다 — 대상에서 빠져 있는 것만 실패다.
apt_origins="$(apt-config dump 2>/dev/null | grep -i 'Unattended-Upgrade::Origins-Pattern' || true)"
for repo in pkgs.tailscale.com deb.nodesource.com; do
    check "자동 보안 패치 대상: $repo" grep -q "site=$repo" <<<"$apt_origins"
done
for pkg in tailscale nodejs; do
    policy="$(apt-cache policy "$pkg" 2>/dev/null)"
    installed="$(awk '/Installed:/ {print $2; exit}' <<<"$policy")"
    candidate="$(awk '/Candidate:/ {print $2; exit}' <<<"$policy")"
    if [ -z "$installed" ] || [ "$installed" = "(none)" ]; then
        continue
    elif [ "$installed" = "$candidate" ]; then
        ok "$pkg 최신 ($installed)"
    else
        warn "$pkg 갱신 대기: $installed → $candidate (다음 자동 패치에서 올라간다. 바로 하려면 sudo apt-get install --only-upgrade $pkg)"
    fi
done
if [ -f /var/run/reboot-required ]; then
    # 실패로 세지 않는다 — 새 호스트는 첫 패치 직후 늘 이 상태다. 알림은 자원 감시가 하루 한 번 보낸다.
    warn "재부팅 대기 중 — 깔린 보안 패치가 아직 적용되지 않았다 (실행 커널 $(uname -r))."
    warn "  작업을 정리한 뒤 sudo systemctl reboot. 자동으로 하려면 .env 의 AUTO_REBOOT_TIME."
else
    ok "재부팅 대기 없음 (커널 $(uname -r))"
fi

# --- 감사 · 드리프트 --------------------------------------------------------
say "감사 · 드리프트"
check "auditd active" systemctl is-active --quiet auditd
check "감사 규칙 적재됨" bash -c 'sudo auditctl -l 2>/dev/null | grep -q agent_privesc'
check "알림 경로" test -x "$NOTIFY_BIN"
check "네트워크 sysctl" bash -c '[ "$(sysctl -n net.ipv4.conf.all.accept_redirects)" = 0 ]'

drift_check() {
    local label="$1" baseline="$BASELINE_DIR/$2.sha256" path="$3"
    if ! sudo test -f "$baseline"; then
        warn "$label — 기준값 없음 (해당 install 스크립트를 다시 돌리면 기록된다)"
        fail=1
        return
    fi
    check "$label" bash -c \
        '[ "$(sudo cat "$1")" = "$(sudo sha256sum "$2" 2>/dev/null | awk "{print \$1}")" ]' bash "$baseline" "$path"
}
drift_check "sshd 전역 드롭인 무변경" sshd-hardening /etc/ssh/sshd_config.d/01-agent-host-hardening.conf
if [ "$AGENT_SERVER" = paseo ]; then
    drift_check "paseo-server 유닛 무변경" paseo-server /etc/systemd/system/paseo-server.service
fi

# --- 버전 (기록용) ----------------------------------------------------------
# 실패로 세지 않는다. 서버를 다시 세울 때 같은 조합을 받으려면 이 값을 .env 에 고정한다
# (NODE_MAJOR, CODEX_VERSION, CLAUDE_CODE_VERSION, PASEO_VERSION, HERDR_VERSION).
say "설치된 버전"
version_of() { as_agent "$@" 2>/dev/null | head -1; }
printf '       %-12s %s\n' \
    OS         "$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-?}")" \
    kernel     "$(uname -r)" \
    node       "$(node -v 2>/dev/null || echo 없음)" \
    codex      "$(version_of codex --version || true)" \
    claude     "$(version_of claude --version || true)" \
    "$AGENT_SERVER" "$(version_of "$AGENT_SERVER" --version || true)" \
    tailscale  "$(tailscale version 2>/dev/null | head -1)"

echo
[ "$fail" -eq 0 ] && ok "보안 기준선 통과" || warn "보안 기준선에 실패 항목이 있다 (위 참고)"
exit "$fail"
