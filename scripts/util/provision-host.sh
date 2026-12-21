#!/usr/bin/env bash
# 인프라 생성부터 호스트 스크립트 복사까지 한 번에 수행한다.
#
#   실행 위치: 로컬
#   기본: 인프라 -> ubuntu CLI/Paseo -> stock_chatbot 설치/기동 -> 로컬 Paseo 등록.
#   최초 Tailscale / Codex / GitHub 로그인은 표시된 인증 절차를 완료하면 계속된다.
#
#   ./scripts/util/provision-host.sh [옵션]
#
#     -y, --auto-approve   terraform apply 를 확인 없이 실행한다
#         --phase X        build | final (기본: terraform.tfvars 값)
#         --skip-apply     Terraform을 건너뛰고 기존 서버에 설치/갱신한다
#         --infra-only     기존 동작: 인프라 생성과 스크립트 복사까지만
#         --host-only      이미 운영 중인 서버에 호스트 기준선만 다시 건다 (패치 정책 ·
#                          계정/sudo/방화벽 · sshd · Paseo 유닛 · 감시). 입주 앱은 설치·재배포
#                          하지 않고 앱 운영 env 도 보내지 않는다. 보통 --skip-apply 와 함께 쓴다.
#                          herdr 서버의 유닛은 고치지 않는다 (서버에서 04-herdr-server.sh)
#         --ssh-wait N     SSH 대기 횟수 (기본 40, 5초 간격)
#         --allow-destroy  자원을 지우거나 교체하는 plan 도 적용한다 (기본: 중단).
#                          인스턴스 교체는 그 디스크의 앱 데이터를 함께 지운다.
#         --reset-host-key 서버를 다시 만들어 SSH 호스트 키가 바뀐 것이 맞을 때,
#                          known_hosts 의 옛 키를 지우고 새 키를 받아들인다
#     -h, --help           이 도움말

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TERRAFORM_DIR="$(cd "$TERRAFORM_DIR" && pwd)"

AUTO_APPROVE=0
PHASE=""
SKIP_APPLY=0
SSH_WAIT=40
INFRA_ONLY=0
HOST_ONLY=0
ALLOW_DESTROY=0
RESET_HOST_KEY=0

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        -y|--auto-approve) AUTO_APPROVE=1 ;;
        --phase)           PHASE="${2:-}"; shift ;;
        --skip-apply)      SKIP_APPLY=1 ;;
        --infra-only)      INFRA_ONLY=1 ;;
        --host-only)       HOST_ONLY=1 ;;
        --ssh-wait)        SSH_WAIT="${2:-}"; shift ;;
        --allow-destroy)   ALLOW_DESTROY=1 ;;
        --reset-host-key)  RESET_HOST_KEY=1 ;;
        -h|--help)         usage; exit 0 ;;
        *)                 die "알 수 없는 옵션: $1 (--help 참고)" ;;
    esac
    shift
done

[ -z "$PHASE" ] || [ "$PHASE" = build ] || [ "$PHASE" = final ] \
    || die "--phase 는 build 또는 final 이어야 한다."
[[ "$SSH_WAIT" =~ ^[0-9]+$ ]] || die "--ssh-wait 는 숫자여야 한다."
[ "$INFRA_ONLY" -eq 0 ] || [ "$HOST_ONLY" -eq 0 ] || die "--infra-only 와 --host-only 는 함께 쓸 수 없다."

# --- 0. 전제 확인 -----------------------------------------------------------
say "전제 확인"
need terraform
need ssh
need scp
need ssh-keygen

