#!/usr/bin/env bash
# Paseo 는 ubuntu 소유, systemd 는 부팅/장애 복구를 담당한다.
#
#   실행 위치: 서버 (ubuntu 계정)
#
# 접속 경로는 둘뿐이다.
#   - SSH 터널 (기본). Paseo 는 127.0.0.1 에만 묶인다.
#   - PASEO_WEB_UI=1 이면 Tailscale Serve 가 tailnet 안에서만 HTTPS 로 내보낸다.
# 공인 방화벽에는 어느 쪽도 열지 않고, 공개 Funnel 은 쓰지 않는다. Paseo 자체에는 기본 인증이
# 없다 — 이 주소에 닿는 기기는 곧 ubuntu 계정(sudo 포함)이다. tailnet ACL 로 기기를 좁히고,
# 필요하면 ubuntu 셸에서 `paseo daemon set-password` 로 비밀번호를 건다.
#
# 이미 돌고 있는 Paseo 는 재시작하지 않는다. 재시작하면 그 안의 에이전트가 모두 끝난다.
# 패키지·유닛·설정이 바뀌었으면 알려만 주고, 다음 재시작 때 적용되게 둔다.
. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

[ "$AGENT_USER" = ubuntu ] || die "stock_chatbot 통합 설치는 ubuntu 계정을 사용한다."
need npm
need node
need curl
need jq

# --- 0. 입력 검사 -----------------------------------------------------------
# 값은 npm 인자와 유닛 파일에 그대로 들어간다. 모양이 맞는 것만 통과시킨다.
valid_version "$PASEO_VERSION" && [ "$PASEO_VERSION" != stable ] \
    || die "PASEO_VERSION 은 latest 또는 0.1.90 같은 정확한 버전이어야 한다 (현재: $PASEO_VERSION)."
paseo_want="${PASEO_VERSION#v}"
[[ "$PASEO_PORT" =~ ^[0-9]{2,5}$ ]] || die "PASEO_PORT 는 포트 번호여야 한다 (현재: $PASEO_PORT)."
for limit in "$PASEO_MEMORY_HIGH" "$PASEO_MEMORY_MAX" "$PASEO_MEMORY_SWAP_MAX"; do
    [[ "$limit" =~ ^[0-9]+[KMGT]?$ ]] || die "PASEO_MEMORY_* 는 1800M 같은 값이어야 한다 (현재: $limit)."
done
case "$PASEO_WEB_UI" in 0|1) ;; *) die "PASEO_WEB_UI 는 0 또는 1 이어야 한다 (현재: $PASEO_WEB_UI)." ;; esac
node_major="$(node -v | sed -n -E 's/^v([0-9]+)\..*/\1/p')"
[ "${node_major:-0}" -ge "$NODE_MAJOR" ] \
    || die "Node $(node -v) 는 너무 낮다 (필요: $NODE_MAJOR 이상). ./install/01-host-base.sh 를 다시 실행할 것."

agent_dir="$(agent_home)"
agent_path="$agent_dir/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
paseo_bin="$agent_dir/.local/bin/paseo"
paseo_home="$agent_dir/.paseo"
paseo_local="127.0.0.1:$PASEO_PORT"
unit_name=paseo-server.service
unit_path="/etc/systemd/system/$unit_name"
paseo_cli() { as_agent env PATH="$agent_path" PASEO_HOME="$paseo_home" "$paseo_bin" "$@"; }

for legacy in orca-serve.service herdr-server.service; do
    if systemctl is-active --quiet "$legacy"; then
        die "$legacy 가 실행 중이다. 기존 작업을 마친 뒤 해당 서비스를 중지하고 다시 실행한다."
    fi
done

running=0
systemctl is-active --quiet "$unit_name" && running=1
restart_needed=0

# --- 1. 패키지 --------------------------------------------------------------
sudo install -d -o ubuntu -g ubuntu -m 0700 "$paseo_home"
sudo chown -hR ubuntu:ubuntu "$paseo_home"
as_agent env PATH="$agent_path" npm config set prefix "$agent_dir/.local" --location=user
paseo_installed() {
    as_agent env PATH="$agent_path" npm ls -g --depth 0 --json 2>/dev/null \
        | jq -r '.dependencies["@getpaseo/cli"].version // empty' 2>/dev/null
}
have="$(paseo_installed || true)"
if [ "$running" = 1 ]; then
    ok "실행 중인 Paseo 패키지 유지${have:+ ($have)} — 업데이트는 작업 종료 후 ubuntu 계정에서 실행"
    if [ "$paseo_want" != latest ] && [ -n "$have" ] && [ "$have" != "$paseo_want" ]; then
        warn "고정한 버전($paseo_want)과 설치된 버전($have)이 다르다. 작업을 마친 뒤:"
        warn "  sudo systemctl stop $unit_name && npm install -g @getpaseo/cli@$paseo_want && sudo systemctl start $unit_name"
    fi
