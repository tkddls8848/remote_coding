#!/usr/bin/env bash
# 호스트에서 실행할 CLI 스크립트와 설정을 서버로 복사한다.
#
#   실행 위치: 로컬
#   전제: terraform apply (terraform/) 로 인스턴스가 떠 있고, SSH 가 열려 있을 것
#         (build/final 모두 SSH 22가 현재 공인 IP에 열려 있음)

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need scp
need ssh
need terraform

STATIC_IP="${STATIC_IP:-$(tf_output static_ip)}"
[ -n "$STATIC_IP" ] || STATIC_IP="$(tf_output public_ip)"   # 감싼 state 의 옛 output 이름
[ -n "$STATIC_IP" ] || die "고정 IP 를 찾을 수 없다. terraform apply 를 먼저 실행할 것 (terraform/README.md)."
[[ "$STATIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "STATIC_IP 가 IPv4 주소가 아니다: $STATIC_IP"
export STATIC_IP

# Keep the Tailscale MagicDNS name aligned with the stable Lightsail instance name.
# The default Ubuntu EC2 hostname (ip-172-...) can change when an instance is rebuilt.
TAILSCALE_HOSTNAME="${TAILSCALE_HOSTNAME:-$(tf_output instance_name)}"

say "대상: ubuntu@$STATIC_IP"

# 기본 키가 아닌 키로 만든 인스턴스면 provision-host.sh 가 SSH_KEY 를 넘겨준다.
# accept-new 는 처음 보는 호스트의 키만 받아 적고, 이미 아는 호스트의 키가 바뀌었으면 거부한다.
# provision-host.sh 가 Lightsail API 로 받은 호스트 키를 known_hosts 에 먼저 적어 두면
# 이 접속은 처음부터 검증된 키로만 붙는다.
SSH_ARGS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
[ -n "${SSH_KEY:-}" ] && SSH_ARGS+=(-o IdentitiesOnly=yes -i "$SSH_KEY")

AGENT_SERVER="${PROVISION_AGENT_SERVER:-$AGENT_SERVER}"
AUTO_SNAPSHOT_TIME_UTC="$(tf_output auto_snapshot_time_utc)"
REPOS_EXCLUDE="${REPOS_EXCLUDE:-}"
REPOS_LIMIT="${REPOS_LIMIT:-300}"
STOCK_CHATBOT_BRANCH="${STOCK_CHATBOT_BRANCH:-main}"
STOCK_CHATBOT_BACKUP_CRON="${STOCK_CHATBOT_BACKUP_CRON:-1}"

# 로컬에서는 파일 경로로 적는 편이 자연스럽지만 서버는 그 파일을 볼 수 없다.
# 경로면 여기서 내용으로 풀어 보낸다.
if [ -n "$AGENT_SSH_PUBLIC_KEY" ]; then
    key_path="${AGENT_SSH_PUBLIC_KEY/#\~/$HOME}"
    if [ -f "$key_path" ]; then
        AGENT_SSH_PUBLIC_KEY="$(head -1 "$key_path")"
    fi
    case "$AGENT_SSH_PUBLIC_KEY" in
        ssh-*|ecdsa-*|sk-ssh-*|sk-ecdsa-*) ;;
        *) die "AGENT_SSH_PUBLIC_KEY 가 OpenSSH 공개키도, 읽을 수 있는 파일 경로도 아니다: $AGENT_SSH_PUBLIC_KEY" ;;
    esac
fi

