#!/usr/bin/env bash
# 호스트 설정 4/7 — 에이전트 계정, sudo 정책, herdr 바이너리, systemd 상시 서버.
#
#   실행 위치: 서버 (ubuntu 계정)
#
# herdr(https://github.com/herdrdev/herdr)는 코딩 에이전트용 터미널 멀티플렉서다. 서버가
# 백그라운드에서 패널(셸·에이전트)을 들고 있고, 사람은 SSH 로 붙어 `herdr` 를 실행하거나
# 관리 PC 에서 `herdr --remote <호스트>` 로 같은 세션에 들어간다. 연결이 끊겨도 패널은 계속
# 돈다. 웹 포트를 열지 않으므로 Tailscale Serve 도, 페어링 URL 도 없다 — 접근 경로는 SSH 뿐이다.
#
# 이 스크립트는 그 서버를 systemd 유닛(herdr-server.service)으로 띄운다. 그래야
#   - 부팅 때 서버가 올라오고 저장된 레이아웃과 에이전트 대화가 복원된다,
#   - 모든 패널이 한 cgroup 에 들어가 메모리 상한(HERDR_MEMORY_*)이 실제로 걸린다,
#   - 서버가 죽으면 install/07-monitoring.sh 의 알림이 울린다.
#
# 이미 돌고 있는 herdr 서버는 절대 재시작하지 않는다. 재시작하면 패널 안의 에이전트·빌드
# 프로세스가 모두 끝난다. 바이너리나 유닛이 바뀌었으면 알려만 준다.
#
# Orca(orca-serve.service)가 아직 돌고 있으면 설치하지 않는다. 4GB 호스트에서 둘을 같이
# 띄우면 메모리 상한을 두 번 잡는 셈이라 입주 앱이 밀려난다. 백업 뒤
# ./util/retire-orca.sh 로 Orca 를 먼저 내린다 (Orca 데이터는 지우지 않는다).

. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

# Paseo 통합 설치도 같은 계정·sudo·방화벽 정책을 재사용한다.
ACCOUNT_ONLY=0
case "${1:-}" in
    --account-only) ACCOUNT_ONLY=1 ;;
    '') ;;
    *) die "지원하지 않는 옵션: $1" ;;
esac

need curl
need file
need jq

# --- 0. 선행 조건 -----------------------------------------------------------
if systemctl is-active --quiet orca-serve.service 2>/dev/null; then
    die "orca-serve.service 가 아직 실행 중이다. herdr 와 같이 띄우면 4GB 호스트의 메모리가 넘친다.
  1) ./util/backup-host.sh        (Orca 프로필도 함께 담는다)
  2) ./util/retire-orca.sh --yes  (서비스만 내리고 데이터는 남긴다)
  3) 이 스크립트를 다시 실행한다."
fi

[[ "$AGENT_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "AGENT_USER 형식이 잘못되었다: $AGENT_USER"

case "$(uname -m)" in
    x86_64)        asset="herdr-linux-x86_64";  machine_pattern='x86-64' ;;
    aarch64|arm64) asset="herdr-linux-aarch64"; machine_pattern='ARM aarch64' ;;
    *) die "지원하지 않는 아키텍처: $(uname -m)" ;;
esac

# --- 1. 에이전트 계정 -------------------------------------------------------
if ! id "$AGENT_USER" >/dev/null 2>&1; then
    say "에이전트 계정 생성: $AGENT_USER"
    # 사람이 SSH 로 이 계정에 붙어 herdr 를 쓰므로 로그인 셸을 준다.
    sudo useradd --create-home --shell /bin/bash "$AGENT_USER"
fi
AGENT_GROUP="$(id -gn "$AGENT_USER")"
AGENT_HOME="$(agent_home)"
[ -n "$AGENT_HOME" ] && sudo test -d "$AGENT_HOME" || die "'$AGENT_USER' 의 홈 디렉터리를 찾지 못했다."
AGENT_BIN="$AGENT_HOME/.local/bin"
HERDR_BIN="$AGENT_BIN/herdr"
HERDR_CONFIG_DIR="$AGENT_HOME/.config/herdr"
HERDR_SOCKET="$HERDR_CONFIG_DIR/herdr.sock"