if [ "$INFRA_ONLY" = 0 ] && [ "$HOST_ONLY" = 0 ]; then
    [ "$AGENT_USER" = ubuntu ] || die "통합 설치는 AGENT_USER=ubuntu 용이다."
    [ "$AGENT_SUDO" = nopasswd ] || die "통합 설치는 AGENT_SUDO=nopasswd 가 필요하다."
    export AGENT_SERVER=paseo
    export PROVISION_AGENT_SERVER=paseo
    : "${STOCK_CHATBOT_ENV_FILE:?로컬 .env에 STOCK_CHATBOT_ENV_FILE=앱의_운영_env_경로 를 지정한다}"
    case "$STOCK_CHATBOT_ENV_FILE" in
        /*|[A-Za-z]:[\\/]*) ;;
        *) STOCK_CHATBOT_ENV_FILE="$ROOT_DIR/$STOCK_CHATBOT_ENV_FILE" ;;
    esac
    # Git Bash 의 scp 는 C:/... 의 "C:" 를 원격 호스트 이름으로 읽는다. POSIX 경로로 바꿔 둔다.
    if command -v cygpath >/dev/null 2>&1; then
        STOCK_CHATBOT_ENV_FILE="$(cygpath -u "$STOCK_CHATBOT_ENV_FILE")"
    fi
    [ -s "$STOCK_CHATBOT_ENV_FILE" ] || die "stock_chatbot 운영 env 파일을 읽을 수 없다."
    # 엉뚱한 파일을 가리킨 채로 서버에 올리지 않게 dotenv 모양(KEY=값)인지만 본다.
    # 값은 읽거나 출력하지 않는다.
    grep -qE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$STOCK_CHATBOT_ENV_FILE" \
        || die "STOCK_CHATBOT_ENV_FILE 이 dotenv 형식이 아니다 (KEY=값 줄이 없다)."
    PASEO_CLI="${PASEO_CLI:-paseo}"
    command -v "$PASEO_CLI" >/dev/null 2>&1 || [ -x "$PASEO_CLI" ] \
        || die "로컬 Paseo CLI가 필요하다. .env의 PASEO_CLI에 실행 파일 경로를 지정한다."
    local_paseo_args=()
    [ -z "${PASEO_LOCAL_HOST:-}" ] || local_paseo_args=(--host "$PASEO_LOCAL_HOST")
    "$PASEO_CLI" "${local_paseo_args[@]}" host ls --json >/dev/null
fi

if command -v aws >/dev/null 2>&1; then
    aws sts get-caller-identity >/dev/null 2>&1 \
        || die "AWS 자격증명이 없다. 'aws configure' 를 먼저 실행할 것."

    # `aws login`의 login_session은 구버전 AWS provider가 직접 읽지 못할 수 있다.
    # AWS CLI가 해석한 단기 자격증명을 현재 프로세스에만 전달하고 파일에는 저장하지 않는다.
    if [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
        credential_env="$(aws configure export-credentials --format env 2>/dev/null | tr -d '\r')" \
            || die "AWS CLI 자격증명을 Terraform용 환경 변수로 내보내지 못했다."
        eval "$credential_env"
        unset credential_env
    fi
    ok "AWS 자격증명"
else
    warn "aws CLI 가 없다. Terraform 이 기본 자격증명 체인으로 인증한다."
fi

# terraform.tfvars 에서 값 하나를 읽는다 (없으면 빈 문자열).
tfvar() {
    [ -f "$TERRAFORM_DIR/terraform.tfvars" ] || return 0
    sed -n -E "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" \
        "$TERRAFORM_DIR/terraform.tfvars" | tail -1
}

if [ ! -f "$TERRAFORM_DIR/terraform.tfvars" ]; then
    cp "$TERRAFORM_DIR/terraform.tfvars.example" "$TERRAFORM_DIR/terraform.tfvars"
    warn "terraform.tfvars 가 없어 예시를 복사했다: $TERRAFORM_DIR/terraform.tfvars"
    warn "인스턴스 이름이나 리전을 바꾸려면 지금 수정하고 다시 실행할 것."
fi

if [ ! -f "$ENV_FILE" ]; then
    (umask 077; cp "$ROOT_DIR/.env.example" "$ENV_FILE")
    warn ".env 가 없어 예시를 복사했다: $ENV_FILE"
    warn "클론할 레포 목록(REPOS)은 install/05-repos.sh 실행 전에 맞춰 둘 것."
    # 이 실행에서 바로 반영한다.
    # shellcheck disable=SC1091
    . "$ENV_FILE"
fi

# SSH 키: terraform 이 file() 로 읽는 공개키와, 접속에 쓸 개인키가 모두 있어야 한다.
PUB_KEY="$(tfvar ssh_public_key_path)"
PUB_KEY="${PUB_KEY:-$HOME/.ssh/id_ed25519.pub}"
PUB_KEY="${PUB_KEY/#\~/$HOME}"
[ -f "$PUB_KEY" ] || die "공개키가 없다: $PUB_KEY
  ssh-keygen -t ed25519 -f \"${PUB_KEY%.pub}\" 로 만들거나
  terraform.tfvars 의 ssh_public_key_path 를 고칠 것."
ok "공개키 $PUB_KEY"

SSH_KEY="${PUB_KEY%.pub}"
SSH_ARGS=(-o StrictHostKeyChecking=accept-new)
if [ -f "$SSH_KEY" ]; then
    SSH_ARGS+=(-o IdentitiesOnly=yes -i "$SSH_KEY")
else
    SSH_KEY=""
    warn "개인키 ${PUB_KEY%.pub} 가 없다. ssh 기본 키/에이전트로 접속을 시도한다."
fi
export SSH_KEY

# --- 1. 인프라 -------------------------------------------------------------
# plan 파일 이름은 -chdir 기준 상대 경로로 넘긴다. 저장된 plan 에는 자원 상세가 그대로
# 담기므로 끝나면 지운다 (.gitignore 의 *.tfplan 에도 걸린다).
plan_name=".provision-$$.tfplan"
err=""
cleanup() { rm -f "$TERRAFORM_DIR/$plan_name" ${err:+"$err"}; }
trap cleanup EXIT

# 이번 실행이 인스턴스를 새로 만들었는가. 그때만 SSH 호스트 키가 바뀌는 것이 정상이다.
INSTANCE_CHANGED=0

if [ "$SKIP_APPLY" -eq 1 ]; then
    say "인프라 생성 건너뜀 (--skip-apply)"
else
    say "terraform init"
    terraform -chdir="$TERRAFORM_DIR" init -input=false

    plan_args=(-input=false)
    [ -n "$PHASE" ] && plan_args+=(-var "phase=$PHASE")

    # plan 을 파일로 남기고 그 파일을 그대로 적용한다 — 확인한 내용과 적용되는 내용이 같다.
    say "terraform plan${PHASE:+ (phase=$PHASE)}"
    terraform -chdir="$TERRAFORM_DIR" plan "${plan_args[@]}" -out="$plan_name"
    plan_text="$(terraform -chdir="$TERRAFORM_DIR" show -no-color "$plan_name")"
    plan_summary="$(grep -E '^Plan: ' <<<"$plan_text" | tail -1 || true)"
    destroy_count="$(sed -n -E 's/.* ([0-9]+) to destroy.*/\1/p' <<<"$plan_summary")"

    # 인스턴스 이름·이미지·AZ 를 바꾸면 terraform 은 인스턴스를 지우고 새로 만든다. 그 디스크에는
    # 입주 앱의 데이터와 에이전트 세션이 있다. 지우는 plan 은 의식적으로 켠 경우에만 적용한다.
    # 단, 상태를 담지 않는 자원은 막지 않는다 — 방화벽 규칙(public_ports)은 provider 가 제자리
    # 수정을 못 해 관리자 IP 가 바뀔 때마다 "교체"로 나오고, 고정 IP 연결과 키페어 등록도
    # 다시 만들면 그만이다. 그 밖의 자원이 하나라도 지워지면, 또는 지워지는 자원을 목록으로
    # 읽어 내지 못하면(출력 형식이 바뀐 경우) 멈춘다.
    if [ "${destroy_count:-0}" -gt 0 ] && [ "$ALLOW_DESTROY" -ne 1 ]; then
        destroy_lines="$(grep -E '^[[:space:]]*# .* (will be destroyed|must be replaced)' <<<"$plan_text" || true)"
        blocking_lines="$(grep -vE 'aws_lightsail_(instance_public_ports|static_ip_attachment|key_pair)\.[^ ]+ (will be destroyed|must be replaced)' <<<"$destroy_lines" || true)"
        if [ -z "$destroy_lines" ] || [ -n "$blocking_lines" ]; then
            printf '%s\n' "${blocking_lines:-$plan_summary}" >&2
            die "이 plan 은 데이터를 담은 자원을 지운다 (교체 포함). 적용하지 않았다.
  위 목록이 의도한 변경이 맞으면 스냅샷을 확인한 뒤 --allow-destroy 를 붙여 다시 실행할 것."
        fi
    fi
    if grep -qE '^[[:space:]]*# .*aws_lightsail_instance\.[A-Za-z0-9_]+ (will be created|must be replaced)' <<<"$plan_text"; then
        INSTANCE_CHANGED=1
    fi

    if [ -z "$plan_summary" ]; then
        ok "인프라 자원 변경 없음"
    elif [ "$AUTO_APPROVE" -ne 1 ]; then
        [ -t 0 ] || die "확인 입력을 받을 터미널이 없다. 터미널에서 실행하거나 -y 를 붙일 것."
        printf '\n  %s\n' "$plan_summary"
        read -r -p "  위 plan 을 적용하려면 yes 를 입력: " answer
        [ "$answer" = yes ] || die "적용하지 않았다."
    fi

    say "terraform apply${PHASE:+ (phase=$PHASE)}"
    terraform -chdir="$TERRAFORM_DIR" apply -input=false "$plan_name"
    rm -f "$TERRAFORM_DIR/$plan_name"
    ok "인프라 반영 완료"