# 서버로 보내는 설정. 값은 lib.sh 가 로컬 .env 에서 읽어 정리한 것이다 (옛 ORCA_* 이름도
# 거기서 새 이름으로 옮겨진다). 서버의 .env 에는 새 이름만 쓴다.
# 여기 없는 값(RUNPOD_API_KEY, STOCK_CHATBOT_ENV_FILE 같은 로컬 전용 값)은 서버로 가지 않는다.
# 서버의 .env 는 그대로 source 되므로 모든 값을 %q 로 인용해 쓴다 — 값에 든 따옴표·$()·줄바꿈이
# 서버에서 명령으로 실행되지 않는다.
SYNC_VARS=(
    REPOS REPOS_EXCLUDE REPOS_LIMIT REPOS_INCLUDE_FORKS REPOS_INCLUDE_ARCHIVED GITHUB_OWNER
    AGENT_USER AGENT_SUDO AGENT_SUDO_WHITELIST AGENT_SERVER
    AGENT_USER_PASSWORD AGENT_USER_PASSWORD_MIN_LEN AGENT_USER_PASSWORD_LOCK
    AGENT_SSH_PUBLIC_KEY AGENT_SSH_REUSE_ADMIN_KEY
    SUDO_IO_LOG SUDO_IO_LOG_DIR SUDO_IO_LOG_RETENTION_DAYS
    HERDR_VERSION HERDR_SHA256 HERDR_REQUIRE_CHECKSUM HERDR_INTEGRATIONS
    HERDR_MEMORY_HIGH HERDR_MEMORY_MAX HERDR_MEMORY_SWAP_MAX
    PASEO_VERSION PASEO_PORT PASEO_WEB_UI
    PASEO_MEMORY_HIGH PASEO_MEMORY_MAX PASEO_MEMORY_SWAP_MAX
    NODE_MAJOR CLAUDE_CODE_VERSION CODEX_VERSION
    SUPPORTED_UBUNTU_MIN SKIP_OS_CHECK AUTO_REBOOT_TIME
    TAILSCALE_HOSTNAME HOST_TIMEZONE ALLOWED_PUBLIC_TCP_PORTS
    ALERT_WEBHOOK DISK_WARN_PERCENT SWAP_WARN_PERCENT JOURNAL_MAX_USE
    BACKUP_S3_URI BACKUP_KMS_KEY_ID BACKUP_INCLUDE_CREDENTIALS BACKUP_LOCAL_DIR
    STOCK_CHATBOT_BRANCH STOCK_CHATBOT_BACKUP_CRON AUTO_SNAPSHOT_TIME_UTC
)

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
chmod 600 "$tmp"
{
    echo "# sync-host.sh 가 생성. 서버 스크립트가 읽는다."
    for name in "${SYNC_VARS[@]}"; do
        printf '%s=%q\n' "$name" "${!name-}"
    done
} > "$tmp"

# 새 디렉터리에 다 올린 뒤 한 번에 바꿔 끼운다. 지우고 다시 올리는 동안 서버의 일일 점검
# 타이머(agent-host-verify)가 뜨면 스크립트가 없어 실패 알림이 나간다. 디렉터리는 처음부터
# 0700 이라, 비밀번호·웹훅이 든 .env 가 올라가는 순간에도 다른 계정은 읽지 못한다.
remote=remote-lightsail-scripts
ssh "${SSH_ARGS[@]}" "ubuntu@$STATIC_IP" \
    "umask 077 && rm -rf ~/$remote.new && mkdir -p ~/$remote.new/scripts"
scp "${SSH_ARGS[@]}" -qr "$SCRIPT_DIR"/install "$SCRIPT_DIR"/util "ubuntu@$STATIC_IP:~/$remote.new/scripts/"
scp "${SSH_ARGS[@]}" -q "$tmp" "ubuntu@$STATIC_IP:~/$remote.new/.env"
ssh "${SSH_ARGS[@]}" "ubuntu@$STATIC_IP" "
    set -e
    find ~/$remote.new -type f -name '*.sh' -exec chmod 700 {} +
    chmod 600 ~/$remote.new/.env
    rm -rf ~/$remote.old
    if [ -e ~/$remote ]; then mv ~/$remote ~/$remote.old; fi
    mv ~/$remote.new ~/$remote
    rm -rf ~/$remote.old
"
ok "복사 완료"

# 단독 실행할 때만 다음 단계를 안내한다. provision-host.sh가 호출한 경우에는
# 상위 스크립트가 같은 안내를 한 번만 출력한다.
if [ "${SYNC_SHOW_NEXT_STEPS:-1}" = 1 ]; then
cat <<TXT

서버에 붙어서 순서대로 실행한다:

  ssh ubuntu@$STATIC_IP
  cd ~/remote-lightsail-scripts/scripts
  ./install/01-host-base.sh  # 툴체인 + 스왑 + Node
  ./install/02-agent-cli.sh  # Claude/Codex CLI 설치 (로그인은 사람이 직접)
  ./install/03-private-network.sh  # 최초 실행 시 인증 URL을 출력하고 완료될 때까지 대기
  ./install/04-herdr-server.sh  # Orca 가 아직 돌고 있으면 먼저 ./util/retire-orca.sh
  sudo -u ${AGENT_USER} -H /bin/bash -c 'cd "\$HOME" && exec codex login --device-auth'
  sudo -u ${AGENT_USER} -H /bin/bash -c 'cd "\$HOME" && exec gh auth login'
  ./install/05-repos.sh
  ./install/06-vscode-remote.sh
  ./install/09-host-hardening.sh  # sshd 전역 정책 (전 계정 키 인증 전용)
  ./install/07-monitoring.sh
  ./util/show-herdr-access.sh
  ./util/verify-host.sh
TXT
fi