# --- 2. sudo 권한 -----------------------------------------------------------
# 이 계정으로 붙은 사람과 에이전트가 호스트를 직접 관리할 수 있게 할지 결정한다.
# 정책은 .env 의 AGENT_SUDO 하나로 선언하고 매 실행 그 상태로 맞춘다.
# 그룹 변경은 새로 여는 세션부터 적용된다 (이미 붙어 있는 셸은 다시 로그인해야 한다).
sudoers_file="/etc/sudoers.d/60-${AGENT_USER}-sudo"
sudo_log_file="/etc/sudoers.d/55-agent-sudo-log"
legacy_sudo_log_file="/etc/sudoers.d/55-orca-sudo-log"
in_sudo_group() { id -nG "$AGENT_USER" | tr ' ' '\n' | grep -qx -e sudo -e admin; }

# 임시 파일에서 visudo 검사를 통과한 것만 설치한다. 드롭인의 문법 오류 하나가 호스트의
# sudo 전체를 잠그기 때문이다.
install_sudoers() {
    local dest="$1" tmp
    tmp="$(mktemp)"
    cat > "$tmp"
    if sudo visudo -c -q -f "$tmp"; then
        sudo install -o root -g root -m 0440 "$tmp" "$dest"
        rm -f "$tmp"
    else
        rm -f "$tmp"
        die "sudoers 드롭인 문법 검사에 실패했다 ($dest). 설치하지 않았다."
    fi
}

# --- sudo I/O 로깅 ----------------------------------------------------------
# 누가 무엇을 root 로 실행했는지 남기는 최소선이다. 화이트리스트를 아직 못 좁혔더라도
# 이것만은 먼저 켠다 — 침해 후 "범위를 특정할 수 없는 것"이 복구를 가장 어렵게 만든다.
# 재생: sudoreplay -l / sudoreplay <ID>. docs/stability-plan.md 6.1-3, 6.6-1.
case "$SUDO_IO_LOG" in
    on)
        sudo install -d -o root -g root -m 0700 "$SUDO_IO_LOG_DIR"
        install_sudoers "$sudo_log_file" <<SUDOLOG
