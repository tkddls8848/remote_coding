#!/usr/bin/env bash
# 서버 쪽 점검. 실패해도 끝까지 확인한 뒤 비정상 종료한다.

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set +e

fail=0
check() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$label"; else warn "$label — 실패"; fail=1; fi
}

say "herdr 상시 서비스"
check "$HERDR_UNIT active" systemctl is-active --quiet "$HERDR_UNIT"
check "$HERDR_UNIT 부팅 시 자동 시작" systemctl is-enabled --quiet "$HERDR_UNIT"
check "herdr 실행 계정" test "$(systemctl show "$HERDR_UNIT" -p User --value)" = "$AGENT_USER"
# root 소유면 에이전트 계정이 `herdr update` 로 스스로 갱신하지 못한다.
# install/04-herdr-server.sh 를 다시 실행하면 복구된다.
check "herdr 실행 ($AGENT_USER)" as_agent herdr --version
check "herdr 가 $AGENT_USER 소유 (sudo 없이 갱신 가능)" as_agent bash -c 'test -O "$(readlink -f "$(command -v herdr)")"'
# 작은따옴표 안의 $HOME 은 에이전트 계정의 셸이 펼친다.
check "herdr API 소켓" as_agent bash -c 'test -S "$HOME/.config/herdr/herdr.sock"'
# 서버 재시작 뒤 에이전트 대화를 이어 주는 통합 (HERDR_INTEGRATIONS).
if [ -n "$HERDR_INTEGRATIONS" ]; then
    integration_status="$(as_agent herdr integration status 2>/dev/null)"
    for a in $HERDR_INTEGRATIONS; do
        # 출력은 "claude: current (v6) (경로)" 꼴이다. not installed / outdated 는 실패로 본다.
        check "herdr 통합: $a" bash -c 'grep -q -- "^$1: current" <<<"$2"' bash "$a" "$integration_status"
    done
fi
# Orca 와 herdr 가 같이 돌면 4GB 호스트의 메모리를 넘긴다 (2026-10-11, 10-13 장애).
if systemctl is-active --quiet orca-serve.service; then
    warn "orca-serve.service 가 아직 돈다 — herdr 와 함께 돌면 메모리가 넘친다."
    warn "  백업(./util/backup-host.sh) 뒤 ./util/retire-orca.sh --yes 로 내린다 (데이터는 남긴다)."
    fail=1
else
    ok "orca-serve 꺼짐"
fi

say "사설망"
check "tailscaled active" systemctl is-active --quiet tailscaled.service
check "Tailscale IPv4" bash -lc 'tailscale ip -4 | grep -Eq "^100\\."'
check "UFW 활성" bash -lc 'sudo ufw status | grep -q "Status: active"'

say "개발 CLI"
check "Codex 설치" bash -lc 'command -v codex'
check "Claude Code 설치" bash -lc 'command -v claude'
# 설치돼 있어도 실행이 안 되거나(네이티브 바이너리 누락) root 소유면 에이전트 계정이
# 스스로 갱신하지 못한다. install/02-agent-cli.sh 를 다시 실행하면 복구된다.
check "Codex 실행 ($AGENT_USER)" as_agent codex --version
check "Claude Code 실행 ($AGENT_USER)" as_agent claude --version
check "Codex 가 $AGENT_USER 소유 (sudo 없이 갱신 가능)" as_agent bash -c 'test -O "$(readlink -f "$(command -v codex)")"'
check "Claude Code 가 $AGENT_USER 소유 (sudo 없이 갱신 가능)" as_agent bash -c 'test -O "$(readlink -f "$(command -v claude)")"'
check "GitHub CLI 설치" bash -lc 'command -v gh'
check "에이전트 계정" id "$AGENT_USER"
if [ -n "$AGENT_USER_PASSWORD" ]; then
    check "$AGENT_USER 로컬 비밀번호 설정됨" bash -lc \
        "sudo passwd -S '$AGENT_USER' | awk '{print \$2}' | grep -qx P"
fi
check "Codex 인증" as_agent codex login status
check "GitHub 인증" as_agent gh auth status

say "VS Code Remote-SSH"
check "$AGENT_USER 로그인 셸" bash -lc \
    "getent passwd '$AGENT_USER' | cut -d: -f7 | grep -qx /bin/bash"
check "$AGENT_USER authorized_keys" bash -lc \
    "sudo test -s \"\$(getent passwd '$AGENT_USER' | cut -d: -f6)/.ssh/authorized_keys\""
check "sshd 드롭인" test -f /etc/ssh/sshd_config.d/60-agent-vscode.conf
check "$AGENT_USER SSH 비밀번호 인증 차단" bash -lc \
    "sudo sshd -T -C user='$AGENT_USER',host=localhost,addr=127.0.0.1 \
        | grep -qix 'passwordauthentication no'"
