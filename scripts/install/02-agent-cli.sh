#!/usr/bin/env bash
# 호스트 설정 2/7 — Claude Code와 Codex CLI 설치.
#
#   실행 위치: 서버 (ubuntu 계정)
#
# 두 CLI 는 root 가 아니라 에이전트 계정(AGENT_USER)의 홈에 설치한다. CLI 는
# 자기 자신을 sudo 없이 갱신하므로, 설치 경로가 root 소유면 그 계정으로는 고칠 수 없다.
#   - 예전 방식(`sudo npm i -g`)은 /usr/lib/node_modules 에 root 소유로 깔았다. 그 상태에서
#     `claude update` 는 "Insufficient permissions to install update" 로 끝난다.
#   - npm 12 는 전역 설치의 postinstall 을 기본으로 막는다. Claude Code 의 npm 패키지는
#     postinstall 로 네이티브 바이너리를 연결하므로, npm 12 에서 다시 깔면 sudo 를 써도
#     "claude native binary not installed" 가 된다.
# 그래서 Claude Code 는 npm 을 거치지 않는 공식 네이티브 설치기로, Codex 는 서비스 계정
# 소유의 npm prefix(~/.local)로 설치한다. 둘 다 ~/.local/bin 에 놓인다.
#
# 설치 뒤 갱신은 서비스 계정에서 sudo 없이 한다:
#   claude update
#   npm i -g @openai/codex@latest
# sudo 를 붙이면 root 소유 파일이 다시 생긴다. 그렇게 꼬였을 때는 이 스크립트를 다시
# 실행하면 된다 — 예전 root 설치를 지우고 소유권을 되돌린 뒤 다시 설치한다.
#
# 버전은 .env 의 CLAUDE_CODE_VERSION / CODEX_VERSION 으로 고정한다. latest 면
# 매 실행 최신을 받는다 — 재현성이 필요하면 정확한 버전을 적는다.
# 이미 그 버전이면 재설치하지 않는다 (docs/stability-plan.md 4.2).

. "$(dirname "${BASH_SOURCE[0]}")/../util/lib.sh"

need node
need npm
need jq
need curl

