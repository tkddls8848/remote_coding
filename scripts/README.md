# scripts/

기본 `util/provision-host.sh`는 **Paseo + stock_chatbot 전체 설치**를 실행한다.
[준비·실행·권한 복구·운영 점검](../docs/paseo-stock-chatbot.md)을 먼저 읽는다.
아래는 `--infra-only` 이후의 기존 herdr 수동 설치 경로다.

Lightsail 호스트를 SSH 전용 herdr 서버(코딩 에이전트용 터미널 멀티플렉서)로 만드는 멱등형
설치 스크립트 모음이다.

## 실행 순서

```bash
./install/01-host-base.sh
./install/02-agent-cli.sh
./install/03-private-network.sh  # 최초 실행 시 브라우저 인증 포함
./install/04-herdr-server.sh     # Orca 가 아직 돌고 있으면 먼저 ./util/retire-orca.sh

sudo -u ubuntu -H /bin/bash -c 'cd "$HOME" && exec codex login --device-auth'
sudo -u ubuntu -H /bin/bash -c 'cd "$HOME" && exec gh auth login'

./install/05-repos.sh
./install/06-vscode-remote.sh
./install/09-host-hardening.sh   # 06 뒤 — 공개키가 등록된 다음에 비밀번호 로그인을 끈다
./install/07-monitoring.sh
./util/verify-host.sh
./util/show-herdr-access.sh
```

- `01-host-base.sh`: OS 계약 검사(Ubuntu 24.04 이상), 타임존(`HOST_TIMEZONE`, 기본 UTC),
  Node.js(`NODE_MAJOR`, 기본 22 — NodeSource 서명 키와 저장소를 직접 등록하며 내려받은 설치
  스크립트를 root 로 실행하지 않는다), 빌드 도구, 4GB swap, 보안 패치 자동 적용과 재부팅 정책
  (`AUTO_REBOOT_TIME`), 패키지 갱신이 에이전트 서버를 재시작하지 않게 하는 needrestart 예외.
  apt 는 dpkg 잠금을 기다린다(첫 부팅 직후 unattended-upgrades 와 겹쳐도 실패하지 않는다).
  Orca 시절의 Xvfb·AppImage 의존성은 더 설치하지 않는다(이미 깔린 호스트에서 지우지도 않는다)
- `02-agent-cli.sh`: Codex CLI와 Claude Code를 에이전트 계정(`AGENT_USER`) 소유로 설치 (`~/.local/bin`, `/usr/local/bin`에는 링크만).
  Claude Code는 공식 네이티브 설치기, Codex는 그 계정의 npm prefix(`~/.local`)를 쓴다. 갱신은 그 계정에서 **sudo 없이**
  `claude update` · `npm i -g @openai/codex@latest`로 한다. `sudo npm i -g`나 `sudo claude update`로 root 소유 파일이 생겨
  CLI가 깨졌으면(`claude native binary not installed`, `Insufficient permissions to install update`) 이 스크립트를 다시
  실행한다 — 예전 root 설치를 지우고 홈의 소유권을 되돌린 뒤 다시 설치한다
- `03-private-network.sh`: Tailscale 공식 APT 저장소, 안정적인 MagicDNS 이름, 최초 브라우저 인증
- `04-herdr-server.sh`: 에이전트 계정 `ubuntu`의 비밀번호 정책(기본: 잠금. 16자 미만 값은 쓰지
  않는다)과 sudo 설정(`AGENT_SUDO`, sudo I/O 로깅과 보존 기간 `SUDO_IO_LOG_RETENTION_DAYS`),
  호스트 방화벽(SSH만), herdr 바이너리를 에이전트 계정 소유로
  `~/.local/bin/herdr`에 설치(GitHub 릴리스 자산 digest 대조, `HERDR_VERSION`), 에이전트 통합
  (`HERDR_INTEGRATIONS`), `herdr-server.service`(메모리 상한 `HERDR_MEMORY_*`,
  `OOMPolicy=continue`, `OnFailure` 알림). 이미 돌고 있는 서버는 재시작하지 않는다 — 패널 안의
  프로세스가 끝나기 때문이다. `orca-serve.service`가 실행 중이면 설치를 거부한다.