check "sshd 설정 유효" sudo sshd -t
# sudo 권한은 AGENT_SUDO 가 선언한 상태와 같은지를 본다 (있음/없음 자체가
# 아니라 선언과 실제가 갈라졌는지가 점검 대상이다).
case "$AGENT_SUDO" in
    nopasswd)
        check "$AGENT_USER sudo 비밀번호 없이 허용" bash -lc \
            "sudo -l -U '$AGENT_USER' 2>/dev/null | grep -q 'NOPASSWD: ALL'"
        warn "$AGENT_USER 는 비밀번호 없이 무엇이든 root 로 실행한다 (선언된 상태)."
        warn "이 계정에 도달하는 모든 경로가 곧 호스트 root 다 — docs/stability-plan.md 6.1."
        ;;
    whitelist)
        # 화이트리스트인데 NOPASSWD: ALL 이 남아 있으면 좁힌 의미가 없다.
        check "$AGENT_USER sudo 화이트리스트 적용" bash -lc \
            "sudo -l -U '$AGENT_USER' 2>/dev/null | grep -q 'NOPASSWD:' \
             && ! sudo -l -U '$AGENT_USER' 2>/dev/null | grep -q 'NOPASSWD: ALL'"
        ;;
    password)
        check "$AGENT_USER sudo 그룹" bash -lc \
            "id -nG '$AGENT_USER' | tr ' ' '\n' | grep -qx -e sudo -e admin"
        ;;
    off)
        check "$AGENT_USER sudo 그룹 아님" bash -lc \
            "! id -nG '$AGENT_USER' | tr ' ' '\n' | grep -qx -e sudo -e admin"
        ;;
    *)
        warn "AGENT_SUDO 값이 잘못됐다: $AGENT_SUDO"
        fail=1
        ;;
esac
check "inotify 감시 한도" bash -lc \
    '[ "$(sysctl -n fs.inotify.max_user_watches)" -ge 524288 ]'

# --- 보안 (docs/stability-plan.md 6절) --------------------------------------
say "보안 통제"

# 6.1-3 / 6.6-1 — root 로 무엇을 실행했는지 남는가.
if [ "$SUDO_IO_LOG" = on ]; then
    check "sudo I/O 로깅 켜짐" bash -lc \
        "sudo grep -q log_output /etc/sudoers.d/55-agent-sudo-log 2>/dev/null"
    check "sudo I/O 로그 디렉터리" bash -lc "sudo test -d '$SUDO_IO_LOG_DIR'"
fi

# 6.3 — 두 계정의 키가 겹치면 계정 분리가 형식으로만 남는다. 에이전트 계정은 sudo 를
# 가지므로 ubuntu 키 탈취 한 번이 호스트 root 까지 간다. "비어 있지 않은지"만으로는 부족하다.
if [ "$AGENT_USER" != ubuntu ]; then
check "$AGENT_USER / ubuntu authorized_keys 가 겹치지 않음" bash -lc '
    keyprint() { sudo awk "NF >= 2 && \$1 !~ /^#/ { print \$1\" \"\$2 }" "$1" 2>/dev/null | sort -u; }
    agent_home_dir="$(getent passwd "'"$AGENT_USER"'" | cut -d: -f6)"
    ubuntu_home="$(getent passwd ubuntu | cut -d: -f6)"
    [ -n "$agent_home_dir" ] && [ -n "$ubuntu_home" ] || exit 0
    n="$(comm -12 <(keyprint "$ubuntu_home/.ssh/authorized_keys")                   <(keyprint "$agent_home_dir/.ssh/authorized_keys") | wc -l)"
    [ "$n" -eq 0 ]'
fi

# 6.6-4 — sudoers 드롭인과 유닛 파일이 설치 시점과 같은가.
drift_check() {
    local label="$1" baseline="$BASELINE_DIR/$2.sha256" path="$3"
    if ! sudo test -f "$baseline"; then
        warn "$label — 기준값 없음 (install/04·06 을 다시 돌리면 기록된다)"
        return
    fi
    check "$label" bash -lc \
        "[ \"\$(sudo cat '$baseline')\" = \"\$(sudo sha256sum '$path' 2>/dev/null | awk '{print \$1}')\" ]"
}
drift_check "sudoers 드롭인 무변경"     sudoers-agent          "/etc/sudoers.d/60-${AGENT_USER}-sudo"
drift_check "herdr-server 유닛 무변경"  herdr-server           "/etc/systemd/system/$HERDR_UNIT"
drift_check "authorized_keys 무변경"    agent-authorized-keys  "$(agent_home)/.ssh/authorized_keys"

# 6.4 — 유닛에 메모리 상한이 걸려 있는가 (OOM killer 대신 예측 가능한 정지).
check "herdr-server MemoryMax 설정됨" bash -lc \
    "[ \"\$(systemctl show '$HERDR_UNIT' -p MemoryMax --value)\" != infinity ]"