# install/04-herdr-server.sh 가 생성 (SUDO_IO_LOG=on).
# root 로 실행한 내역을 남긴다. sudoreplay -l 로 목록, sudoreplay <ID> 로 재생한다.
Defaults log_input, log_output
Defaults iolog_dir=$SUDO_IO_LOG_DIR
# 재생 자체는 다시 기록하지 않는다 (로그가 로그를 낳는다).
Defaults!/usr/bin/sudoreplay       !log_output
Defaults!/usr/local/bin/sudoreplay !log_output
# chpasswd 는 stdin 으로 "계정:비밀번호"를 받는다. 그 입력을 로그에 평문으로 남기지 않는다.
Defaults!/usr/sbin/chpasswd        !log_input
SUDOLOG
        ok "sudo I/O 로깅 켜짐 ($SUDO_IO_LOG_DIR)"
        # 보존 기간. 출력 전체를 남기므로 그냥 두면 디스크를 조용히 채운다.
        # systemd-tmpfiles 가 매일 이 일수보다 오래된 기록을 지운다.
        [[ "$SUDO_IO_LOG_RETENTION_DAYS" =~ ^[0-9]+$ ]] && [ "$SUDO_IO_LOG_RETENTION_DAYS" -ge 1 ] \
            || die "SUDO_IO_LOG_RETENTION_DAYS 는 1 이상의 숫자여야 한다 (현재: $SUDO_IO_LOG_RETENTION_DAYS)."
        case "$SUDO_IO_LOG_DIR" in
            /var/log/*) ;;
            *) die "SUDO_IO_LOG_DIR 는 /var/log 아래여야 한다 (현재: $SUDO_IO_LOG_DIR). 보존 정리가 그 경로를 지운다." ;;
        esac
        printf '# install/04-herdr-server.sh 가 생성. sudo I/O 로그 보존 기간.\nd %s 0700 root root %sd\n' \
            "$SUDO_IO_LOG_DIR" "$SUDO_IO_LOG_RETENTION_DAYS" \
            | sudo tee /etc/tmpfiles.d/agent-host-sudo-io.conf >/dev/null
        ok "sudo I/O 로그 보존 ${SUDO_IO_LOG_RETENTION_DAYS}일"
        ;;
    off)
        sudo rm -f "$sudo_log_file" /etc/tmpfiles.d/agent-host-sudo-io.conf
        warn "sudo I/O 로깅이 꺼져 있다 (SUDO_IO_LOG=off) — root 실행 내역이 남지 않는다."
        ;;
    *)
        die "SUDO_IO_LOG 는 on | off 중 하나여야 한다 (현재: $SUDO_IO_LOG)"
        ;;
esac
# Orca 시절 이름의 같은 드롭인. 내용이 같으므로 새 이름 하나만 남긴다.
sudo rm -f "$legacy_sudo_log_file"

# --- 로컬 비밀번호 ----------------------------------------------------------
# 매 실행마다 선언적으로 맞춘다 (수동으로 바꾼 비밀번호는 재실행 때 되돌아간다).
# 무엇을 할지는 lib.sh 의 agent_password_action 이 정한다 — 기본은 "잠금"이다. 약한 비밀번호는
# 같은 호스트의 다른 계정(웹 서버, 입주 앱)이 `su` 로 넘어와 그대로 root 가 되는 길이다.
# 위의 sudo I/O 로그 설정 뒤에 둔다 — chpasswd 의 입력을 기록하지 않는 예외가 먼저 깔려야 한다.
password_action="$(agent_password_action)"
# `sshd -T | grep -q` 는 pipefail 아래에서 grep 이 먼저 끝나면 sshd 가 SIGPIPE 로 죽어
# 결과가 뒤집힐 수 있다. 한 번 받아 두고 본다.
sshd_effective="$(sudo sshd -T 2>/dev/null || true)"
case "$password_action" in
    set)
        say "$AGENT_USER 로컬 비밀번호 설정"
        # 인자가 아니라 stdin 으로만 넘긴다 — ps 목록이나 저널에 값이 남지 않는다. sudo I/O
        # 로그에도 남지 않게, 위 드롭인이 chpasswd 의 입력 기록을 끈다.
        printf '%s:%s\n' "$AGENT_USER" "$AGENT_USER_PASSWORD" | sudo chpasswd
        ok "비밀번호 설정됨"
        agent_effective="$(sudo sshd -T -C "user=$AGENT_USER,host=localhost,addr=127.0.0.1" 2>/dev/null || true)"
        if grep -qix 'passwordauthentication yes' <<<"$agent_effective"; then
            warn "sshd 가 $AGENT_USER 의 비밀번호 인증을 아직 허용한다."
            warn "./install/09-host-hardening.sh 를 돌려 SSH 를 키 인증 전용으로 막을 것."
        fi
        ;;
    lock)
        # 비밀번호가 잠긴 계정의 공개키 로그인은 PAM 을 거칠 때만 허용된다. UsePAM 이 꺼진
        # sshd 에서 잠그면 이 계정으로 SSH 가 막히므로 그 경우에는 건드리지 않는다.
        # Lightsail 의 인증서 CA(TrustedUserCAKeys, 브라우저 SSH)는 ubuntu 로만 들어온다 —
        # 다른 계정은 authorized_keys 가 있어야 "들어올 길이 있다"고 본다.
        key_path_exists=0
        if sudo test -s "$AGENT_HOME/.ssh/authorized_keys"; then
            key_path_exists=1
        elif [ "$AGENT_USER" = ubuntu ] && grep -qiE '^trustedusercakeys /' <<<"$sshd_effective"; then
            key_path_exists=1
        fi
        if [ "$(sudo passwd -S "$AGENT_USER" | awk '{print $2}')" = L ]; then
            ok "$AGENT_USER 비밀번호 잠김 (SSH 는 공개키로만)"
        elif ! grep -qix 'usepam yes' <<<"$sshd_effective"; then
            warn "sshd 의 UsePAM 이 꺼져 있어 비밀번호를 잠그지 않았다 (잠그면 공개키 로그인도 막힌다)."
        elif [ "$key_path_exists" -ne 1 ]; then
            warn "$AGENT_USER 에 등록된 공개키가 없어 비밀번호를 잠그지 않았다 (./install/06-vscode-remote.sh 뒤 다시 실행)."
        else
            say "$AGENT_USER 비밀번호 잠금"
            sudo passwd -l "$AGENT_USER" >/dev/null
            ok "비밀번호 잠금 — SSH 공개키 로그인은 그대로다"
        fi
        ;;
    keep)
        warn "$AGENT_USER 의 기존 비밀번호 상태를 변경하지 않는다."
        ;;
    *)
        die "비밀번호 정책을 정하지 못했다."
        ;;
esac

# --- sudo 권한 정책 ---------------------------------------------------------
case "$AGENT_SUDO" in
    nopasswd|whitelist|password)
        if in_sudo_group; then
            ok "$AGENT_USER 는 이미 sudo 그룹"
        else
            say "$AGENT_USER 를 sudo 그룹에 넣는다"
            sudo usermod -aG sudo "$AGENT_USER"
            ok "sudo 그룹 추가 (새 로그인부터 적용)"
        fi
        ;;
esac

case "$AGENT_SUDO" in
    nopasswd)
        install_sudoers "$sudoers_file" <<SUDOERS
# install/04-herdr-server.sh 가 생성 (AGENT_SUDO=nopasswd).
# headless 에이전트는 비밀번호를 입력할 수 없어 NOPASSWD 로 둔다.
#
# 이 한 줄이 이 호스트의 신뢰경계 전부다 — 이 계정에 도달하는 모든 경로는 그대로
# 호스트 root 다. 좁히려면 AGENT_SUDO=whitelist 로 넘어간다.
# docs/stability-plan.md 6.0~6.1.
$AGENT_USER ALL=(ALL) NOPASSWD:ALL
SUDOERS
        ok "sudo 비밀번호 없이 허용 ($sudoers_file)"
        warn "이 계정은 비밀번호 없이 무엇이든 root 로 실행한다. 에이전트가 읽는 저장소 콘텐츠가"
        warn "곧 root 명령이 될 수 있다 — AGENT_SUDO=whitelist 로 좁히는 것을 검토할 것."
        ;;
    whitelist)
        [ -n "${AGENT_SUDO_WHITELIST//[[:space:]]/}" ] \
            || die "AGENT_SUDO=whitelist 인데 AGENT_SUDO_WHITELIST 가 비었다."
        # 여러 줄을 sudoers 한 줄의 Cmnd_List(쉼표 구분)로 접는다.
        cmnd_list="$(printf '%s\n' "$AGENT_SUDO_WHITELIST" \
            | sed -e 's/[[:space:]]*$//' -e '/^$/d' -e '/^#/d' \
            | paste -sd, -)"
        [ -n "$cmnd_list" ] || die "AGENT_SUDO_WHITELIST 에 유효한 명령이 없다."
        install_sudoers "$sudoers_file" <<SUDOERS
# install/04-herdr-server.sh 가 생성 (AGENT_SUDO=whitelist).
# 에이전트에게 실제로 필요한 명령만 NOPASSWD 로 연다. 목록은 .env 의
# AGENT_SUDO_WHITELIST 하나에서만 바꾼다. docs/stability-plan.md 6.1-2.
$AGENT_USER ALL=(ALL) NOPASSWD: $cmnd_list
SUDOERS
        ok "sudo 화이트리스트 적용 ($sudoers_file)"
        printf '%s\n' "$AGENT_SUDO_WHITELIST" | sed 's/^/       /'
        ;;
    password)
        sudo rm -f "$sudoers_file"
        if [ -n "$AGENT_USER_PASSWORD" ]; then
            ok "sudo 는 $AGENT_USER 의 비밀번호를 물어본다"
        else
            warn "AGENT_USER_PASSWORD 가 비어 있어 sudo 가 물어보는 비밀번호를 댈 수 없다."
            warn "비밀번호를 정하거나 AGENT_SUDO=nopasswd/whitelist 로 둘 것."
        fi
        ;;
    off)
        sudo rm -f "$sudoers_file"
        if in_sudo_group; then
            say "$AGENT_USER 를 sudo 그룹에서 뺀다"
            sudo deluser "$AGENT_USER" sudo >/dev/null 2>&1 || true
            sudo deluser "$AGENT_USER" admin >/dev/null 2>&1 || true
        fi
        ok "$AGENT_USER 에 sudo 권한 없음"
        ;;
    *)
        die "AGENT_SUDO 는 nopasswd | whitelist | password | off 중 하나여야 한다 (현재: $AGENT_SUDO)"
        ;;
esac

# 좁힌 정책이 실제로 좁혀졌는지 본다. Ubuntu 클라우드 이미지는
# /etc/sudoers.d/90-cloud-init-users 로 ubuntu 에 NOPASSWD:ALL 을 주고, sudoers 는 나중에 읽힌
# 줄이 이긴다. 에이전트 계정이 ubuntu 인 채로 whitelist·password·off 를 선언하면 위 드롭인은
# 효력이 없다 — 선언과 실제가 어긋난 채로 조용히 지나가지 않게 알린다.
if [ "$AGENT_SUDO" != nopasswd ]; then
    effective_sudo="$(sudo -l -U "$AGENT_USER" 2>/dev/null || true)"
    if grep -q 'NOPASSWD: ALL' <<<"$effective_sudo"; then
        warn "AGENT_SUDO=$AGENT_SUDO 인데 $AGENT_USER 는 여전히 비밀번호 없이 무엇이든 root 로 실행한다."
        warn "  다른 sudoers 파일(클라우드 이미지의 /etc/sudoers.d/90-cloud-init-users 등)이 이 정책을 덮는다."
        warn "  에이전트를 별도 계정(AGENT_USER)으로 분리해야 이 정책이 실제로 걸린다."
    fi
fi

sudo install -d -o "$AGENT_USER" -g "$AGENT_GROUP" -m 0750 "$AGENT_HOME/workspace"

# --- 3. 호스트 방화벽 -------------------------------------------------------
say "호스트 방화벽: SSH만 허용 (herdr 는 포트를 열지 않는다)"
sudo ufw default deny incoming >/dev/null
# 아웃바운드는 전면 개방으로 둔다 — npm, GitHub, nodesource, Tailscale, AWS, herdr 릴리스가
# 모두 아웃바운드다. 대신 로깅을 켜 반출 흔적이라도 남게 한다. docs/stability-plan.md 6.5.
sudo ufw default allow outgoing >/dev/null
sudo ufw logging low >/dev/null
sudo ufw allow 22/tcp comment 'SSH; outer Lightsail firewall restricts source' >/dev/null
# 이미 공개 웹을 서비스 중인 호스트에서 방화벽을 처음 켜면 80/443 이 그 자리에서 막힌다.
# loopback · Tailscale 주소 밖에서 그 포트를 듣는 서비스(입주 앱의 리버스 프록시)가 있으면
# 규칙을 함께 둔다. 새로 여는 것이 아니다 — 누가 들어올 수 있는지는 바깥의 Lightsail
# 방화벽(enable_public_web)이 정한다. 이미 있는 규칙이면 ufw 가 건너뛴다.
for web_port in 80 443; do
    if [ -n "$(sudo ss -H -tln "sport = :$web_port" 2>/dev/null | unexpected_listeners "")" ]; then
        sudo ufw allow "$web_port/tcp" comment 'public web; outer Lightsail firewall decides exposure' >/dev/null
        ok "호스트 방화벽: 서비스 중인 $web_port/tcp 유지"
    fi
done
sudo ufw --force enable >/dev/null

if [ "$ACCOUNT_ONLY" = 1 ]; then
    ok "계정·sudo·호스트 방화벽 설정 완료"
    exit 0
fi

# --- 4. herdr 바이너리 ------------------------------------------------------
# 에이전트 계정 소유로 ~/.local/bin/herdr 에 둔다. herdr 공식 설치기(herdr.dev/install.sh)도
# 같은 자리에 놓으므로 그 계정에서 sudo 없이 `herdr update` 가 그대로 동작한다.
# 설치기를 파이프로 실행하는 대신 릴리스 자산을 직접 받아 GitHub 이 계산한 digest 와
# 대조한다 (docs/stability-plan.md 4.1, 4.3).
if [ "$HERDR_VERSION" = latest ]; then
    [ -z "$HERDR_SHA256" ] || die "latest 사용 시 HERDR_SHA256 은 비워 둘 것. 체크섬을 고정하려면 HERDR_VERSION 도 태그로 고정한다."
    release_api=https://api.github.com/repos/herdrdev/herdr/releases/latest
else
    [[ "$HERDR_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "HERDR_VERSION 은 latest 또는 v0.9.5 같은 태그여야 한다 (현재: $HERDR_VERSION)."
    release_api="https://api.github.com/repos/herdrdev/herdr/releases/tags/$HERDR_VERSION"
fi
fetch_release() { curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' "$release_api"; }
release="$(retry 3 fetch_release)" || die "herdr 릴리스 정보 조회에 실패했다 ($release_api)."
tag="$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<<"$release")" \
    || die "herdr 안정판 태그를 확인할 수 없다 (초안이거나 프리릴리스)."
download_url="$(jq -er --arg a "$asset" '.assets[] | select(.name == $a) | .browser_download_url' <<<"$release")" \
    || die "릴리스 $tag 에 $asset 자산이 없다."
github_sha="$(jq -r --arg a "$asset" '.assets[] | select(.name == $a) | .digest // empty' <<<"$release")"
github_sha="${github_sha#sha256:}"

expected_sha="${HERDR_SHA256:-$github_sha}"
if [ -z "$expected_sha" ]; then
    [ "$HERDR_REQUIRE_CHECKSUM" = 1 ] \
        && die "기대 SHA256 을 구하지 못했고 HERDR_REQUIRE_CHECKSUM=1 이다 — 설치하지 않았다."
    warn "릴리스 $tag 의 $asset 에 GitHub digest 가 없다. 크기·ELF 검사만 한다."
fi

current_sha=""
if sudo test -x "$HERDR_BIN"; then
    current_sha="$(sudo sha256sum "$HERDR_BIN" | awk '{print $1}')"
fi

herdr_changed=0
if [ -n "$expected_sha" ] && [ "${current_sha,,}" = "${expected_sha,,}" ]; then
    ok "herdr $tag 이미 설치됨 ($HERDR_BIN)"
else
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    say "herdr $tag 내려받기 ($asset)"
    fetch_asset() { curl -fsSL --retry 3 "$download_url" -o "$tmp"; }
    retry 3 fetch_asset || die "herdr $tag 다운로드가 3회 모두 실패했다."

    # ELF 헤더와 아키텍처만으로는 중간 오염을 못 거르므로 체크섬까지 본다.
    file_info="$(LC_ALL=C file "$tmp")"
    grep -q 'ELF .* executable' <<<"$file_info" || die "다운로드 파일이 ELF 실행 파일이 아니다: $file_info"
    grep -Fq "$machine_pattern" <<<"$file_info" || die "다운로드 파일 아키텍처가 호스트와 다르다: $file_info"
    actual_sha="$(sha256sum "$tmp" | awk '{print $1}')"
    if [ -n "$expected_sha" ]; then
        [ "${expected_sha,,}" = "${actual_sha,,}" ] || die "SHA256 이 일치하지 않는다 — 설치하지 않았다.
  기대: $expected_sha
  실제: $actual_sha"
        ok "SHA256 검증 통과 ($actual_sha)"
    fi

    # 에이전트 계정이 직접 옮긴다 — root 소유 파일이 하나라도 생기면 `herdr update` 가
    # 그 계정으로 실패한다. 같은 디렉터리 안의 mv 라 원자적이고, 돌고 있는 서버는 이전
    # inode 를 계속 쓴다.
    chmod 0644 "$tmp"
    as_agent mkdir -p "$AGENT_BIN"
    as_agent install -m 0755 "$tmp" "$HERDR_BIN.new"
    as_agent mv -f "$HERDR_BIN.new" "$HERDR_BIN"
    rm -f "$tmp"
    trap - EXIT
    herdr_changed=1
    ok "herdr $tag → $HERDR_BIN${current_sha:+ (이전 바이너리 교체)}"
fi

# sudo 의 secure_path 와 로그인하지 않은 셸에서도 찾게 한다. 링크는 에이전트 계정 소유의
# 실행 파일을 가리키기만 하므로 갱신은 여전히 그 계정이 한다.
if [ -e /usr/local/bin/herdr ] && [ ! -L /usr/local/bin/herdr ]; then
    warn "/usr/local/bin/herdr 가 링크가 아닌 파일이다 (root 설치로 보인다). 링크로 바꾼다."
fi
sudo ln -sfn "$HERDR_BIN" /usr/local/bin/herdr

as_agent "$HERDR_BIN" --version >/dev/null 2>&1 || die "'$HERDR_BIN --version' 이 실패한다."
ok "$(as_agent "$HERDR_BIN" --version 2>/dev/null | head -1)"

# --- 5. 에이전트 통합 -------------------------------------------------------
# 공식 통합이 있으면 herdr 서버가 재시작한 뒤(재부팅 포함) Claude Code·Codex 대화를
# `claude --resume` / `codex resume` 으로 다시 이어 준다. 없으면 같은 자리에 빈 셸이 뜬다.
# 통합은 각 CLI 의 설정(~/.claude, ~/.codex)에 훅을 추가한다.
for agent in $HERDR_INTEGRATIONS; do
    if ! as_agent bash -c 'command -v "$1"' bash "$agent" >/dev/null 2>&1; then
        warn "'$agent' CLI 가 $AGENT_USER 계정에 없다 — 통합을 건너뛴다 (./install/02-agent-cli.sh)."
        continue
    fi
    if as_agent env PATH="$AGENT_BIN:/usr/local/bin:/usr/bin:/bin" "$HERDR_BIN" integration install "$agent" >/dev/null 2>&1; then
        ok "herdr 통합: $agent"
    else
        warn "herdr 통합 설치 실패: $agent — 수동: sudo -u $AGENT_USER -H herdr integration install $agent"
    fi
done

# --- 6. systemd 유닛 --------------------------------------------------------
# 어디까지 조일 수 있는지는 이 계정의 sudo 정책이 정한다 (docs/stability-plan.md 6.4).
#   NoNewPrivileges 는 setuid 를 전면 차단하므로 sudo 경로 자체를 막는다 — AGENT_SUDO=off
#   일 때만 켠다. ProtectSystem/ProtectHome 은 유닛의 마운트 네임스페이스에 걸리므로
#   패널에서 sudo 로 띄운 자식까지 함께 묶인다.
hardening=""
case "$AGENT_SUDO" in
    off)
        hardening="NoNewPrivileges=true
RestrictSUIDSGID=true
RestrictRealtime=true
ProtectSystem=full
ProtectHome=read-only
ReadWritePaths=$AGENT_HOME
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true"
        ok "유닛 하드닝: 전체 (AGENT_SUDO=off)"
        ;;
    *)
        hardening="# NoNewPrivileges / ProtectSystem / ProtectHome 은 AGENT_SUDO=off 일 때만 켠다.
# sudo 를 쓰는 현행 구성에서 켜면 에이전트의 호스트 관리 경로가 막힌다 (6.4).
# RestrictSUIDSGID / RestrictRealtime 같은 seccomp 계열 옵션도 여기서는 켜지 않는다 —
# User= 가 있는 유닛에서는 systemd 가 NoNewPrivileges=yes 를 함께 건다 (systemd.exec(5))."
        ok "유닛 하드닝: 기본 (AGENT_SUDO=$AGENT_SUDO — sudo 경로와 충돌하는 항목은 제외)"
        ;;
esac

unit_path="/etc/systemd/system/$HERDR_UNIT"
unit_tmp="$(mktemp)"
cat > "$unit_tmp" <<UNIT
# install/04-herdr-server.sh 가 생성. 손으로 고치지 말고 스크립트를 다시 실행한다.
[Unit]
Description=herdr agent multiplexer server ($AGENT_USER)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5
# 재시작 한도를 소진해 failed 로 떨어지면 알린다 — 침묵 장애를 막는 지점이다.
# 유닛은 install/07-monitoring.sh 가 만든다. 없으면 systemd 가 조용히 무시한다.
OnFailure=agent-host-alert@%N.service

[Service]
Type=simple
User=$AGENT_USER
Group=$AGENT_GROUP
WorkingDirectory=$AGENT_HOME
Environment=HOME=$AGENT_HOME
Environment=USER=$AGENT_USER
Environment=LOGNAME=$AGENT_USER
# 패널은 \$SHELL 을 띄운다. 비대화형 유닛에는 SHELL 이 없으므로 명시한다.
Environment=SHELL=/bin/bash
Environment=LANG=C.UTF-8
Environment=PATH=$AGENT_BIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# 소켓과 세션 상태는 \$HOME/.config/herdr 에 생긴다. SSH 로 붙어 실행하는 \`herdr\` 가
# 같은 경로를 보므로 이 서버에 그대로 붙는다.
ExecStart=$HERDR_BIN server
# SIGTERM 을 받으면 herdr 가 세션을 저장하고 패널을 정리한다. 남은 자식은 시간 초과 뒤 정리된다.
KillMode=mixed
TimeoutStopSec=30
Restart=on-failure
RestartSec=5
# PrivateTmp 는 켜지 않는다. \`herdr --remote\` 의 이미지 붙여넣기는 SSH 쪽에서 /tmp 에 파일을
# 쓰고 패널 안의 에이전트가 그 경로를 읽는다 — /tmp 가 갈라지면 파일이 보이지 않는다.
ProtectControlGroups=true
$hardening

# 메모리는 감시가 아니라 제어다. 커널 OOM killer 가 호스트에서 아무 프로세스나(입주 앱
# 포함) 고르게 두는 대신, 한도를 넘으면 이 유닛 안에서만 고른다 (5.3 / 6.4).
MemoryHigh=$HERDR_MEMORY_HIGH
MemoryMax=$HERDR_MEMORY_MAX
# 스왑 상한이 없으면 MemoryMax 에 닿기 전에 호스트 스왑을 다 채우며 멈추고, OOM 은 끝내
# 오지 않는다. 상한을 두면 그 지점에서 위 제어가 실제로 일어난다.
MemorySwapMax=$HERDR_MEMORY_SWAP_MAX
# 패널 하나(빌드·테스트·에이전트)가 OOM 으로 죽어도 나머지 패널은 살려 둔다. Orca 때의
# OOMPolicy=stop 은 서버 전체를 내려 모든 에이전트를 함께 끝냈다. herdr 서버 자신이 죽으면
# Restart=on-failure 가 다시 띄우고 레이아웃·대화가 복원된다.
OOMPolicy=continue

[Install]
WantedBy=multi-user.target
UNIT

unit_changed=0
if sudo test -f "$unit_path" && sudo cmp -s "$unit_tmp" "$unit_path"; then
    ok "$HERDR_UNIT 유닛 변경 없음"
else
    sudo install -o root -g root -m 0644 "$unit_tmp" "$unit_path"
    unit_changed=1
    ok "$HERDR_UNIT 유닛 기록 ($unit_path)"
fi
rm -f "$unit_tmp"
sudo systemctl daemon-reload
sudo systemctl enable "$HERDR_UNIT" >/dev/null 2>&1

# --- 7. 서버 기동 -----------------------------------------------------------
if systemctl is-active --quiet "$HERDR_UNIT"; then
    ok "$HERDR_UNIT 실행 중 — 재시작하지 않는다 (패널 프로세스 보호)"
    if [ "$herdr_changed" -eq 1 ] || [ "$unit_changed" -eq 1 ]; then
        warn "바이너리나 유닛이 바뀌었다. 지금 서버는 이전 상태로 계속 돈다."
        warn "  패널을 살린 채 서버만 교체: sudo -u $AGENT_USER -H herdr update --handoff   (실험적)"
        warn "  또는 작업을 정리한 뒤:       sudo systemctl restart $HERDR_UNIT   (패널 프로세스 종료,"
        warn "                                레이아웃과 통합된 에이전트 대화는 복원된다)"
    fi
else
    # systemd 밖에서 띄운 herdr 서버(예: 유닛 전에 SSH 에서 `herdr` 를 실행)가 소켓을 잡고
    # 있으면 유닛의 서버는 "already running" 으로 바로 끝나 재시작을 반복한다. 그 서버의
    # 패널을 대신 끄지 않는다 — 사람이 정리하게 한다.
    if pgrep -u "$AGENT_USER" -x herdr >/dev/null 2>&1; then
        die "systemd 밖에서 도는 herdr 프로세스가 있다 ($AGENT_USER). 그 안의 작업을 정리한 뒤
  sudo -u $AGENT_USER -H herdr server stop
  을 실행하고 이 스크립트를 다시 실행할 것."
    fi
    sudo systemctl reset-failed "$HERDR_UNIT" 2>/dev/null || true
    say "$HERDR_UNIT 시작"
    sudo systemctl start "$HERDR_UNIT"
    ready=0
    for _ in $(seq 1 30); do
        if sudo test -S "$HERDR_SOCKET"; then ready=1; break; fi
        systemctl is-active --quiet "$HERDR_UNIT" || break
        sleep 1
    done
    if [ "$ready" -ne 1 ]; then
        sudo journalctl -u "$HERDR_UNIT" -n 30 --no-pager >&2 || true
        die "herdr 서버 소켓($HERDR_SOCKET)이 30초 안에 생기지 않았다. 위 저널을 확인할 것."
    fi
    ok "herdr 서버 준비됨 ($HERDR_SOCKET)"
fi

# --- 8. 드리프트 기준값 -----------------------------------------------------
# 설치 직후의 sudoers 드롭인과 유닛 파일 해시를 남긴다. verify-host.sh 가 이 값과
# 대조해 누군가 바꿨는지 본다 (docs/stability-plan.md 6.6-4).
sudo install -d -o root -g root -m 0700 "$BASELINE_DIR"
record_baseline() {
    local name="$1" path="$2"
    if sudo test -e "$path"; then
        sudo sha256sum "$path" | awk '{print $1}' \
            | sudo tee "$BASELINE_DIR/$name.sha256" >/dev/null
    else
        sudo rm -f "$BASELINE_DIR/$name.sha256"
    fi
}
record_baseline sudoers-agent "$sudoers_file"
record_baseline sudoers-log   "$sudo_log_file"
record_baseline herdr-server  "$unit_path"
sudo chmod 0600 "$BASELINE_DIR"/*.sha256 2>/dev/null || true
ok "드리프트 기준값 기록 ($BASELINE_DIR)"

cat <<TXT

에이전트 계정 등록 (최초 1회):
  sudo -u $AGENT_USER -H /bin/bash -c 'cd "\$HOME" && exec codex login --device-auth'
  sudo -u $AGENT_USER -H /bin/bash -c 'cd "\$HOME" && exec gh auth login'

접속 방법: $SCRIPT_DIR/util/show-herdr-access.sh
다음: ./install/05-repos.sh
TXT