fi

STATIC_IP="$(tf_output static_ip)"
# 최상위 모듈을 감싼 state(terraform/paseo-tokyo 등)는 예전에 public_ip 라는 이름으로만
# 내보냈다. 새 output 은 apply 한 뒤에야 state 에 생기므로, 그 전에도 --skip-apply 가 돌게 한다.
[ -n "$STATIC_IP" ] || STATIC_IP="$(tf_output public_ip)"
[[ "$STATIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
    || die "static_ip output 을 읽지 못했다 (값: '${STATIC_IP:-<빈 값>}').
  terraform -chdir=\"$TERRAFORM_DIR\" output 으로 상태를 확인할 것."
export STATIC_IP
ok "고정 IP $STATIC_IP"

# --- 2. SSH 호스트 키 --------------------------------------------------------
# 처음 붙을 때 서버가 내놓는 키를 그대로 믿으면(TOFU) 그 첫 접속을 가로챈 쪽이 이후의
# 비밀(.env, 앱 운영 env)을 전부 받는다. Lightsail 은 인스턴스의 SSH 호스트 키를 API 로
# 알려 주므로, AWS 자격증명으로 인증된 그 값을 known_hosts 에 먼저 적어 둔다.
# aws CLI 가 없거나 키가 아직 수집되지 않았으면(부팅 직후) 예전처럼 첫 접속의 키를 받아 적는다.
pin_host_key() {
    command -v aws >/dev/null 2>&1 || return 1
    local name region api_ip keys alg key n=0 known="$HOME/.ssh/known_hosts"
    name="$(tf_output instance_name)"
    region="$(tf_output region)"
    region="${region:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}"
    [ -n "$name" ] && [ -n "$region" ] || return 1
    # 고정 IP 가 이 state 의 인스턴스가 아닌 다른 인스턴스에 붙어 있으면(이관 중) 이 인스턴스의
    # 키를 그 IP 에 적으면 안 된다.
    # Windows 의 aws CLI 는 줄 끝에 CR 을 붙인다. 그대로 두면 아래 비교와 키 형식 검사가 늘
    # 어긋나 이 함수가 조용히 아무 일도 하지 않는다.
    api_ip="$(aws lightsail get-instance --region "$region" --instance-name "$name" \
        --query 'instance.publicIpAddress' --output text 2>/dev/null | tr -d '\r')" || return 1
    [ "$api_ip" = "$STATIC_IP" ] || return 1
    keys="$(aws lightsail get-instance-access-details --region "$region" --instance-name "$name" \
        --protocol ssh --query 'accessDetails.hostKeys[].[algorithm,publicKey]' --output text 2>/dev/null | tr -d '\r')" || return 1
    [ -n "$keys" ] && [ "$keys" != None ] || return 1
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    ssh-keygen -R "$STATIC_IP" >/dev/null 2>&1 || true
    while read -r alg key _; do
        [[ "$alg" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))$ ]] || continue
        [[ "$key" =~ ^[A-Za-z0-9+/=]+$ ]] || continue
        printf '%s %s %s\n' "$STATIC_IP" "$alg" "$key" >> "$known"
        n=$((n + 1))
    done <<<"$keys"
    [ "$n" -gt 0 ]
}

