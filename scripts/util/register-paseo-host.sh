#!/usr/bin/env bash
# 로컬에서 실행. Paseo의 OpenSSH도 provisioning과 같은 키를 쓰게 한다.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
: "${STATIC_IP:?STATIC_IP가 필요하다}"
[[ "$STATIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "잘못된 STATIC_IP"
PASEO_CLI="${PASEO_CLI:-paseo}"
alias_name="stock-chatbot-${STATIC_IP//./-}"
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
fragment="$HOME/.ssh/$alias_name.conf"
config="$HOME/.ssh/config"
# Include는 config 맨 위에 둔다. Host * 아래에 붙여 범위가 바뀌는 것을 방지한다.
include="Include ~/.ssh/$alias_name.conf"
tmp_config="$(mktemp)"
trap 'rm -f "$tmp_config"' EXIT
{
    printf 'Host %s\n  HostName %s\n  User ubuntu\n' "$alias_name" "$STATIC_IP"
    if [ -n "${SSH_KEY:-}" ]; then
        key="$SSH_KEY"
        command -v cygpath >/dev/null 2>&1 && key="$(cygpath -m "$key")"
        [[ "$key" != *'"'* && "$key" != *$'\n'* ]] || die "지원하지 않는 SSH 키 경로"
        printf '  IdentityFile "%s"\n  IdentitiesOnly yes\n' "$key"
    fi
    printf '  ServerAliveInterval 30\n  ServerAliveCountMax 3\n'
} > "$fragment"
chmod 600 "$fragment"
if ! grep -qxF "$include" "$config" 2>/dev/null; then
    printf '%s\n' "$include" > "$tmp_config"
    [ ! -f "$config" ] || cat "$config" >> "$tmp_config"
    cat "$tmp_config" > "$config"
    chmod 600 "$config"
fi
ssh -o BatchMode=yes -o ConnectTimeout=10 "$alias_name" true
local_args=()
[ -z "${PASEO_LOCAL_HOST:-}" ] || local_args=(--host "$PASEO_LOCAL_HOST")
"$PASEO_CLI" --host "ssh://$alias_name" daemon status >/dev/null
"$PASEO_CLI" "${local_args[@]}" host add "ssh://$alias_name" --label "$alias_name"
ok "Paseo 원격 호스트: $alias_name"
say "웹 확인: ssh -N -L 8788:127.0.0.1:8788 $alias_name (브라우저 http://localhost:8788)"