- `05-repos.sh`: `/home/ubuntu/workspace`에 에이전트 계정으로 저장소 클론.
  **여기 등록되는 저장소가 이 호스트의 신뢰경계다** — 에이전트는 그 코드의 README·설정·빌드
  스크립트를 읽고 명령을 실행하며, 의존성 설치 한 번이 곧 임의 코드 실행이다. 그래서 실제
  작업 대상만 `REPOS`에 공백으로 나열해야 한다(`REPOS="gong-go homepage"`). 비어 있으면 멈춘다.
  `REPOS=all`을 직접 적으면 `GITHUB_OWNER`의 저장소를 `gh`로 열거하되 **포크와 보관됨은 기본으로 뺀다**
  (`REPOS_INCLUDE_FORKS=1` / `REPOS_INCLUDE_ARCHIVED=1`로 다시 넣을 수 있다). 포크는 제3자가
  쓴 코드다. 토큰에 `repo` 스코프가 필요하며 없으면 중단한다. 몇 개만 빼려면 `REPOS_EXCLUDE`를
  쓴다. 이미 클론된 저장소는 다시 클론하지 않고 `git fetch`만 한다. herdr 에는 저장소 등록
  단계가 없다 — 패널에서 그 디렉터리로 `cd` 하면 된다.
- `06-vscode-remote.sh`: `ubuntu`의 기존 SSH 키 유지, 키 인증 설정
  (`/etc/ssh/sshd_config.d/60-agent-vscode.conf`, 옛 `60-orca-vscode.conf`는 지운다), inotify 한도 설정,
  관리 PC용 `Host agent-host` 항목 출력. 별도 에이전트 계정은 전용 키(`AGENT_SSH_PUBLIC_KEY`) 또는
  `AGENT_SSH_REUSE_ADMIN_KEY=1`이 필요하다.
- `09-host-hardening.sh`: sshd 전역 정책(`/etc/ssh/sshd_config.d/01-agent-host-hardening.conf` —
  전 계정 공개키 전용, root 로그인 금지)과 네트워크 sysctl. 공개키로 들어올 길이 있는지 먼저
  확인하고, `sshd -t`와 계정별 실효값 검사를 통과한 뒤에만 reload 하며 실패하면 되돌린다.
  06 이 에이전트 계정 하나에만 걸던 "키 인증 전용"을 호스트 전체로 넓힌다.
- `07-monitoring.sh`: 장애 알림(systemd `OnFailure` + 5분 주기 `herdr-watch`), 디스크·스왑·OOM·
  **재부팅 대기** 감시(`agent-host-resource-watch`), `auditd` 규칙(키 `agent_privesc` ·
  `agent_access` · `agent_identity` · `agent_units` · `agent_persist` · `agent_supply`),
  SSH 로그인 알림(로그인을 붙잡지 않게 뒤에서 보낸다), 토큰 유효성 주간 점검(`agent-host-token-check`), herdr 새 버전
  주간 확인(`herdr-update-check`), `verify-host.sh` 일일 실행(`agent-host-verify`). 알림은
  `/usr/local/sbin/agent-host-notify`를 거쳐 `ALERT_WEBHOOK`으로 나가고 비어 있으면
  `/var/log/agent-host-alert.log`에만 남는다.

비밀은 저장소 최상위 `.env` 하나에 둔다(`.env.example`). 나머지 설정의 기본값은 `util/lib.sh`에 있고,
바꿀 때만 같은 이름으로 `.env`에 적어 덮어쓴다. Orca 시절 `ORCA_*` 이름도 새 이름이 비어 있으면
읽히지만(대응표는 `util/lib.sh`와 최상위 README), 새로 적을 때는 `AGENT_*` · `SUDO_IO_*` ·
`HERDR_*`를 쓴다.
`sync-host.sh`는 서버 배포 디렉터리 최상위에 `.env`(0600)를 새 이름으로만 생성하고 `scripts/`에
실행 스크립트를 복사한다. `/etc/agent-host`의 알림 설정은 설치 스크립트가 자동 생성하므로 직접
관리하지 않는다. 비밀값은 커밋하지 않는다.

`AGENT_SSH_PUBLIC_KEY`에 파일 경로를 적으면 `sync-host.sh`가 내용으로 풀어 보낸다(서버는
관리 PC의 파일을 볼 수 없다).

`HOST_TIMEZONE`은 입주 앱과의 계약 값이다. 입주 앱의 `cron.d`는 타임존을 선언할 수 없어
호스트 설정을 그대로 따르고, Lightsail 자동 스냅샷 시각은 UTC 정시다. 두 시각을 같은
기준으로 읽기 위해 UTC로 고정하며, 바꾸면 입주 앱 저장소의 백업 시각도 함께 옮긴다.
`verify-host.sh`가 이 값을 확인한다.

`TAILSCALE_HOSTNAME`을 비우면 `sync-host.sh`가 Terraform의 `instance_name`을 사용한다.
최초 설치부터 같은 MagicDNS 이름을 유지하려면 특별한 이유가 없는 한 비워 둔다.

## 유틸리티

