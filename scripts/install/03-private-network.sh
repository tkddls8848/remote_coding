#!/usr/bin/env bash
# 호스트 설정 3/7 — Tailscale 사설망.
#
# 관리 PC 가 같은 tailnet 에 있으면 공인 IP 대신 MagicDNS 이름으로 SSH 에 붙는다
# (herdr 접속 경로). 공인 22 는 관리자 IP /32 로만 열려 있어 관리 PC 의 네트워크가
# 바뀌면 막히지만 tailnet 경로는 그대로다. herdr 는 포트를 따로 열지 않는다.

. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

export DEBIAN_FRONTEND=noninteractive

need curl
need jq

if command -v tailscale >/dev/null 2>&1; then
    ok "Tailscale 이미 설치됨"
else
    . /etc/os-release
    [ "${ID:-}" = ubuntu ] || die "이 설치 스크립트는 Ubuntu를 대상으로 한다 (감지: ${ID:-unknown})."
    codename="${VERSION_CODENAME:-}"
    [ -n "$codename" ] || die "Ubuntu VERSION_CODENAME을 찾지 못했다."

    [[ "$codename" =~ ^[a-z]+$ ]] || die "Ubuntu VERSION_CODENAME 형식이 예상과 다르다: $codename"

    say "Tailscale 공식 APT 저장소 등록 ($codename)"
    # 내려받다 끊긴 파일이 키·저장소 자리에 놓이지 않게, 임시 파일로 받아 내용을 확인한 뒤 옮긴다.
    # 저장소 줄은 signed-by 로 이 키만 믿어야 한다 — 그렇지 않은 줄은 등록하지 않는다.
    ts_tmp="$(mktemp -d)"
    trap 'rm -rf "$ts_tmp"' EXIT
    fetch_ts_key()  { curl -fsSL --retry 3 -o "$ts_tmp/key.gpg" "https://pkgs.tailscale.com/stable/ubuntu/${codename}.noarmor.gpg"; }
    fetch_ts_list() { curl -fsSL --retry 3 -o "$ts_tmp/tailscale.list" "https://pkgs.tailscale.com/stable/ubuntu/${codename}.tailscale-keyring.list"; }
    retry 3 fetch_ts_key  || die "Tailscale 서명 키를 내려받지 못했다."
    retry 3 fetch_ts_list || die "Tailscale 저장소 정의를 내려받지 못했다."
    [ -s "$ts_tmp/key.gpg" ] || die "Tailscale 서명 키가 비어 있다."
    grep -qE '^deb \[signed-by=/usr/share/keyrings/tailscale-archive-keyring\.gpg\] https://pkgs\.tailscale\.com/' "$ts_tmp/tailscale.list" \
        || die "Tailscale 저장소 정의가 예상한 형식이 아니다 (signed-by 가 없거나 주소가 다르다). 등록하지 않았다."
    sudo install -o root -g root -m 0644 "$ts_tmp/key.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg
    sudo install -o root -g root -m 0644 "$ts_tmp/tailscale.list" /etc/apt/sources.list.d/tailscale.list
    rm -rf "$ts_tmp"
    trap - EXIT
    retry 3 apt_get update -qq || die "apt-get update 가 3회 모두 실패했다."
    retry 3 apt_get install -y -qq tailscale || die "Tailscale 설치가 3회 모두 실패했다."
fi

sudo systemctl enable --now tailscaled

if [ -n "$TAILSCALE_HOSTNAME" ]; then
    [[ "$TAILSCALE_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] \
        || die "TAILSCALE_HOSTNAME 형식이 잘못되었다: $TAILSCALE_HOSTNAME"
fi

tailscale_up_args=()
[ -z "$TAILSCALE_HOSTNAME" ] || tailscale_up_args+=(--hostname="$TAILSCALE_HOSTNAME")

if tailscale ip -4 >/dev/null 2>&1; then
    if [ -n "$TAILSCALE_HOSTNAME" ]; then
        sudo tailscale set --hostname="$TAILSCALE_HOSTNAME"
    fi
else
    say "Tailscale 최초 인증"
    warn "아래에 표시되는 URL을 관리 PC 브라우저에서 열어 인증한다. 인증될 때까지 이 단계는 대기한다."
    echo
    sudo tailscale up "${tailscale_up_args[@]}"
    echo
fi

tailscale_ip=""
for _ in $(seq 1 30); do
    # 아직 주소가 없으면 tailscale 이 0 이 아닌 값으로 끝난다. pipefail 아래에서 그 실패가
    # 스크립트를 끝내면 30번 기다리는 이 루프가 첫 바퀴에서 죽는다.
    tailscale_ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
    [ -z "$tailscale_ip" ] || break
    sleep 1
done
[ -n "$tailscale_ip" ] || die "Tailscale 인증 후에도 IPv4를 받지 못했다. ./install/03-private-network.sh를 다시 실행할 것."

if [ -n "$TAILSCALE_HOSTNAME" ]; then
    hostname_converged=0
    for _ in $(seq 1 30); do
        current_hostname="$(tailscale status --json | jq -r '.Self.HostName // empty')"
        if [ "${current_hostname,,}" = "${TAILSCALE_HOSTNAME,,}" ]; then
            hostname_converged=1
            break
        fi
        sleep 1
    done
    [ "$hostname_converged" -eq 1 ] \
        || die "Tailscale 호스트명이 30초 안에 반영되지 않았다 (현재: ${current_hostname:-없음}, 기대: $TAILSCALE_HOSTNAME)."
fi

tailscale_dns="$(tailscale status --json | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
[ -n "$tailscale_dns" ] || die "Tailscale MagicDNS 이름을 찾지 못했다. tailnet에서 MagicDNS를 활성화할 것."

ok "Tailscale 연결됨: $tailscale_ip"
ok "MagicDNS: $tailscale_dns"

cat <<'TXT'
관리 PC에도 Tailscale을 설치하고 같은 tailnet에 로그인해야 한다.
다음: ./install/04-herdr-server.sh
TXT