elif [ -n "$have" ] && [ "$paseo_want" != latest ] && [ "$have" = "$paseo_want" ]; then
    ok "@getpaseo/cli@$have 이미 설치됨"
else
    say "설치: @getpaseo/cli@$paseo_want${have:+ (현재 $have)}"
    install_paseo() {
        as_agent env PATH="$agent_path" npm install -g --no-fund --no-audit --fetch-retries 5 \
            "@getpaseo/cli@$paseo_want" >/dev/null
    }
    retry 3 install_paseo || die "@getpaseo/cli@$paseo_want 설치가 3회 모두 실패했다."
    ok "@getpaseo/cli@$(paseo_installed || echo '?')"
fi
sudo test -x "$paseo_bin" || die "Paseo 실행 파일이 없다: $paseo_bin"
sudo ln -sfn "$paseo_bin" /usr/local/bin/paseo
if [ "$paseo_want" = latest ]; then
    warn "PASEO_VERSION 이 latest 다. 서버를 다시 세울 때 같은 판을 받으려면 .env 에 지금 버전을 적는다."
fi

# --- 2. 웹 UI (Tailscale Serve) ---------------------------------------------
# 설정은 공식 CLI(`paseo daemon config set`)로 쓴다 — 스키마 검사를 거친다.
# 허용 호스트에는 이 서버의 MagicDNS 이름 하나만 더한다. Host 헤더가 다른 요청은 Paseo 가 거부한다.
serve_target="http://$paseo_local"
if [ "$PASEO_WEB_UI" = 1 ]; then
    need tailscale
    ts_status="$(tailscale status --json 2>/dev/null)" \
        || die "Tailscale 이 연결되어 있지 않다. 먼저 ./install/03-private-network.sh 를 실행할 것."
    ts_dns="$(jq -r '.Self.DNSName // empty' <<<"$ts_status" | sed 's/\.$//')"
    [[ "$ts_dns" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.ts\.net$ ]] \
        || die "Tailscale MagicDNS 이름을 찾지 못했다 (값: '${ts_dns:-없음}'). tailnet 에서 MagicDNS 와 HTTPS 인증서를 켤 것."
    # tailnet 에서 HTTPS 인증서를 켜지 않았으면 `tailscale serve` 는 켜는 주소를 출력하고
    # 사람이 켤 때까지 기다린다. 설치가 말없이 멈추지 않게 여기서 먼저 확인한다.
    jq -e '(.CertDomains // []) | length > 0' <<<"$ts_status" >/dev/null 2>&1 \
        || die "이 tailnet 은 HTTPS 인증서가 꺼져 있다. Tailscale 관리 화면(DNS → HTTPS Certificates)에서 켠 뒤
  다시 실행하거나, 웹 UI 없이 설치하려면 .env 에서 PASEO_WEB_UI=0 으로 둘 것."

    say "Paseo 웹 UI 설정 ($ts_dns)"
    config="$paseo_home/config.json"
    # 웹 UI 자체는 아래 유닛의 PASEO_WEB_UI_ENABLED 로 켠다 (환경값이 설정 파일보다 뒤에 적용된다).
    # 허용 호스트는 설정 파일에 적는다. 실패해도 설치를 멈추지 않는다 — 그때 Paseo 는 이 이름의
    # 요청을 "Invalid Host header" 로 거부할 뿐이고, 아래에 고치는 명령을 남긴다.
    # daemon.hostnames 가 true(모든 호스트 허용)면 좁혀진 상태가 아니다. 알려 주고 그대로 둔다 —
    # 사람이 의식적으로 연 값을 설치기가 말없이 바꾸지 않는다.
    host_state="$(sudo jq -r --arg h "$ts_dns" '
        (.daemon.hostnames // []) as $l
        | if $l == true then "any"
          elif ($l | type) == "array" and ($l | index($h)) != null then "present"
          else "missing" end' "$config" 2>/dev/null || echo missing)"
    case "$host_state" in
        present) ok "허용 호스트에 $ts_dns 있음" ;;
        any)     warn "daemon.hostnames 가 true 다 — 모든 Host 헤더를 받는다. 이 서버 이름만 남기는 것을 권장한다." ;;
        *)
            hostnames_json="$(sudo jq -c --arg h "$ts_dns" \
                '((.daemon.hostnames // []) | if type == "array" then . else [] end) + [$h] | unique' \
                "$config" 2>/dev/null || true)"
            [ -n "$hostnames_json" ] || hostnames_json="$(jq -cn --arg h "$ts_dns" '[$h]')"
            if paseo_cli daemon config set daemon.hostnames "$hostnames_json" >/dev/null 2>&1; then
                restart_needed=1
                ok "허용 호스트에 $ts_dns 추가"
            else
                warn "허용 호스트 설정에 실패했다. ubuntu 셸에서 직접 실행한 뒤 Paseo 를 재시작할 것:"
                warn "  paseo daemon config set daemon.hostnames '$hostnames_json'"
            fi
            ;;
    esac
