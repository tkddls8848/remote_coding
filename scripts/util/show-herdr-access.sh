#!/usr/bin/env bash
# herdr 서버 상태와 관리 PC 에서 붙는 방법을 보여 준다.
#
#   실행 위치: 서버
#   ./util/show-herdr-access.sh
#
# herdr 는 포트를 열지 않는다. 접근 경로는 SSH 하나이고, 비밀번호처럼 다룰 URL·토큰도 없다
# (Orca 의 페어링 URL 과 다르다). 인증은 SSH 키가 전부다.

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need jq

say "herdr 서버"
if systemctl is-active --quiet "$HERDR_UNIT"; then
    since="$(systemctl show "$HERDR_UNIT" -p ActiveEnterTimestamp --value)"
    ok "$HERDR_UNIT 실행 중 (시작: ${since:-알 수 없음})"
else
    warn "$HERDR_UNIT 가 실행 중이 아니다: sudo systemctl status $HERDR_UNIT --no-pager"
fi
if as_agent bash -c 'command -v herdr' >/dev/null 2>&1; then
    ok "$(as_agent herdr --version 2>/dev/null | head -1) ($AGENT_USER)"
fi

# 관리 PC 가 같은 tailnet 에 있으면 공인 IP 대신 MagicDNS 이름으로 붙는다. 공인 22 는
# 관리자 IP /32 로만 열려 있어 네트워크가 바뀌면 막히지만 tailnet 경로는 그대로다.
host=""
if command -v tailscale >/dev/null 2>&1; then
    host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
fi
if [ -z "$host" ]; then
    warn "Tailscale MagicDNS 이름을 찾지 못했다 — 아래 <호스트> 에 고정 IP 를 넣는다"
    warn "  (로컬에서: terraform -chdir=terraform output -raw static_ip)."
    host="<호스트>"
fi

cat <<TXT

관리 PC 에서 붙는 방법 (둘 중 하나):

  1) 서버에 SSH 로 들어가 herdr 를 실행한다 (tmux 처럼 쓴다)
       ssh $AGENT_USER@$host
       herdr                 # 서버에 붙는다. ctrl+b q 로 떨어져도 패널은 계속 돈다

  2) 관리 PC 에 herdr 를 설치하고 원격으로 붙는다 (클립보드 이미지 붙여넣기가 된다)
       Windows : powershell -ExecutionPolicy Bypass -c "irm https://herdr.dev/install.ps1 | iex"
       ~/.ssh/config 에:
         Host agent-host
           HostName $host
           User $AGENT_USER
       herdr --remote agent-host

  서버 쪽 herdr 는 $AGENT_USER 계정 소유다. 갱신은 그 계정에서 sudo 없이 한다:
       herdr update          # 돌고 있는 서버와 패널은 그대로 둔다
  서버까지 새 버전으로 바꾸려면 작업을 정리한 뒤 sudo systemctl restart $HERDR_UNIT
  (패널 프로세스는 끝나고, 레이아웃과 통합된 Claude Code·Codex 대화는 복원된다).
TXT