HOST_KEY_PINNED=0
if pin_host_key; then
    HOST_KEY_PINNED=1
    ok "SSH 호스트 키를 Lightsail API 값으로 고정"
fi

# --- 3. SSH 대기 -----------------------------------------------------------
say "SSH 대기 (최대 $((SSH_WAIT * 5))초)"
err="$(mktemp)"

host_key_reset_done=0
ssh_ready=0
for ((i = 1; i <= SSH_WAIT; i++)); do
    if ssh "${SSH_ARGS[@]}" -o BatchMode=yes -o ConnectTimeout=8 \
        "ubuntu@$STATIC_IP" true 2>"$err"; then
        ssh_ready=1
        break
    fi
    if grep -q "REMOTE HOST IDENTIFICATION HAS CHANGED" "$err"; then
        if [ "$HOST_KEY_PINNED" -eq 1 ]; then
            cat "$err" >&2
            die "서버가 내놓은 SSH 호스트 키가 Lightsail API 가 알려 준 키와 다르다. 접속하지 않았다.
  경로 중간에서 접속을 가로채고 있거나, 이 IP 가 다른 인스턴스에 붙어 있을 수 있다."
        fi
        # 같은 고정 IP 로 인스턴스를 다시 만들면 옛 호스트 키가 남아 접속이 막힌다. 이번 실행이
        # 인스턴스를 만든 경우(또는 사람이 --reset-host-key 로 확인한 경우)에만 옛 키를 지운다.
        # 그 밖에 키가 바뀌었다면 조용히 받아들일 일이 아니다.
        if { [ "$INSTANCE_CHANGED" -eq 1 ] || [ "$RESET_HOST_KEY" -eq 1 ]; } && [ "$host_key_reset_done" -eq 0 ]; then
            warn "known_hosts 의 옛 항목을 제거한다: $STATIC_IP"
            ssh-keygen -R "$STATIC_IP" >/dev/null 2>&1 || true
            host_key_reset_done=1
            continue
        fi
        cat "$err" >&2
        die "$STATIC_IP 의 SSH 호스트 키가 known_hosts 에 적힌 것과 다르다. 접속하지 않았다.
  서버를 다시 만들었거나 고정 IP 를 다른 인스턴스로 옮긴 것이 맞으면 --reset-host-key 를 붙여 다시 실행할 것."
    fi
    # 새 인스턴스는 부팅 뒤에야 호스트 키가 API 에 잡힌다. 기다리는 동안 몇 번 더 시도한다.
    if [ "$HOST_KEY_PINNED" -eq 0 ] && [ $((i % 6)) -eq 0 ] && pin_host_key; then
        HOST_KEY_PINNED=1
        ok "SSH 호스트 키를 Lightsail API 값으로 고정"
    fi
    printf '\r  .. %d/%d' "$i" "$SSH_WAIT"
    sleep 5