fi

# --- 3. systemd 유닛 --------------------------------------------------------
# foreground 실행(`daemon run`)은 환경값을 설정 파일보다 뒤에 적용한다. 그래서 listen 주소와
# relay 는 config.json 이 어떻게 바뀌든 여기 값으로 고정된다.
web_ui_env="# 웹 UI 는 켜지 않는다 (PASEO_WEB_UI=0). 설정 파일에서 켜 둔 값은 그대로 따른다."
[ "$PASEO_WEB_UI" != 1 ] || web_ui_env="Environment=PASEO_WEB_UI_ENABLED=true"
unit="$(mktemp)"
trap 'rm -f "$unit"' EXIT
cat > "$unit" <<UNIT
# install/04-paseo-server.sh 가 생성. 손으로 고치지 말고 스크립트를 다시 실행한다.
[Unit]
Description=Paseo coding agent server
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5
# 재시작 한도를 소진해 failed 로 떨어지면 알린다. 유닛은 install/07-monitoring.sh 가 만든다.
OnFailure=agent-host-alert@%N.service

[Service]
Type=simple
User=ubuntu
Group=ubuntu
WorkingDirectory=$agent_dir
Environment=HOME=$agent_dir
Environment=USER=ubuntu
Environment=LOGNAME=ubuntu
Environment=SHELL=/bin/bash
Environment=LANG=C.UTF-8
Environment=PATH=$agent_path
Environment=PASEO_HOME=$paseo_home
Environment=PASEO_LISTEN=$paseo_local
Environment=PASEO_RELAY_ENABLED=false
$web_ui_env
ExecStart=$paseo_bin daemon run
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
# 메모리는 감시가 아니라 제어다. 한도를 넘으면 커널이 호스트의 아무 프로세스(입주 앱 포함)가
# 아니라 이 유닛 안에서만 고른다. 스왑 상한이 없으면 MemoryMax 에 닿기 전에 호스트 스왑을
# 다 채우며 멈춘다 (2026-10-11, 10-13 장애).
MemoryHigh=$PASEO_MEMORY_HIGH
MemoryMax=$PASEO_MEMORY_MAX
MemorySwapMax=$PASEO_MEMORY_SWAP_MAX
# 에이전트 하나가 OOM 으로 죽어도 유닛 전체를 내리지 않는다. 데몬 자신이 죽으면
# Restart=on-failure 가 다시 띄운다.
OOMPolicy=continue
# sudo 를 쓰는 계정이므로 NoNewPrivileges 와 seccomp 계열 옵션은 걸지 않는다 — User= 가 있는
# 유닛에서 그 옵션들은 NoNewPrivileges=yes 를 함께 걸어 에이전트의 sudo 를 막는다 (systemd.exec(5)).

[Install]
WantedBy=multi-user.target
UNIT

unit_changed=0
if sudo test -f "$unit_path" && sudo cmp -s "$unit" "$unit_path"; then
    ok "$unit_name 유닛 변경 없음"
else
    sudo install -o root -g root -m 0644 "$unit" "$unit_path"
    sudo systemctl daemon-reload
    unit_changed=1
    ok "$unit_name 유닛 기록 ($unit_path)"
fi

# --- 4. 기동 ----------------------------------------------------------------
sudo systemctl enable "$unit_name" >/dev/null 2>&1
if [ "$running" = 1 ]; then
    ok "$unit_name 실행 중 — 재시작하지 않는다 (에이전트 세션 보호)"
    if [ "$unit_changed" = 1 ] || [ "$restart_needed" = 1 ]; then
        warn "유닛이나 설정이 바뀌었다. 지금 서버는 이전 상태로 계속 돈다."
        warn "  작업을 정리한 뒤: sudo systemctl restart $unit_name"
    fi
