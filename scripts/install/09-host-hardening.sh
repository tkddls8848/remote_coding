#!/usr/bin/env bash
# 호스트 하드닝 — sshd 전역 정책, 네트워크 sysctl.
#
#   실행 위치: 서버 (ubuntu 계정)
#   순서: 06-vscode-remote.sh 뒤 (에이전트 계정의 공개키가 등록된 다음)
#
# 06-vscode-remote.sh 는 에이전트 계정 하나에만 "키 인증 전용"을 건다(Match User). 그 밖의
# 계정 — root, 나중에 생긴 계정, 입주 앱의 서비스 계정 — 은 이미지 기본값에 맡겨져 있었다.
# 여기서는 호스트 전체의 기준선을 선언한다. 방화벽(UFW)과 sudo 정책은 04-herdr-server.sh,
# 감사·알림은 07-monitoring.sh 가 맡는다.
#
# sshd 설정을 잘못 건드리면 호스트가 잠긴다. 그래서
#   1) 공개키로 들어올 길이 실제로 있는지 먼저 확인하고,
#   2) 문법 검사(sshd -t)와 계정별 실효값 검사(sshd -T -C)를 통과한 뒤에만 반영하며,
#   3) 실패하면 드롭인을 되돌린다. 반영은 reload 라 붙어 있는 세션은 끊기지 않는다.

. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

require_supported_os
id "$AGENT_USER" >/dev/null 2>&1 \
    || die "에이전트 계정이 없다. 먼저 ./install/04-herdr-server.sh 를 실행할 것."

# --- 1. sshd 전역 정책 ------------------------------------------------------
say "sshd: 전 계정 키 인증 전용, root 로그인 금지"

# sshd 는 같은 키워드에서 "먼저 읽은 값"을 쓴다. sshd_config 의 Include 는 파일 맨 위에 있고
# 드롭인은 이름순으로 읽히므로, 클라우드 이미지의 50-cloud-init.conf · 60-cloudimg-settings.conf
# 보다 앞서도록 01- 로 시작한다.
sshd_dropin=/etc/ssh/sshd_config.d/01-agent-host-hardening.conf
grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config \
    || die "/etc/ssh/sshd_config 가 sshd_config.d 를 Include 하지 않는다. 드롭인이 읽히지 않으므로 중단한다."

# 잠금 방지: 이 정책을 걸면 비밀번호로는 누구도 들어올 수 없다. 관리 계정(ubuntu)과 에이전트
# 계정에 공개키(또는 Lightsail 브라우저 SSH 가 쓰는 인증서 CA)가 있는지 먼저 본다.
has_key_path() {
    local home
    home="$(getent passwd "$1" | cut -d: -f6)"
    [ -n "$home" ] && sudo test -s "$home/.ssh/authorized_keys"
}
# 인증서 CA(TrustedUserCAKeys)는 Lightsail 이 ubuntu 로 들어올 때만 쓴다. 다른 계정은
# authorized_keys 가 있어야 들어올 길이 있다고 본다.
# (`sshd -T | grep -q` 는 pipefail 아래에서 결과가 뒤집힐 수 있어 한 번 받아 두고 본다.)
ca_configured=0
sshd_before="$(sudo sshd -T 2>/dev/null || true)"
grep -qiE '^trustedusercakeys /' <<<"$sshd_before" && ca_configured=1
for account in ubuntu "$AGENT_USER"; do
    id "$account" >/dev/null 2>&1 || continue
    has_key_path "$account" && continue
    if [ "$account" = ubuntu ] && [ "$ca_configured" -eq 1 ]; then
        continue
    fi
    die "$account 계정에 공개키가 없다. 지금 비밀번호 인증을 끄면 이 계정으로 들어올 길이 없어진다.
  ./install/06-vscode-remote.sh 로 공개키를 등록한 뒤 다시 실행할 것."
done

dropin_tmp="$(mktemp)"
backup_tmp="$(mktemp)"
trap 'rm -f "$dropin_tmp" "$backup_tmp"' EXIT
cat > "$dropin_tmp" <<'CONF'
# install/09-host-hardening.sh 가 생성. 손으로 고치지 말고 스크립트를 다시 실행한다.
# 호스트 전체의 SSH 기준선. 계정별 예외는 뒤에 읽히는 드롭인의 Match 블록에서 건다.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
PubkeyAuthentication yes
HostbasedAuthentication no
IgnoreRhosts yes
PermitUserEnvironment no
X11Forwarding no
LoginGraceTime 30
CONF

had_previous=0
if sudo test -f "$sshd_dropin"; then
    sudo cat "$sshd_dropin" > "$backup_tmp"
    had_previous=1