done
printf '\r'

if [ "$ssh_ready" -ne 1 ]; then
    cat "$err" >&2
    die "SSH 로 붙지 못했다. 방화벽(현재 공인 IP /32)과 인스턴스 상태를 확인할 것.
  네트워크가 바뀌었다면 terraform apply 를 다시 실행하면 /32 규칙이 갱신된다."
fi

# 첫 접속의 키를 그대로 받아 적었다면(TOFU), 비밀을 보내기 전에 API 값과 한 번 더 맞춰 본다.
if [ "$HOST_KEY_PINNED" -eq 0 ] && pin_host_key; then
    HOST_KEY_PINNED=1
    ssh "${SSH_ARGS[@]}" -o BatchMode=yes -o ConnectTimeout=8 "ubuntu@$STATIC_IP" true 2>"$err" || {
        cat "$err" >&2
        die "방금 붙은 서버의 SSH 호스트 키가 Lightsail API 가 알려 준 키와 다르다. 비밀을 보내지 않고 중단한다."
    }
    ok "SSH 호스트 키가 Lightsail API 값과 일치"
fi
[ "$HOST_KEY_PINNED" -eq 1 ] \
    || warn "SSH 호스트 키를 Lightsail API 로 확인하지 못했다 (aws CLI·권한·프로필·리전 문제, 키 미수집, 또는 이 IP 가 state 의 인스턴스가 아님). known_hosts 의 키를 신뢰한다."