`util/provision-host.sh`는 Terraform apply, SSH 대기, 스크립트 동기화를 수행한다. 실제 계정
로그인은 사람의 브라우저 승인이 필요하므로 서버에서 마무리한다.

| 스크립트 | 실행 위치 | 하는 일 |
|---|---|---|
| `provision-host.sh` | 로컬 | Terraform plan → (지우는 plan이면 중단, `--allow-destroy`) → apply → SSH 호스트 키 확인 → 스크립트 복사 |
| `sync-host.sh` | 로컬 | `install/`·`util/`·`.env`(0600)를 서버로 복사. 새 디렉터리에 올린 뒤 한 번에 바꿔 끼운다 |
| `update-admin-ip.sh` | 로컬 | 현재 공인 IP 감지 → `terraform.tfvars` 의 `my_ip` 갱신 → `apply` |
| `verify-host.sh` | 서버 | herdr 서비스·사설망·CLI·보안 통제·드리프트 전체 점검 (`orca-serve`가 돌면 실패) |
| `verify-security.sh` | 서버 | 서버 종류와 무관한 보안 기준선 — sshd 전역 정책, 노출된 리스너, Funnel, 비밀 파일 권한, 패치·재부팅 대기, 감사, 드리프트. `verify-host.sh`·`verify-stock-host.sh`가 끝에서 부른다 |
| `backup-host.sh` | 서버 | herdr 세션 상태·설정(+ 남아 있는 Orca 프로필) 아카이브 → (선택) S3 업로드 |
| `check-herdr-update.sh` | 서버 | 설치된 herdr 버전과 최신 릴리스 비교 (알리기만 한다) |
| `show-herdr-access.sh` | 서버 | herdr 서버 상태와 관리 PC에서 붙는 방법 |
| `retire-orca.sh` | 서버 | Orca 서비스·감시 유닛을 내린다 (데이터는 남긴다). 인자 없으면 계획만, `--yes`로 실행 |

`backup-host.sh` 는 기본적으로 **자격증명을 담지 않는다**. `/home/ubuntu/.codex` 와 gh 토큰을
S3 로 복사하면 자격증명의 사본이 하나 더 생기고 그 버킷이 새로운 침해 대상이 된다.
담으려면 `BACKUP_INCLUDE_CREDENTIALS=1` 과 함께 `BACKUP_KMS_KEY_ID`(SSE-KMS)·버킷 정책
(PutObject 만 허용)·Object Lock 을 같이 건다. 대안은 백업하지 않고 재발급하는 것이다 —
`codex login` 과 `gh auth login` 은 몇 분이면 끝난다.

```powershell
& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh
```

## 접속

herdr 는 포트를 열지 않는다. 웹 UI도, 비밀번호처럼 다룰 페어링 URL도 없고 접근 경로는 SSH 하나,
인증은 SSH 키가 전부다. `util/show-herdr-access.sh`가 서버 상태와 함께 아래 안내를 출력한다
(로컬에서는 `terraform -chdir=terraform output -raw herdr_access_command`가 이 스크립트를 SSH로
실행하는 명령을 출력한다).

- 서버에 SSH로 들어가 `herdr`를 실행한다: `ssh ubuntu@<호스트>` → `herdr`. `ctrl+b q`로 떨어져도
  패널은 계속 돈다.
- 관리 PC(Windows)에 herdr를 설치하고(`irm https://herdr.dev/install.ps1 | iex`) `~/.ssh/config`의
  `Host agent-host` 항목으로 `herdr --remote agent-host`. 클립보드 이미지 붙여넣기가 된다.

`<호스트>`는 Tailscale MagicDNS 이름이다. tailnet 밖에서는 고정 IP를 쓰며, 공인 22는 관리자 IP
`/32`로만 열려 있다.

서버 쪽 herdr 는 에이전트 계정 소유라 그 계정에서 sudo 없이 `herdr update`로 갱신한다(돌고 있는
서버와 패널은 그대로). 서버까지 바꾸려면 작업을 정리한 뒤 `sudo systemctl restart herdr-server` —
패널 프로세스는 끝나고 레이아웃과 통합된 Claude Code·Codex 대화는 복원된다.

## Orca 에서 옮기기

현재 운영 호스트는 Paseo 라 해당하지 않는다(2026-11-27 전환). 참고용으로 남긴다.

Orca 로 떠 있는 서버는 `backup-host.sh` → `retire-orca.sh`(계획) → `retire-orca.sh --yes` →
`02` → `04` → `06` → `07` → `verify-host.sh` 순서로 옮긴다. 전체 절차와 주의점은 최상위
[README.md](../README.md#orca--herdr-전환)에 있다.

새 서버 이관 기록은 [server-migration.md](../docs/server-migration.md)에 있다.
