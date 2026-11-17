#!/usr/bin/env bash
# Orca 시절 서비스를 내린다 — herdr 로 넘어가기 전에 한 번 실행한다.
#
#   실행 위치: 서버 (ubuntu 계정, sudo 필요)
#   ./util/retire-orca.sh          # 무엇을 할지 보여 주기만 한다
#   ./util/retire-orca.sh --yes    # 실제로 내린다
#
# 하는 일: orca-serve.service 와 Orca 감시 유닛(orca-watch 등)을 멈추고 지운다. Orca 로
# 프록시하던 Tailscale Serve 와 옛 방화벽 규칙을 지운다.
#
# 하지 않는 일 — 데이터는 하나도 지우지 않는다:
#   /opt/orca (바이너리), ~/.config/orca · ~/.config/Orca (Orca 프로필·워크트리 상태),
#   ~/workspace (저장소), /etc/orca (설정·웹훅), /var/log/orca-alert.log, /var/backups/orca.
# 지운 유닛 파일은 /var/lib/agent-host/retired-orca/ 에 사본을 남긴다.
#
# orca-serve 를 멈추면 Orca 터미널 안에서 돌던 에이전트·명령이 끝난다. 커밋하지 않은
# 변경은 디스크에 그대로 남지만, 실행 중이던 작업은 이어지지 않는다. 그래서 최근 백업이
# 없으면 실행하지 않는다 (--skip-backup-check 로만 건너뛴다).

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APPLY=0
CHECK_BACKUP=1
for arg in "$@"; do
    case "$arg" in
        --yes) APPLY=1 ;;
        --skip-backup-check) CHECK_BACKUP=0 ;;
        *) die "사용법: $0 [--yes] [--skip-backup-check]" ;;
    esac
done

LEGACY_PORT="${ORCA_PORT:-6768}"
RETIRED_DIR=/var/lib/agent-host/retired-orca
legacy_units=(
    orca-serve.service
    orca-watch.timer orca-watch.service
    orca-resource-watch.timer orca-resource-watch.service
    orca-token-check.timer orca-token-check.service
    orca-update-check.timer orca-update-check.service
    orca-verify.timer orca-verify.service
    orca-alert@.service
)
legacy_scripts=(
    /usr/local/sbin/orca-watch
    /usr/local/sbin/orca-resource-watch
    /usr/local/sbin/orca-token-check
    /usr/local/sbin/orca-ssh-login-notify
    /usr/local/sbin/orca-notify
)
legacy_misc=(
    /etc/logrotate.d/orca-alert
    /etc/audit/rules.d/60-orca.rules
)

run() {
    if [ "$APPLY" = 1 ]; then
        "$@"
    else
        printf '  [계획] %s\n' "$*"
    fi
}

# --- 0. 현황 ----------------------------------------------------------------
say "Orca 현황"
if systemctl is-active --quiet orca-serve.service 2>/dev/null; then
    warn "orca-serve.service 실행 중 — 멈추면 Orca 터미널의 에이전트·명령이 끝난다."
else
    ok "orca-serve.service 는 실행 중이 아니다"
fi

home="$(agent_home)"
if [ -n "$home" ] && sudo test -d "$home/workspace"; then
    dirty=()
    while IFS= read -r gitdir; do
        repo="$(dirname "$gitdir")"
        [ -n "$(sudo git -C "$repo" status --porcelain 2>/dev/null)" ] && dirty+=("$repo")
    done < <(sudo find "$home/workspace" -maxdepth 2 -name .git -type d 2>/dev/null)
    if [ "${#dirty[@]}" -gt 0 ]; then
        warn "커밋되지 않은 변경이 있는 저장소 (지우지 않지만 push 해 두는 것을 권한다):"
        printf '       %s\n' "${dirty[@]}" >&2
    fi
fi

