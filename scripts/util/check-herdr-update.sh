#!/usr/bin/env bash
# 설치된 herdr 버전과 GitHub Releases 의 최신 안정판을 비교한다.
# docs/stability-plan.md 8.1.
#
#   실행 위치: 서버
#   ./util/check-herdr-update.sh [--notify]
#
#     --notify   새 버전이 있으면 알림 경로($NOTIFY_BIN)로 알린다
#
# herdr 는 에이전트 계정 소유라 그 계정이 `herdr update` 로 직접 올린다. 이 스크립트는
# 알리기만 하고 아무것도 바꾸지 않는다.

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq

NOTIFY=0
[ "${1:-}" = "--notify" ] && NOTIFY=1

installed="unknown"
# `herdr --version` 은 "herdr 0.9.5" 꼴이다. 숫자만 뽑아 v 를 붙여 태그와 맞춘다.
if raw="$(as_agent herdr --version 2>/dev/null | head -1)"; then
    v="$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$raw" | head -1 || true)"
    [ -n "$v" ] && installed="v$v"
fi
[ "$installed" != unknown ] || warn "$AGENT_USER 계정에서 herdr 버전을 읽지 못했다 (./install/04-herdr-server.sh)."

fetch_latest() {
    curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' \
        https://api.github.com/repos/herdrdev/herdr/releases/latest
}
release="$(retry 3 fetch_latest)" || die "GitHub Releases API 호출이 3회 모두 실패했다."

latest="$(jq -r '.tag_name // empty' <<<"$release")"
[ -n "$latest" ] || die "최신 릴리스 태그를 읽지 못했다."
published="$(jq -r '.published_at // empty' <<<"$release")"

say "설치됨: $installed"
say "최신:   $latest${published:+ ($published)}"

if [ "$installed" = "$latest" ]; then
    ok "최신 버전이다."
    exit 0
fi

warn "새 버전이 있다: $installed → $latest"
if [ "$NOTIFY" = 1 ]; then
    # 웹훅 설정은 root 만 읽는다 — lib.sh 의 notify 가 필요하면 sudo 로 올려 부른다.
    notify info "herdr 새 버전: $installed → $latest"
fi

cat <<TXT

업그레이드 ($AGENT_USER 계정, sudo 없이):
  herdr update             # 클라이언트를 바꾸고, 돌고 있는 서버·패널은 그대로 둔다
  herdr update --handoff   # (실험적) 패널을 살린 채 서버까지 교체

서버를 새 버전으로 재시작하면 패널 프로세스가 끝난다. 레이아웃과 통합된 에이전트 대화는
복원되지만, 돌던 빌드·테스트는 다시 띄워야 한다:
  sudo systemctl restart $HERDR_UNIT

.env 에 HERDR_VERSION 을 태그로 고정해 두었다면 그 값도 $latest 로 올린다
(그래야 ./install/04-herdr-server.sh 를 다시 돌려도 이전 버전으로 되돌아가지 않는다).
TXT
exit 1
