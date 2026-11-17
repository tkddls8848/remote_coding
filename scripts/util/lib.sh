#!/usr/bin/env bash
# 모든 호스트 설정 스크립트가 공통으로 쓰는 설정 로딩 / 출력 / 가드.
# 직접 실행하지 않고 source 한다.
#
# AWS 자원(인스턴스/고정 IP/방화벽) 조회·생성은 여기 없다 — ../../terraform 이 담당한다.
# 이 파일은 install/ 및 util/ 스크립트에서만 쓴다.

set -euo pipefail

UTIL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$UTIL_DIR/.." && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$ROOT_DIR/.env"

# 로컬과 서버 모두 최상위 .env 하나만 읽는다.
if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

# 상대 경로는 현재 작업 디렉터리가 아닌 저장소 루트 기준이다.
# provision-host.sh가 호출하는 sync-host.sh에도 같은 Terraform 대상을 전달한다.
TERRAFORM_DIR="${TERRAFORM_DIR:-$ROOT_DIR/terraform}"
case "$TERRAFORM_DIR" in
    /*|[A-Za-z]:[\\/]*) ;;
    *) TERRAFORM_DIR="$ROOT_DIR/$TERRAFORM_DIR" ;;
esac
export TERRAFORM_DIR

# --- 에이전트 계정 -----------------------------------------------------------
# 코딩 에이전트(Claude Code, Codex)와 herdr 서버가 도는 계정. 사람도 SSH 로 이 계정에
# 붙어 `herdr` 로 같은 세션에 들어간다.
#
# 예전(Orca 시절) 변수 이름은 ORCA_* 였다. 이미 그 이름으로 적힌 .env 가 그대로 동작하도록
# 새 이름이 비어 있으면 옛 이름의 값을 읽는다. 새로 적을 때는 새 이름을 쓴다.
AGENT_USER="${AGENT_USER:-${ORCA_SERVICE_USER:-ubuntu}}"
# ubuntu 면 요청한 로컬 비밀번호를 쓴다. 빈 값이면 기존 비밀번호를 바꾸지 않는다.
# ${X-기본값} 은 "설정되지 않았을 때만" 기본값이다 — 빈 값으로 명시하면 빈 값이 유지된다.
if [ -n "${AGENT_USER_PASSWORD+set}" ]; then
    :
elif [ -n "${ORCA_SERVICE_PASSWORD+set}" ]; then
    AGENT_USER_PASSWORD="$ORCA_SERVICE_PASSWORD"
elif [ "$AGENT_USER" = ubuntu ]; then
    AGENT_USER_PASSWORD=ubuntu
else
    AGENT_USER_PASSWORD=""
fi
# 비밀번호를 쓸 때 요구하는 최소 길이. docs/stability-plan.md 6.9.
AGENT_USER_PASSWORD_MIN_LEN="${AGENT_USER_PASSWORD_MIN_LEN:-${ORCA_SERVICE_PASSWORD_MIN_LEN:-5}}"

# 에이전트 계정의 sudo 권한. 이 계정으로 붙은 사람과 에이전트가 호스트를 직접 관리한다.
#   nopasswd  — sudo 그룹 + NOPASSWD:ALL 드롭인 (기본). 비밀번호 없이 무엇이든 root.
#   whitelist — sudo 그룹 + AGENT_SUDO_WHITELIST 에 열거한 명령만 NOPASSWD.
#   password  — sudo 그룹만. 실행할 때마다 AGENT_USER_PASSWORD 를 입력해야 한다.
#   off       — sudo 그룹에서 빼고 드롭인을 지운다.
# 이 호스트는 입주 앱과 공유한다. sudo 를 준다는 것은 이 계정이 /srv/<앱>/.env 를 포함해
# 호스트 전체를 읽고 쓸 수 있다는 뜻이다. docs/stability-plan.md 6.0~6.1 참조.
AGENT_SUDO="${AGENT_SUDO:-${ORCA_SERVICE_SUDO:-nopasswd}}"
# whitelist 모드에서 NOPASSWD 로 허용할 명령. sudoers Cmnd 문법을 그대로 쓰며 줄 단위로
# 적는다. 에이전트가 실제로 쓰는 명령을 `sudoreplay` 로 관찰한 뒤 좁혀 나간다.
# 옛 ORCA_SUDO_WHITELIST 는 orca-serve 를 가리키므로 이어받지 않는다.
AGENT_SUDO_WHITELIST="${AGENT_SUDO_WHITELIST:-$(cat <<'WL'
/usr/bin/systemctl restart herdr-server.service
/usr/bin/systemctl stop herdr-server.service
/usr/bin/systemctl start herdr-server.service
/usr/bin/systemctl status herdr-server.service
/usr/bin/systemctl is-active herdr-server.service
/usr/bin/journalctl -u herdr-server.service *
/usr/bin/apt-get update
/usr/bin/apt-get install *
/usr/bin/apt-get upgrade
WL
)}"
# sudo I/O 로깅. root 로 무엇을 실행했는지 남기는 최소선이다 (sudoreplay 로 재생).
# docs/stability-plan.md 6.1-3 / 6.6-1 — P0 항목이므로 기본값이 on 이다.
SUDO_IO_LOG="${SUDO_IO_LOG:-${ORCA_SUDO_LOG:-on}}"
SUDO_IO_LOG_DIR="${SUDO_IO_LOG_DIR:-${ORCA_SUDO_LOG_DIR:-/var/log/sudo-io}}"

# --- herdr ------------------------------------------------------------------
# herdr(https://github.com/herdrdev/herdr)는 에이전트 계정의 ~/.local/bin/herdr 에 그
# 계정 소유로 설치한다 — Claude Code·Codex 와 같이 sudo 없이 `herdr update` 로 갱신된다.
# latest 면 설치 때마다 최신 안정판을 받는다. 재현성이 필요하면 v0.9.5 처럼 태그로 고정한다.
HERDR_VERSION="${HERDR_VERSION:-latest}"
# 기대 SHA256. 비워 두면 GitHub 이 릴리스 자산마다 계산해 둔 digest 와 대조한다.
# 값을 적으려면 HERDR_VERSION 도 태그로 고정한다. docs/stability-plan.md 4.3.
HERDR_SHA256="${HERDR_SHA256:-}"
# 1 이면 기대 체크섬을 구하지 못했을 때 설치를 중단한다.
HERDR_REQUIRE_CHECKSUM="${HERDR_REQUIRE_CHECKSUM:-0}"
# 서버 재시작 뒤 에이전트 대화를 이어 주는 공식 통합(`herdr integration install <agent>`).
# 공백 구분. 비우면 설치하지 않는다 (재시작 뒤에는 빈 셸로 돌아온다).
HERDR_INTEGRATIONS="${HERDR_INTEGRATIONS-claude codex}"
# herdr-server.service 의 메모리 상한. herdr 서버가 띄운 모든 패널(에이전트, 빌드, 테스트)이
# 이 유닛의 cgroup 안에 들어간다. 커널 OOM killer 가 입주 앱을 고르는 대신 한도를 넘은 이
# 서비스만 예측 가능하게 멈추게 한다. docs/stability-plan.md 5.3 / 6.4.
# 2G 였을 때는 chronicle 검색 서버(약 1.3GB)와 Orca(약 1.3GB)만으로 그 선에 붙어 멈췄다
# (2026-10-13). herdr 자체는 가볍지만 그 아래 에이전트·검색 서버는 그대로이므로 값을 잇는다.
HERDR_MEMORY_HIGH="${HERDR_MEMORY_HIGH:-${ORCA_MEMORY_HIGH:-2600M}}"
HERDR_MEMORY_MAX="${HERDR_MEMORY_MAX:-${ORCA_MEMORY_MAX:-2800M}}"
# 이 서비스가 쓸 수 있는 스왑. 상한이 없으면 한도를 넘은 작업이 MemoryMax 에 닿기 전에
# 호스트 스왑을 다 채우며 멈추고, OOM 은 끝내 오지 않는다 (2026-10-11, 10-13 장애).
HERDR_MEMORY_SWAP_MAX="${HERDR_MEMORY_SWAP_MAX:-${ORCA_MEMORY_SWAP_MAX:-512M}}"
TAILSCALE_HOSTNAME="${TAILSCALE_HOSTNAME:-}"
# 호스트 타임존. 입주 앱의 cron.d 시각(타임존을 선언할 수 없다)과 Lightsail 자동 스냅샷
# 시각(UTC 정시)이 같은 기준을 보도록 UTC 로 고정한다. 앱별 스케줄이 현지 시각을 원하면
# 유닛 파일의 systemd timer 에서 타임존을 선언한다.
HOST_TIMEZONE="${HOST_TIMEZONE:-UTC}"

# --- 에이전트 CLI 버전 ------------------------------------------------------
# latest 면 매 실행 최신을 받는다 (재현성 없음). 배포를 고정하려면 정확한 버전을 적는다.
CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION:-latest}"
CODEX_VERSION="${CODEX_VERSION:-latest}"

# --- 저장소 클론 신뢰경계 ---------------------------------------------------
# 클론할 저장소(공백 구분). 이 목록이 호스트의 신뢰경계다 — 실제 작업 대상만 적는 것을
# 권장한다(REPOS="gong-go homepage"). all 이면 GITHUB_OWNER 의 저장소를 gh 로 열거한다.
REPOS="${REPOS:-all}"
GITHUB_OWNER="${GITHUB_OWNER:-tkddls8848}"
# REPOS=all 열거에 포크를 포함할지. 포크는 제3자가 쓴 코드이고 에이전트는 그것을 읽고
# 명령을 실행한다. 기본은 제외다. docs/stability-plan.md 6.2.
REPOS_INCLUDE_FORKS="${REPOS_INCLUDE_FORKS:-0}"
REPOS_INCLUDE_ARCHIVED="${REPOS_INCLUDE_ARCHIVED:-0}"

# --- 알림 -------------------------------------------------------------------
# 장애·보안 이벤트를 보낼 웹훅 (Slack/Discord 호환 JSON {"text": ...}).
# 비어 있으면 /var/log/agent-host-alert.log 에만 남긴다. 값은 커밋하지 않는다.
ALERT_WEBHOOK="${ALERT_WEBHOOK:-}"
DISK_WARN_PERCENT="${DISK_WARN_PERCENT:-80}"
SWAP_WARN_PERCENT="${SWAP_WARN_PERCENT:-70}"
JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-500M}"

# --- 백업 -------------------------------------------------------------------
# s3://버킷/접두사 형태. 비어 있으면 util/backup-host.sh 가 로컬 아카이브만 만든다.
BACKUP_S3_URI="${BACKUP_S3_URI:-}"
# SSE-KMS 고객 관리 키. 자격증명을 백업한다면 사실상 필수다 (7.1-3).
BACKUP_KMS_KEY_ID="${BACKUP_KMS_KEY_ID:-}"
# 자격증명(.codex, gh 토큰)까지 담을지. 담으면 복구는 쉬워지고 노출면은 넓어진다.
BACKUP_INCLUDE_CREDENTIALS="${BACKUP_INCLUDE_CREDENTIALS:-0}"
BACKUP_LOCAL_DIR="${BACKUP_LOCAL_DIR:-/var/backups/agent-host}"

# --- VS Code Remote-SSH 키 --------------------------------------------------
# 에이전트 계정에만 등록할 전용 공개키. 파일 경로 또는 `ssh-ed25519 AAAA... 주석` 원문.
# 비워 두면 06-vscode-remote.sh 는 ubuntu 의 키를 복사하지 않고 중단한다 —
# 키 하나가 두 계정을 동시에 여는 상태를 기본값으로 두지 않는다 (6.3).
# (AGENT_USER 가 ubuntu 면 관리 키를 그대로 쓰므로 필요 없다.)
AGENT_SSH_PUBLIC_KEY="${AGENT_SSH_PUBLIC_KEY:-${ORCA_SSH_PUBLIC_KEY:-}}"
# 1 이면 예전 동작대로 ubuntu 의 authorized_keys 를 복사한다. 의식적으로만 켠다.
AGENT_SSH_REUSE_ADMIN_KEY="${AGENT_SSH_REUSE_ADMIN_KEY:-${ORCA_SSH_REUSE_ADMIN_KEY:-0}}"

# 설치 시점의 기준값(해시)을 두는 곳. verify-host.sh 가 드리프트를 여기와 대조한다.
BASELINE_DIR="${BASELINE_DIR:-/var/lib/agent-host/baseline}"

# --- 호스트 공용 경로 --------------------------------------------------------
# 알림 스크립트·설정·로그. install/07-monitoring.sh 가 만들고 다른 스크립트가 쓴다.
NOTIFY_BIN=/usr/local/sbin/agent-host-notify
ALERT_LOG=/var/log/agent-host-alert.log
# herdr 서버 유닛. 서버는 소켓·세션 상태를 에이전트 계정의 ~/.config/herdr 에 둔다
# (XDG_RUNTIME_DIR 과 무관). 그래서 SSH 로 붙어 `herdr` 를 실행하면 이 유닛이 띄운
# 서버에 그대로 붙는다.
HERDR_UNIT=herdr-server.service

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  xx\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' 가 필요하다. 먼저 설치할 것."; }

# retry N CMD... — 지수 백오프로 N 회까지 다시 시도한다.
# npm registry / GitHub API / nodesource 중 하나의 일시 장애가 설치 전체를 되돌리지
# 않게 한다. docs/stability-plan.md 4.1.
#   retry 3 sudo apt-get install -y foo
# 명령이 파이프라인이면 함수로 감싸서 넘긴다 (retry 3 my_fn).
retry() {
    local tries="$1"; shift
    local delay="${RETRY_BASE_DELAY:-3}"
    local n=1
    while true; do
        if "$@"; then
            # 호출부가 stdout 을 캡처하는 경우가 있다. 진행 상황은 stderr 로만 낸다.
            [ "$n" -eq 1 ] || printf '\033[1;32m  ok\033[0m %s\n' "재시도 $n 회째 성공: $1" >&2
            return 0
        fi
        if [ "$n" -ge "$tries" ]; then
            warn "$tries 회 모두 실패: $*"
            return 1
        fi
        warn "실패 ($n/$tries) — ${delay}초 뒤 재시도: $1"
        sleep "$delay"
        n=$((n + 1))
        delay=$((delay * 2))
    done
}

# sudo 대상이 /home/ubuntu 아래의 접근 불가능한 현재 디렉터리를 물려받으면 gh/git/herdr 가
# 시작 단계에서 실패할 수 있다. 에이전트 계정 명령은 항상 그 계정의 HOME에서 실행한다.
as_agent() {
    sudo -u "$AGENT_USER" -H /bin/bash -c 'cd "$HOME" && exec "$@"' bash "$@"
}

# 에이전트 계정의 홈. 계정이 아직 없으면 빈 문자열.
agent_home() {
    getent passwd "$AGENT_USER" | cut -d: -f6
}

# terraform/ 의 output 값을 읽는다. 아직 apply 되지 않았으면 빈 문자열.
# 주의: output 이 없을 때 terraform 은 exit 0 으로 "Warning: No outputs found" 를
#       stdout 에 흘린다. 그대로 두면 경고문이 값으로 잡히므로 걸러낸다.
tf_output() {
    local v
    v="$( cd "$TERRAFORM_DIR" && terraform output -no-color -raw "$1" 2>/dev/null )" || return 0
    case "$v" in *"No outputs found"* | *"Warning:"* | *"Error:"*) return 0 ;; esac
    printf '%s' "$v"
}
