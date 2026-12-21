#!/usr/bin/env bash
# 호스트 설정 1/7 — 코딩 에이전트 공통 툴체인, 스왑, Node, 보안 패치.
#
#   실행 위치: 서버 (ubuntu 계정)

. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

export DEBIAN_FRONTEND=noninteractive

require_supported_os
[[ "$NODE_MAJOR" =~ ^[0-9]{2}$ ]] || die "NODE_MAJOR 는 22 같은 두 자리 메이저여야 한다 (현재: $NODE_MAJOR)."
[ -z "$AUTO_REBOOT_TIME" ] || [[ "$AUTO_REBOOT_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] \
    || die "AUTO_REBOOT_TIME 은 비우거나 HH:MM 이어야 한다 (현재: $AUTO_REBOOT_TIME)."

# --- 패키지 갱신이 상시 서비스를 끊지 않게 ------------------------------------
# Ubuntu 24.04 의 needrestart 는 비대화형 apt 실행 뒤 "오래된 라이브러리를 쓰는 서비스"를
# 스스로 재시작한다. 에이전트 서버가 거기 걸리면 돌고 있던 에이전트·빌드가 전부 끝난다.
# 아래 apt-get upgrade 보다 먼저 예외를 적어 둔다. 이 서버들은 사람이 작업을 정리한 뒤
# 직접 재시작한다.
sudo install -d -o root -g root -m 0755 /etc/needrestart/conf.d
sudo tee /etc/needrestart/conf.d/60-agent-host.conf >/dev/null <<'CONF'
# install/01-host-base.sh 가 생성. 에이전트 세션을 들고 있는 서버는 자동 재시작하지 않는다.
$nrconf{override_rc}{qr(^(herdr-server|paseo-server|orca-serve)\.service$)} = 0;
CONF

# --- 타임존 ---------------------------------------------------------------
# 입주 앱의 cron.d 는 타임존을 선언할 수 없어 호스트 설정을 그대로 따르고, Lightsail
# 자동 스냅샷 시각은 UTC 정시다. 두 시각을 같은 기준으로 읽으려면 호스트가 UTC 여야
# 한다. 기본 Ubuntu 이미지도 UTC 지만, 가정이 아니라 선언으로 남긴다.
if [ "$(timedatectl show -p Timezone --value)" = "$HOST_TIMEZONE" ]; then
    ok "타임존 $HOST_TIMEZONE"
else
    say "타임존 $HOST_TIMEZONE 적용"
    sudo timedatectl set-timezone "$HOST_TIMEZONE"
    ok "타임존 $(timedatectl show -p Timezone --value)"
fi

say "패키지 갱신"
# APT 미러와 nodesource 는 일시 장애가 잦다. 한 번 실패했다고 설치 전체를 되돌리지
# 않는다 (lib.sh 의 retry). docs/stability-plan.md 4.1.
# 첫 부팅 직후에는 apt-daily 가 색인 잠금을 쥐고 있을 수 있다. 6회면 약 1분 반을 기다린다.
retry 6 apt_get update -qq || die "apt-get update 가 6회 모두 실패했다. 네트워크와 apt 잠금을 확인할 것."
retry 3 apt_get upgrade -y -qq || die "apt-get upgrade 가 3회 모두 실패했다."

say "빌드 도구 설치"
# herdr 는 단일 바이너리라 추가 런타임이 필요 없다. Orca 시절의 Xvfb·GTK·FUSE(AppImage)
# 패키지는 더 설치하지 않는다 (이미 깔린 호스트에서 지우지도 않는다).
retry 3 apt_get install -y -qq \
    build-essential python3 python3-venv git gh curl ca-certificates gnupg unzip tmux \
    file jq zlib1g-dev ufw \
    || die "빌드 도구 설치가 3회 모두 실패했다."

# --- 스왑 4GB ---------------------------------------------------------------
if swapon --show | grep -q '/swapfile'; then
    ok "스왑 이미 활성"
else
    say "스왑 4GB 생성"
    sudo fallocate -l 4G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile >/dev/null
    sudo swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
    ok "스왑 활성 + fstab 등록"
fi

# --- Node -------------------------------------------------------------------
node_major() { node -v 2>/dev/null | sed -n -E 's/^v([0-9]+)\..*/\1/p'; }
if [ "$(node_major)" -ge "$NODE_MAJOR" ] 2>/dev/null; then
    ok "Node $(node -v) 이미 설치됨"
else
    say "Node $NODE_MAJOR 설치 (NodeSource APT 저장소)"
    # 예전에는 setup_22.x 스크립트를 내려받아 root 셸로 바로 실행했다. 그 스크립트가 하는 일은
    # 서명 키와 저장소 한 줄을 등록하는 것뿐이므로 여기서 직접 한다 — 내려받은 코드를 root 로
    # 실행하지 않고, 이 키는 signed-by 로 이 저장소의 패키지에만 쓰인다.
    keyring=/etc/apt/keyrings/nodesource.gpg
    key_tmp="$(mktemp)"
    trap 'rm -f "$key_tmp" "$key_tmp.gpg"' EXIT
    fetch_node_key() { curl -fsSL --retry 3 -o "$key_tmp" https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key; }
    retry 3 fetch_node_key || die "NodeSource 서명 키를 내려받지 못했다."
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$key_tmp" || die "NodeSource 서명 키 형식이 아니다 (내려받은 내용을 확인할 것)."
    gpg --batch --yes --dearmor -o "$key_tmp.gpg" "$key_tmp" || die "NodeSource 서명 키 변환(gpg --dearmor)에 실패했다."
    sudo install -d -o root -g root -m 0755 /etc/apt/keyrings
    sudo install -o root -g root -m 0644 "$key_tmp.gpg" "$keyring"
    rm -f "$key_tmp" "$key_tmp.gpg"
    trap - EXIT
    echo "deb [arch=$(dpkg --print-architecture) signed-by=$keyring] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
        | sudo tee /etc/apt/sources.list.d/nodesource.list >/dev/null
    # Ubuntu 저장소의 nodejs(더 낮은 메이저)가 다시 잡히지 않게 한다.
    sudo tee /etc/apt/preferences.d/nodesource >/dev/null <<'PIN'
Package: nodejs
Pin: origin deb.nodesource.com
Pin-Priority: 600
PIN
    retry 3 apt_get update -qq || die "NodeSource 저장소 색인 갱신이 3회 모두 실패했다."
    retry 3 apt_get install -y -qq nodejs || die "Node 설치가 3회 모두 실패했다."
    [ "$(node_major)" -ge "$NODE_MAJOR" ] 2>/dev/null \
        || die "Node 를 설치했지만 메이저가 $NODE_MAJOR 미만이다 (현재: $(node -v 2>/dev/null || echo 없음))."
    ok "Node $(node -v)"
fi

# --- 보안 패치 --------------------------------------------------------------
say "unattended-upgrades"
retry 3 apt_get install -y -qq unattended-upgrades \
    || die "unattended-upgrades 설치가 3회 모두 실패했다."
# dpkg-reconfigure 는 대화형이라 설정 파일을 직접 쓴다 (동일한 결과).
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
    | sudo tee /etc/apt/apt.conf.d/20auto-upgrades >/dev/null
# 재부팅 정책을 패키지 기본값에 맡기지 않고 선언한다. 커널 패치는 재부팅해야 효력이 생긴다
# (2026-11-27 CVE-2026-98432 는 패치가 깔린 뒤에도 옛 커널로 돌고 있었다).
#   AUTO_REBOOT_TIME 이 비면 재부팅하지 않고, 07-monitoring.sh 의 감시가 "재부팅 대기"를 알린다.
#   HH:MM 이면 그 시각에 스스로 재부팅한다 (에이전트 세션과 입주 앱이 잠시 끊긴다).
if [ -n "$AUTO_REBOOT_TIME" ]; then
    auto_reboot=true
    reboot_time="$AUTO_REBOOT_TIME"
else
    auto_reboot=false
    reboot_time="02:00"
fi
sudo tee /etc/apt/apt.conf.d/52agent-host-unattended >/dev/null <<CONF
// install/01-host-base.sh 가 생성. 재부팅 정책은 .env 의 AUTO_REBOOT_TIME 하나로 정한다.
Unattended-Upgrade::Automatic-Reboot "$auto_reboot";
Unattended-Upgrade::Automatic-Reboot-Time "$reboot_time";
// 쓰지 않는 옛 커널이 /boot 를 채워 다음 커널 패치가 실패하는 일을 막는다.
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
// 기본 설정은 Ubuntu 공식 저장소만 갱신한다. 이 호스트의 외부 저장소 둘도 같은 날 패치한다
// (2026-12-13 확인: Tailscale 1.104.7 → 1.106.5, Node 22.23.5 → 22.24.0 이 밀려 있었다).
//   Tailscale  — 사설망과 Paseo 웹 UI 의 관문. 갱신 때 tailscaled 가 재시작되어 tailnet 연결이
//                1분 안팎 끊긴다 (공개 웹은 영향 없다).
//   NodeSource — Codex·Paseo 가 도는 런타임. 저장소 주소가 node_\${NODE_MAJOR}.x 로 고정이라
//                메이저는 바뀌지 않는다. 돌고 있는 Paseo 는 재시작 때 새 런타임을 쓴다.
// 목록은 다른 apt.conf.d 파일의 것과 합쳐진다 (Ubuntu 기본 Allowed-Origins 는 그대로 남는다).
Unattended-Upgrade::Origins-Pattern {
    "origin=Tailscale,site=pkgs.tailscale.com";
    "site=deb.nodesource.com,codename=nodistro";
};
CONF
sudo systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
if [ "$auto_reboot" = true ]; then
    ok "보안 패치 자동 적용 켜짐 — 재부팅이 필요하면 $AUTO_REBOOT_TIME ($HOST_TIMEZONE) 에 재부팅한다"
else
    ok "보안 패치 자동 적용 켜짐 — 재부팅은 알림만 보낸다 (AUTO_REBOOT_TIME 미설정)"
fi

# --- journald 보존 크기 -----------------------------------------------------
# 디스크가 조용히 차는 가장 흔한 경로다. 상시 유닛들은 stdout/stderr 를 저널로 보낸다.
# docs/stability-plan.md 5.2-2 / 11.1.
say "journald 보존 크기 제한 ($JOURNAL_MAX_USE)"
sudo install -d -o root -g root -m 0755 /etc/systemd/journald.conf.d
sudo tee /etc/systemd/journald.conf.d/60-limit.conf >/dev/null <<CONF
# install/01-host-base.sh 가 생성. 저널이 디스크를 조용히 채우지 않게 한다.
[Journal]
SystemMaxUse=$JOURNAL_MAX_USE
RuntimeMaxUse=100M
CONF
sudo systemctl restart systemd-journald
ok "SystemMaxUse=$JOURNAL_MAX_USE"

free -h
say "다음: ./install/02-agent-cli.sh"