ok "ubuntu@$STATIC_IP 접속 가능"

# --- 4. 스크립트 복사 ------------------------------------------------------
if [ "$HOST_ONLY" = 1 ]; then
    # 서버에 실제로 깔린 에이전트 서버 종류를 .env 에 적어 보낸다. 선언과 실제가 어긋나면
    # 감시가 없는 유닛을 지켜보며 매일 거짓 알림을 낸다.
    detected="$(ssh "${SSH_ARGS[@]}" -o BatchMode=yes "ubuntu@$STATIC_IP" \
        'if systemctl cat paseo-server.service >/dev/null 2>&1; then echo paseo; elif systemctl cat herdr-server.service >/dev/null 2>&1; then echo herdr; fi')"
    case "$detected" in
        paseo|herdr) export PROVISION_AGENT_SERVER="$detected"; ok "에이전트 서버: $detected" ;;
        *) die "서버에 paseo-server · herdr-server 유닛이 없다. --host-only 는 이미 설치된 서버용이다." ;;
    esac
fi

say "호스트 스크립트 복사"
SYNC_SHOW_NEXT_STEPS=0 bash "$UTIL_DIR/sync-host.sh"

if [ "$HOST_ONLY" = 1 ]; then
    say "호스트 기준선 적용 (입주 앱은 건드리지 않는다)"
    ssh -t "${SSH_ARGS[@]}" "ubuntu@$STATIC_IP" 'bash ~/remote-lightsail-scripts/scripts/util/apply-host-baseline.sh'
    ok "호스트 기준선 적용 완료"
    exit 0
fi

if [ "$INFRA_ONLY" = 0 ]; then
    # scp 전부터 0600으로 만들어 전송 중에도 다른 계정이 읽지 못한다.
    ssh "${SSH_ARGS[@]}" "ubuntu@$STATIC_IP" 'umask 077; : > ~/remote-lightsail-scripts/.stock-chatbot.env'
    scp "${SSH_ARGS[@]}" -q "$STOCK_CHATBOT_ENV_FILE" "ubuntu@$STATIC_IP:~/remote-lightsail-scripts/.stock-chatbot.env"
    # TTY는 최초 CLI 인증에 필요하다. 오류는 로컬에도 그대로 전달한다.
    ssh -t "${SSH_ARGS[@]}" "ubuntu@$STATIC_IP" 'bash ~/remote-lightsail-scripts/scripts/util/setup-stock-host.sh'
    export PASEO_CLI
    bash "$UTIL_DIR/register-paseo-host.sh"
    ok "Paseo + stock_chatbot 준비 완료"
    exit 0
fi

cat <<TXT

여기까지가 자동 구간이다. 다음은 서버에서 사람이 직접 실행한다:

  ssh ubuntu@$STATIC_IP
  cd ~/remote-lightsail-scripts/scripts
  ./install/01-host-base.sh
  ./install/02-agent-cli.sh
  ./install/03-private-network.sh  # 최초 실행 시 브라우저 인증 포함
  ./install/04-herdr-server.sh
  sudo -u ${AGENT_USER} -H /bin/bash -c 'cd "\$HOME" && exec codex login --device-auth'
  sudo -u ${AGENT_USER} -H /bin/bash -c 'cd "\$HOME" && exec gh auth login'
  ./install/05-repos.sh
  ./install/06-vscode-remote.sh
  ./install/09-host-hardening.sh   # sshd 전역 정책 (전 계정 키 인증 전용)
  ./install/07-monitoring.sh
  ./util/show-herdr-access.sh
  ./util/verify-host.sh
TXT