fi
restore_dropin() {
    if [ "$had_previous" = 1 ]; then
        sudo install -o root -g root -m 0644 "$backup_tmp" "$sshd_dropin"
    else
        sudo rm -f "$sshd_dropin"
    fi
}

dropin_changed=0
if [ "$had_previous" = 1 ] && sudo cmp -s "$dropin_tmp" "$sshd_dropin"; then
    ok "sshd 전역 드롭인 변경 없음 ($sshd_dropin)"
else
    sudo install -o root -g root -m 0644 "$dropin_tmp" "$sshd_dropin"
    dropin_changed=1
fi
# 이번에 바꾼 경우에만 되돌린다. 바꾸지 않았다면 디스크의 파일은 그대로 둔다.
rollback() { [ "$dropin_changed" = 1 ] && restore_dropin; return 0; }

# 아래 검증과 reload 는 파일이 그대로여도 매번 한다. 지난 실행이 파일만 놓고 reload 전에
# 끊겼다면(SSH 끊김, Ctrl-C) 디스크의 정책과 돌고 있는 sshd 가 어긋난 채로 남기 때문이다.
if ! sshd_check="$(sudo sshd -t 2>&1)"; then
    rollback
    printf '%s\n' "$sshd_check" >&2
    die "sshd 설정 검증 실패. 드롭인을 되돌렸다."
fi
# 문법이 맞아도 다른 드롭인이 앞에서 값을 선점했을 수 있다. 계정별 실효값을 본다.
for account in ubuntu "$AGENT_USER"; do
    id "$account" >/dev/null 2>&1 || continue
    effective="$(sudo sshd -T -C "user=$account,host=localhost,addr=127.0.0.1" 2>/dev/null)" || {
        rollback
        die "$account 의 sshd 실효 설정을 읽지 못했다. 드롭인을 되돌렸다 (sudo sshd -T -C user=$account 확인)."
    }
    if ! grep -qix 'pubkeyauthentication yes' <<<"$effective"; then
        rollback
        die "$account 의 공개키 인증이 꺼진 설정이 된다. 드롭인을 되돌렸다 (sshd -T -C user=$account 확인)."
    fi
    if ! grep -qix 'passwordauthentication no' <<<"$effective"; then
        rollback
        die "$account 의 비밀번호 인증이 여전히 켜진다 — $sshd_dropin 보다 먼저 읽히는 설정이 있다. 드롭인을 되돌렸다."
    fi
done
# Ubuntu 24.04 의 sshd 는 소켓으로 깨어난다. 떠 있는 서비스가 없으면 reload 할 대상이 없고,
# 다음 접속에서 새로 뜨는 sshd 가 이 설정을 읽는다 — 그 경우는 실패가 아니다.
sudo systemctl reload ssh 2>/dev/null || sudo systemctl reload sshd 2>/dev/null \
    || warn "실행 중인 sshd 가 없어 reload 를 건너뛰었다 (다음 접속부터 적용된다)."
ok "sshd 전역 정책 반영 — 전 계정 공개키 전용, root 로그인 금지"

# --- 2. 네트워크 sysctl -----------------------------------------------------
# 라우터가 아닌 호스트가 받을 이유가 없는 패킷만 끈다. rp_filter 는 건드리지 않는다 —
# 엄격 모드(1)는 Tailscale 의 경로 처리와 부딪힌다.
say "네트워크 sysctl"
sudo tee /etc/sysctl.d/60-agent-host-hardening.conf >/dev/null <<'CONF'
# install/09-host-hardening.sh 가 생성.
# ICMP 리다이렉트 · 소스 라우팅은 경로를 가로채는 데 쓰인다. 이 호스트는 라우터가 아니다.
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.tcp_syncookies = 1
# 다른 계정의 프로세스 메모리(에이전트의 토큰)를 ptrace 로 읽지 못하게 한다 (Ubuntu 기본값을 선언).
kernel.yama.ptrace_scope = 1
CONF
if sudo sysctl -q --system; then
    ok "sysctl 반영"
else
    warn "sysctl --system 이 일부 키를 적용하지 못했다 (커널에 없는 키일 수 있다). sudo sysctl --system 으로 확인할 것."
fi

# --- 3. 드리프트 기준값 -----------------------------------------------------
# 누군가 이 드롭인을 바꾸거나 지우면 util/verify-security.sh 가 알아챈다.
sudo install -d -o root -g root -m 0700 "$BASELINE_DIR"
sudo sha256sum "$sshd_dropin" | awk '{print $1}' \
    | sudo tee "$BASELINE_DIR/sshd-hardening.sha256" >/dev/null
sudo chmod 0600 "$BASELINE_DIR/sshd-hardening.sha256"
ok "드리프트 기준값 기록 ($BASELINE_DIR)"

echo
ok "호스트 하드닝 완료"
echo "점검: ./util/verify-security.sh"