OWNER="$AGENT_USER"
[[ "$OWNER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "AGENT_USER 형식이 잘못되었다: $OWNER"

# 버전 값은 설치기 인자와 `npm i pkg@값` 에 그대로 들어간다. 버전처럼 생기지 않은 값(URL,
# git 주소, 옵션)은 .env 가 잘못 적혔거나 오염된 것이므로 설치 명령에 닿기 전에 멈춘다.
valid_version "$CLAUDE_CODE_VERSION" \
    || die "CLAUDE_CODE_VERSION 은 latest | stable | 1.2.3 형식이어야 한다 (현재: $CLAUDE_CODE_VERSION)."
valid_version "$CODEX_VERSION" && [ "$CODEX_VERSION" != stable ] \
    || die "CODEX_VERSION 은 latest 또는 0.172.0 같은 정확한 버전이어야 한다 (현재: $CODEX_VERSION)."
CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION#v}"
CODEX_VERSION="${CODEX_VERSION#v}"
# Codex 는 Node 위에서 돈다. 낮은 Node 에 설치하면 설치는 되고 실행에서 깨진다.
node_major="$(node -v | sed -n -E 's/^v([0-9]+)\..*/\1/p')"
[ "${node_major:-0}" -ge "$NODE_MAJOR" ] \
    || die "Node $(node -v) 는 너무 낮다 (필요: $NODE_MAJOR 이상). ./install/01-host-base.sh 를 다시 실행할 것."
# 기본값 ubuntu 는 이미 있다. 다른 계정을 쓰면 여기서 만든다 — 04-herdr-server.sh 가 그
# 계정의 CLI 에 herdr 통합을 걸어야 하므로 이 스크립트가 먼저 돈다. 비밀번호·sudo 정책은
# 04-herdr-server.sh 가 정한다.
if ! id "$OWNER" >/dev/null 2>&1; then
    say "에이전트 계정 생성: $OWNER"
    sudo useradd --create-home --shell /bin/bash "$OWNER"
fi
OWNER_GROUP="$(id -gn "$OWNER")"
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
[ -n "$OWNER_HOME" ] && [ -d "$OWNER_HOME" ] || die "'$OWNER' 의 홈 디렉터리를 찾지 못했다."
OWNER_BIN="$OWNER_HOME/.local/bin"
OWNER_PATH="$OWNER_BIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 서비스 계정으로, 그 계정의 HOME 과 PATH 로 실행한다. 이 스크립트 안의 설치 명령은
# 전부 이 함수를 거친다 — root 로 실행되는 설치가 한 줄도 없어야 한다.
as_owner() {
    if [ "$(id -un)" = "$OWNER" ]; then
        ( cd "$OWNER_HOME" && env HOME="$OWNER_HOME" PATH="$OWNER_PATH" "$@" )
    else
        as_agent env PATH="$OWNER_PATH" "$@"
    fi
}

# --- 1. 예전 root 설치 제거 --------------------------------------------------
# 시스템 prefix(/usr)의 전역 패키지는 서비스 계정이 갱신할 수 없고, PATH 에서 새 설치를
# 가릴 수 있다. root 의 npm 설정으로 경로를 구한다 (서비스 계정의 ~/.npmrc 를 타지 않게).
system_prefix="$(sudo -H npm prefix -g 2>/dev/null || true)"
[ -n "$system_prefix" ] || system_prefix=/usr
system_root="$system_prefix/lib/node_modules"

purge_system_install() {
    local pkg="$1" bin="$2" scope_dir
    case "$system_root/" in "$OWNER_HOME"/*) return 0 ;; esac
    if sudo test -e "$system_root/$pkg"; then
        say "root 소유 전역 설치 제거: $system_root/$pkg"
        sudo -H npm rm -g "$pkg" >/dev/null 2>&1 || true
        sudo rm -rf "$system_root/$pkg"
    fi
    # 중단된 npm 설치가 남긴 임시 디렉터리 (예: @anthropic-ai/.claude-code-AbCdEf).
    scope_dir="$system_root/${pkg%/*}"
    if sudo test -d "$scope_dir"; then
        sudo find "$scope_dir" -maxdepth 1 -name ".${pkg##*/}-*" -exec rm -rf {} +
        sudo rmdir "$scope_dir" 2>/dev/null || true
    fi
    # 대상이 사라진 실행 링크.
    if sudo test -L "$system_prefix/bin/$bin" && ! sudo test -e "$system_prefix/bin/$bin"; then
        sudo rm -f "$system_prefix/bin/$bin"
    fi
}
purge_system_install @anthropic-ai/claude-code claude
purge_system_install @openai/codex codex

# --- 2. 서비스 계정 홈의 소유권 복구 ------------------------------------------
# `sudo npm …`, `sudo claude update` 를 한 번이라도 실행했다면 홈 아래에 root 소유 파일이
# 남아 그 계정의 npm·CLI 가 EACCES 로 실패한다.
for path in .npm .npmrc .local .claude .claude.json .codex .cache/claude .config/claude .paseo; do
    target="$OWNER_HOME/$path"
    sudo test -e "$target" || continue
    if [ -n "$(sudo find "$target" ! -user "$OWNER" -print -quit 2>/dev/null)" ]; then
        say "소유권 복구: $target"
        sudo chown -hR "$OWNER:$OWNER_GROUP" "$target"
    fi
done
as_owner mkdir -p "$OWNER_BIN"

# --- 3. Claude Code: 네이티브 설치기 ------------------------------------------
claude_version() {
    as_owner "$OWNER_BIN/claude" --version 2>/dev/null | awk 'NR == 1 { print $1 }'
}

install_claude() {
    local want="$1" have script
    have="$(claude_version || true)"
    if [ -n "$have" ] && [ "$want" != latest ] && [ "$want" != stable ] && [ "$have" = "$want" ]; then
        ok "Claude Code $have 이미 설치됨"
        return 0
    fi

    say "설치: Claude Code $want${have:+ (현재 $have)}"
    # 설치기를 파이프로 바로 실행하지 않는다 — 내려받다 끊긴 스크립트가 중간까지만
    # 실행되는 일을 막고, 내려받기만 따로 재시도한다 (docs/stability-plan.md 4.1).
    script="$(mktemp)"
    chmod 644 "$script"
    fetch_installer() { curl -fsSL --retry 3 -o "$script" https://claude.ai/install.sh; }
    retry 3 fetch_installer || { rm -f "$script"; die "Claude Code 설치기를 내려받지 못했다."; }
    run_installer() { as_owner bash "$script" "$want" >/dev/null; }
    retry 3 run_installer || { rm -f "$script"; die "Claude Code $want 설치가 3회 모두 실패했다."; }
    rm -f "$script"

    have="$(claude_version || true)"
    [ -n "$have" ] || die "Claude Code 를 설치했지만 '$OWNER_BIN/claude --version' 이 실패한다."
    ok "Claude Code $have"
}

# --- 4. Codex: 서비스 계정 소유의 npm prefix ----------------------------------
# prefix 를 ~/.npmrc 에 적어 두므로, 이후 그 계정의 `npm i -g …` 는 sudo 없이 ~/.local 에
# 설치된다. Codex 가 안내하는 갱신 명령이 그대로 동작한다.
codex_version() {
    as_owner npm ls -g --depth 0 --json 2>/dev/null \
        | jq -r '.dependencies["@openai/codex"].version // empty' 2>/dev/null
}

install_codex() {
    local want="$1" have
    as_owner npm config set prefix "$OWNER_HOME/.local" --location=user
    have="$(codex_version || true)"
    if [ -n "$have" ] && [ "$want" != latest ] && [ "$have" = "$want" ]; then
        ok "@openai/codex@$have 이미 설치됨"
        return 0
    fi

    say "설치: @openai/codex@$want${have:+ (현재 $have)}"
    # npm registry 도 일시 장애가 있다. --fetch-retries 는 npm 자체 재시도이고,
    # retry 는 그 바깥에서 한 번 더 감싼다 (docs/stability-plan.md 4.1).
    run_npm() { as_owner npm i -g --no-fund --no-audit --fetch-retries 5 "@openai/codex@$want" >/dev/null; }
    retry 3 run_npm || die "@openai/codex@$want 설치가 3회 모두 실패했다."
    as_owner "$OWNER_BIN/codex" --version >/dev/null 2>&1 \
        || die "Codex 를 설치했지만 '$OWNER_BIN/codex --version' 이 실패한다."
    ok "@openai/codex@$(codex_version)"
}

install_claude "$CLAUDE_CODE_VERSION"
install_codex "$CODEX_VERSION"

# --- 5. 어디서 실행해도 찾게 한다 ---------------------------------------------
# sudo 의 secure_path 에는 ~/.local/bin 이 없다. /usr/local/bin 의 링크는 서비스 계정
# 소유의 실행 파일을 가리키기만 하므로 갱신은 여전히 그 계정이 한다.
for bin in claude codex; do
    sudo ln -sfn "$OWNER_BIN/$bin" "/usr/local/bin/$bin"
done

# 로그인 셸은 Ubuntu 기본 ~/.profile 이 ~/.local/bin 을 PATH 에 넣는다. 로그인 셸이 아닌
# 터미널과 `ssh host 명령` 은 ~/.bashrc 만 읽으므로 거기에도 넣는다. Ubuntu 의 ~/.bashrc 는
# 비대화형이면 앞부분에서 돌아가므로 블록을 맨 위에 둔다. (herdr 패널의 PATH 는
# 04-herdr-server.sh 가 유닛에 적는다.)
bashrc="$OWNER_HOME/.bashrc"
marker='# >>> remote_coding: agent CLI PATH >>>'
if ! as_owner grep -qsF "$marker" "$bashrc"; then
    say "PATH 등록: $bashrc"
    block="$(mktemp)"
    chmod 644 "$block"
    cat > "$block" <<'RC'
# >>> remote_coding: agent CLI PATH >>>
# Claude Code 와 Codex 는 이 계정의 ~/.local/bin 에 있다 (install/02-agent-cli.sh).
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac
# <<< remote_coding: agent CLI PATH <<<

RC
    as_owner bash -c 'touch "$2" && cat "$1" "$2" > "$2.new" && cat "$2.new" > "$2" && rm -f "$2.new"' bash "$block" "$bashrc"
    rm -f "$block"
fi

# --- 6. 설치 상태 확인 --------------------------------------------------------
# 이름으로 찾은 실행 파일이 실제로 뜨고, 서비스 계정 소유인지 본다. 소유자가 다르면
# 다음 자체 갱신에서 같은 장애가 되풀이된다.
for bin in claude codex; do
    as_agent "$bin" --version >/dev/null 2>&1 \
        || die "'$OWNER' 계정에서 '$bin --version' 이 실패한다."
    resolved="$(as_agent bash -c 'readlink -f "$(command -v "$1")"' bash "$bin")"
    owner="$(sudo stat -c %U "$resolved")"
    [ "$owner" = "$OWNER" ] || die "$bin 의 실제 파일($resolved)이 $owner 소유다. '$OWNER' 소유여야 한다."
    ok "$bin → $resolved ($owner 소유)"
done

# 실행 파일 소유권만으로는 업데이트 가능 여부를 알 수 없다. npm 캐시와
# 바이너리를 교체할 상위 디렉터리도 실제 ubuntu 쓰기로 검사한다.
as_owner npm config set cache "$OWNER_HOME/.npm" --location=user
as_owner mkdir -p "$OWNER_HOME/.npm"
for path in "$OWNER_BIN" "$OWNER_HOME/.local/lib/node_modules" "$OWNER_HOME/.npm"; do
    as_owner bash -c 'probe=$(mktemp "$1/.write-check.XXXXXX") && rm -f "$probe"' bash "$path" \
        || die "업데이트 경로에 쓰기 권한이 없다: $path"
done
[ "$(as_owner npm prefix -g)" = "$OWNER_HOME/.local" ] || die "npm 전역 경로가 ubuntu 홈이 아니다."

if [ "$CLAUDE_CODE_VERSION" = latest ] || [ "$CODEX_VERSION" = latest ]; then
    warn "버전이 latest 다. 배포를 재현 가능하게 하려면 .env 에 정확한 버전을 적는다:"
    warn "  npm view @openai/codex version"
elif [ "$CLAUDE_CODE_VERSION" != stable ]; then
    warn "Claude Code 는 설치 뒤 스스로 최신으로 올라간다. $CLAUDE_CODE_VERSION 에 묶어 두려면"
    warn "  $OWNER_HOME/.claude/settings.json 의 env 에 DISABLE_AUTOUPDATER=1 을 둔다."
fi

cat <<TXT

두 CLI 는 '$OWNER' 계정 소유다 ($OWNER_BIN). 갱신은 그 계정에서 sudo 없이 한다:
  claude update
  npm i -g @openai/codex@latest
sudo 를 붙여 실행하지 않는다. 꼬였으면 이 스크립트를 다시 실행한다.

로그인은 '$OWNER' 계정으로 한다 (04-herdr-server.sh 뒤). 다른 계정으로 로그인하면
herdr 패널 안의 에이전트가 그 자격증명을 볼 수 없다.

다음: ./install/03-private-network.sh
TXT