else
    # systemd 밖에서 띄운 Paseo 가 포트를 잡고 있으면 유닛의 데몬은 바로 끝나 재시작을 반복하고,
    # 아래 health 검사는 그 다른 데몬을 보고 통과해 버린다. 그 안의 작업을 대신 끄지 않는다.
    if curl -fsS --max-time 2 "http://$paseo_local/api/health" >/dev/null 2>&1; then
        die "$PASEO_PORT 에 별도 Paseo 가 실행 중이다. 해당 daemon 을 종료한 뒤 재실행한다."
    fi
    sudo systemctl reset-failed "$unit_name" 2>/dev/null || true
    say "$unit_name 시작"
    sudo systemctl start "$unit_name"
fi
retry 6 curl -fsS --max-time 5 "http://$paseo_local/api/health" >/dev/null \
    || { sudo journalctl -u "$unit_name" -n 30 --no-pager >&2 || true; die "Paseo 가 $paseo_local 에서 응답하지 않는다. 위 저널을 확인할 것."; }
sudo systemctl is-active --quiet "$unit_name" || die "$unit_name 가 active 가 아니다."
# 비밀번호를 건 데몬은 CLI 에도 비밀번호를 요구한다. 생존 여부는 위 health 가 이미 확인했다.
paseo_cli --host "$paseo_local" daemon status >/dev/null 2>&1 \
    || warn "paseo daemon status 가 실패했다 (비밀번호를 건 데몬이면 정상). 수동 확인: paseo --host $paseo_local daemon status"

# loopback 밖에서 듣고 있으면 설정이 어긋난 것이다. UFW 가 막더라도 여기서 멈춘다.
exposed="$(sudo ss -H -tln "sport = :$PASEO_PORT" 2>/dev/null | unexpected_listeners "" || true)"
[ -z "$exposed" ] || die "Paseo 가 loopback 밖에서 듣고 있다: $exposed
  유닛의 PASEO_LISTEN 과 $paseo_home/config.json 의 daemon.listen 을 확인할 것."
ok "Paseo 는 loopback 에만 묶여 있다 ($paseo_local)"

# --- 5. Tailscale Serve -----------------------------------------------------
if [ "$PASEO_WEB_UI" = 1 ]; then
    serve_json="$(sudo tailscale serve status --json 2>/dev/null || echo '{}')"
    # Funnel 은 같은 주소를 인터넷 전체에 연다. Paseo 로 이어지는 Funnel 이 있으면 멈춘다.
    funnel_hits="$(paseo_funnel_exposure "$serve_target" <<<"$serve_json" || true)"
    [ -z "$funnel_hits" ] || die "Tailscale Funnel 이 Paseo 를 인터넷에 공개하고 있다: $funnel_hits
  sudo tailscale funnel reset 으로 끈 뒤 다시 실행할 것."
    serve_has_target() {
        jq -e --arg t "$serve_target" '[.. | objects | .Proxy? // empty] | index($t) != null' >/dev/null 2>&1
    }
    if serve_has_target <<<"$serve_json"; then
        ok "Tailscale Serve 이미 설정됨 → $serve_target"
    else
        say "Tailscale Serve 설정 → $serve_target (tailnet 안에서만)"
        # 출력을 숨기지 않는다 — 기능을 켜야 하면 tailscale 이 그 주소를 여기에 적는다.
        # 기다리는 상태로 들어가면 60초 뒤 끊는다.
        sudo timeout 60 tailscale serve --bg "$serve_target" \
            || die "tailscale serve 설정에 실패했다 (또는 60초 안에 끝나지 않았다). 위 출력에 켜는 주소가 있으면 연 뒤 다시 실행할 것."
        # 0 으로 끝났더라도 실제로 걸렸는지 다시 읽어 확인한다.
        serve_json="$(sudo tailscale serve status --json 2>/dev/null || echo '{}')"
        serve_has_target <<<"$serve_json" \
            || die "tailscale serve 가 성공으로 끝났지만 $serve_target 로 가는 설정이 없다. sudo tailscale serve status 로 확인할 것."
    fi
    ok "Paseo 웹: https://$ts_dns/ (Tailscale 에 연결된 기기에서만)"
    warn "이 주소에 닿는 tailnet 기기는 ubuntu 계정(sudo 포함)과 같다. tailnet ACL 로 기기를 좁히고,"
    warn "필요하면 ubuntu 셸에서 paseo daemon set-password 로 비밀번호를 건다."
fi

# --- 6. 드리프트 기준값 -----------------------------------------------------
sudo install -d -o root -g root -m 0700 "$BASELINE_DIR"
sudo sha256sum "$unit_path" | awk '{print $1}' \
    | sudo tee "$BASELINE_DIR/paseo-server.sha256" >/dev/null
sudo chmod 0600 "$BASELINE_DIR/paseo-server.sha256"

ok "Paseo 준비 완료 ($paseo_local${ts_dns:+, https://$ts_dns/})"