# --- 1. 백업 확인 -----------------------------------------------------------
if [ "$CHECK_BACKUP" = 1 ]; then
    recent="$(sudo find "$BACKUP_LOCAL_DIR" /var/backups/orca -maxdepth 1 -type f -name '*.tar.gz' \
        -mmin -1440 2>/dev/null | head -1 || true)"
    if [ -n "$recent" ]; then
        ok "최근 24시간 안의 백업: $recent"
    elif [ "$APPLY" = 1 ]; then
        die "최근 24시간 안의 백업이 없다. 먼저 실행할 것:
  ./util/backup-host.sh
  (스냅샷도 권한다: aws lightsail create-instance-snapshot ...)
  백업 없이 진행하려면 --skip-backup-check 를 붙인다."
    else
        warn "최근 24시간 안의 백업이 없다 — --yes 로 실행하기 전에 ./util/backup-host.sh 를 돌릴 것."
    fi
fi

# --- 2. 유닛 정지·제거 ------------------------------------------------------
say "Orca 서비스와 감시 유닛"
run sudo install -d -o root -g root -m 0700 "$RETIRED_DIR"
for unit in "${legacy_units[@]}"; do
    path="/etc/systemd/system/$unit"
    sudo test -e "$path" || continue
    case "$unit" in
        *@.service) ;;   # 템플릿은 직접 켜지지 않는다
        *) run sudo systemctl disable --now "$unit" ;;
    esac
    run sudo cp -a "$path" "$RETIRED_DIR/$unit"
    run sudo rm -f "$path"
done
run sudo systemctl daemon-reload
run sudo systemctl reset-failed

for f in "${legacy_scripts[@]}" "${legacy_misc[@]}"; do
    sudo test -e "$f" || continue
    run sudo cp -a "$f" "$RETIRED_DIR/$(basename "$f")"
    run sudo rm -f "$f"
done
# 감사 규칙을 지웠으면 커널에 다시 올린다.
if command -v augenrules >/dev/null 2>&1; then
    run sudo augenrules --load
fi

# SSH 로그인 알림 PAM 줄 — 대상 스크립트가 사라지면 남은 줄은 매 로그인마다 실패를 남긴다.
if sudo grep -q 'orca-ssh-login-notify' /etc/pam.d/sshd 2>/dev/null; then
    run sudo cp -a /etc/pam.d/sshd "$RETIRED_DIR/pam.d-sshd"
    run sudo sed -i '/orca-ssh-login-notify/d' /etc/pam.d/sshd
fi

# --- 3. 네트워크 ------------------------------------------------------------
say "Tailscale Serve 와 방화벽"
if command -v tailscale >/dev/null 2>&1 \
    && sudo tailscale serve status 2>/dev/null | grep -Fq "127.0.0.1:${LEGACY_PORT}"; then
    # 이 호스트의 Serve 구성은 예전 04-orca-server.sh 가 전담했다. Orca 로의 프록시뿐이다.
    run sudo tailscale serve reset
else
    ok "Orca 로 가는 Tailscale Serve 없음"
fi
if sudo ufw status 2>/dev/null | grep -q "${LEGACY_PORT}/tcp"; then
    run sudo ufw delete allow in on tailscale0 to any port "$LEGACY_PORT" proto tcp
fi

# --- 4. 남겨 둔 것 ----------------------------------------------------------
say "지우지 않고 남겨 둔 것"
for p in /opt/orca "$home/.config/orca" "$home/.config/Orca" /etc/orca \
         /var/log/orca-alert.log /var/backups/orca /var/lib/orca-host; do
    [ -n "$p" ] || continue
    if sudo test -e "$p"; then
        printf '  %-40s %s\n' "$p" "$(sudo du -sh "$p" 2>/dev/null | awk '{print $1}')"
    fi
done
cat <<TXT
  필요 없다고 확인한 뒤에만 손으로 지운다. Orca 프로필(~/.config/orca)은
  ./util/backup-host.sh 가 지워질 때까지 계속 백업에 담는다.
TXT

if [ "$APPLY" = 1 ]; then
    ok "Orca 서비스를 내렸다. 유닛 사본: $RETIRED_DIR"
    cat <<TXT

다음:
  ./install/04-herdr-server.sh
  ./install/06-vscode-remote.sh   # sshd 드롭인 이름 갱신
  ./install/07-monitoring.sh      # herdr 기준 감시·알림
  ./util/verify-host.sh
TXT
else
    echo
    warn "아무것도 바꾸지 않았다. 실제로 내리려면: $0 --yes"
fi