check "herdr-server MemorySwapMax 설정됨" bash -lc \
    "[ \"\$(systemctl show '$HERDR_UNIT' -p MemorySwapMax --value)\" != infinity ]"

# 6.7 — 토큰이 있는지가 아니라 유효한지를 본다.
check "GitHub 토큰 유효 (API 호출)" as_agent gh api user -q .login

# 5.1 / 5.2 / 6.6 — 감시·감사 계층이 실제로 돌고 있는가.
say "감시·감사 계층 (install/07-monitoring.sh)"
check "알림 경로" test -x "$NOTIFY_BIN"
for t in herdr-watch agent-host-resource-watch agent-host-token-check herdr-update-check agent-host-verify; do
    check "$t.timer 활성" systemctl is-active --quiet "$t.timer"
done
check "journald 보존 한도" bash -lc \
    '[ -f /etc/systemd/journald.conf.d/60-limit.conf ]'
if systemctl is-active --quiet auditd; then
    ok "auditd active"
else
    warn "auditd 비활성 — sudoers/키/유닛 변경 시도가 남지 않는다 (6.6-2)"
    fail=1
fi

# 이 호스트에 얹힌 다른 프로젝트(입주 앱)의 유닛·경로·포트는 여기서 검사하지 않는다.
# 각 프로젝트가 자기 저장소에서 점검한다 — 예: stock_chatbot 은 infra/scripts/verify-app.sh.
# 여기서는 입주 앱이 호스트 자원을 고갈시키지 않는지만 본다.
say "입주 앱 여유 자원"
check "루트 파일시스템 여유 ($((100 - DISK_WARN_PERCENT))% 이상)" bash -lc \
    "[ \"\$(df --output=pcent / | tr -dc 0-9)\" -le $DISK_WARN_PERCENT ]"

say "호스트 시각 기준"
# 입주 앱의 cron.d 백업 시각과 Lightsail 자동 스냅샷 시각이 같은 기준을 보는지는
# 여기서만 확인할 수 있다 — 앱 쪽 스크립트는 호스트 설정을 바꾸지 않는다.
check "타임존 $HOST_TIMEZONE" bash -lc \
    "[ \"\$(timedatectl show -p Timezone --value)\" = '$HOST_TIMEZONE' ]"

say "메모리 / 스왑"
free -h
swapon --show | grep -q '/swapfile' && ok "스왑 활성" || { warn "스왑 없음"; fail=1; }

say "공인 방화벽 확인 안내"
cat <<'TXT'
Lightsail 공인 방화벽의 기본값은 TCP 22(관리자 공인 IP /32)만 허용한다.
입주 앱이 공개 웹을 실제로 서비스할 때만 enable_public_web 으로 80/443 을 연다.
그 밖의 앱 내부 포트는 추가하지 않는다.
herdr 는 포트를 열지 않는다. 접근은 SSH(또는 Tailscale SSH)로만 한다.
TXT

say "현재 herdr 서버의 예상 밖 오류"
# 이전 실패 시도의 로그는 제외하고 현재 active 프로세스가 시작된 뒤만 본다.
herdr_started_at="$(systemctl show "$HERDR_UNIT" -p ActiveEnterTimestamp --value 2>/dev/null)"
[ -n "$herdr_started_at" ] || herdr_started_at="15 min ago"
unexpected_errors="$(journalctl -u "$HERDR_UNIT" --since "$herdr_started_at" --no-pager 2>/dev/null \
    | grep -iE 'error|panic|fatal|denied|oom' \
    | tail -20 || true)"
if [ -n "$unexpected_errors" ]; then
    printf '%s\n' "$unexpected_errors"
else
    ok "현재 프로세스에서 예상 밖 오류 없음"
fi

# 에이전트 서버 종류와 무관한 보안 기준선 (sshd 전역 정책, 노출된 리스너, 패치, 드리프트).
bash "$UTIL_DIR/verify-security.sh" || fail=1

echo
[ "$fail" -eq 0 ] && ok "서버 점검 통과" || warn "실패 항목이 있다 (위 참고)"

cat <<TXT

herdr 접속 안내:
  $SCRIPT_DIR/util/show-herdr-access.sh

백업 / 업데이트 확인:
  sudo $SCRIPT_DIR/util/backup-host.sh --dry-run
  $SCRIPT_DIR/util/check-herdr-update.sh

root 실행 내역 / 보안 이벤트:
  sudo sudoreplay -l
  sudo ausearch -k agent_privesc

로컬 인프라 검사:
  terraform -chdir=terraform plan
  aws lightsail get-instance-port-states --region ap-northeast-1 \\
      --instance-name "\$(terraform -chdir=terraform output -raw instance_name)"
TXT
exit "$fail"
