# remote_coding

기존 서버 보존과 새 서버 전환 절차는 [서버 이관 문서](docs/server-migration.md)를 따른다.

AWS Lightsail에 [herdr](https://github.com/herdrdev/herdr)(코딩 에이전트용 터미널
멀티플렉서) 서버를 24시간 실행하고, 관리 PC에서 **SSH**로 붙어 코딩 에이전트(Claude Code,
Codex)의 패널·셸을 제어하는 개인용 원격 개발 시스템이다. 연결이 끊겨도 패널은 서버에서
계속 돈다.

```text
관리 PC 터미널 ─ ssh + herdr ──┐
관리 PC herdr --remote ────────┤ Tailscale 사설망 (또는 공인 IP /32 의 22)
관리 PC VS Code Remote-SSH ────┘
                               └──> Lightsail (Ubuntu 24.04, 4GB+) — ubuntu 계정
                                      ├─ herdr-server.service (패널: Claude Code / Codex / 셸)
                                      ├─ /home/ubuntu/workspace/*
                                      └─ (입주 앱: 자기 저장소가 소유)
```

기본 공인 방화벽은 SSH 22만 현재 관리자 IP `/32`로 연다. herdr 는 포트를 열지 않는다 — 웹
UI도, 페어링 URL도 없고 접근 경로는 SSH 하나, 인증은 SSH 키가 전부다. 평소에는 같은
Tailscale tailnet의 MagicDNS 이름으로 붙는다(관리 PC의 공인 IP가 바뀌어도 막히지 않는다).

herdr 서버와 에이전트는 Lightsail 기본 계정 `ubuntu`(에이전트 계정, `AGENT_USER`)로 실행한다.
`ubuntu`에는 sudo 권한(`NOPASSWD:ALL`)과 로컬 비밀번호 `ubuntu`를 설정한다. SSH는 기존
Lightsail 공개키를 사용한다.

**이 호스트는 인프라 비용 때문에 다른 프로젝트와 공유한다.** 입주 앱의 설치·유닛·점검·운영
문서는 **그 앱의 저장소가 소유한다.** 이 저장소는 인스턴스·고정 IP·공인 방화벽·스냅샷·herdr·
Tailscale·OS 계정까지만 책임진다. 현재 입주 앱은 `stock_chatbot` 하나이며 그 운영 기준은
해당 저장소의 `infra/`에 있다.

**AWS 자원을 만드는 Terraform은 이 저장소 하나뿐이다.** 입주 앱 저장소는 같은 자원을
선언하지 않고(Lightsail 공개 포트 API는 규칙 전체를 교체하므로 나중에 apply한 쪽이 상대의
규칙을 지운다), 대신 호스트가 제공하는 계약 값 — 리전·AZ·자동 스냅샷 시각·공개 웹 여부·
호스트 타임존(UTC) — 을 읽어 자기 유닛과 cron을 맞춘다. 표와 읽는 법은
[`terraform/README.md`](terraform/README.md)의 "입주 앱과의 계약"에 있다.

> 이 호스트는 2026-11-17 까지 Orca(브라우저 기반 에이전트 서버, `orca-serve.service`)를
> 돌렸다. 이미 Orca 로 떠 있는 서버를 옮기는 절차는 [Orca → herdr 전환](#orca--herdr-전환)에 있다.

## 빠른 시작

Windows PowerShell에서 설정 예시를 복사한 뒤 값을 확인한다.

비밀은 저장소 최상위 `.env` 하나에 둔다. 나머지 설정은 코드의 기본값을 쓴다([설정](#설정)).
`.env.example`은 템플릿이며 실제 값은 커밋하지 않는다.

```powershell
Copy-Item .\terraform\terraform.tfvars.example .\terraform\terraform.tfvars
Copy-Item .\.env.example .\.env

& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh
```

그 다음 출력된 SSH 주소로 접속해 실행한다.

```bash
cd ~/remote-lightsail-scripts/scripts
./install/01-host-base.sh
./install/02-agent-cli.sh
./install/03-private-network.sh  # 최초 실행 시 인증 URL을 출력하고 완료될 때까지 대기

# Tailscale 인증이 완료되면
./install/04-herdr-server.sh

# 자격증명은 반드시 에이전트 계정에 등록한다. headless 서버는 device code를 쓴다.
sudo -u ubuntu -H /bin/bash -c 'cd "$HOME" && exec codex login --device-auth'
sudo -u ubuntu -H /bin/bash -c 'cd "$HOME" && exec gh auth login'

# 작업 대상 저장소를 /home/ubuntu/workspace 로 가져온다 (포크·보관은 기본 제외)
./install/05-repos.sh
./install/06-vscode-remote.sh

# 장애 알림, 자원 감시, 보안 이벤트 감사
./install/07-monitoring.sh

./util/verify-host.sh
./util/show-herdr-access.sh
```

마지막 명령이 herdr 서버 상태와 관리 PC에서 붙는 방법을 출력한다([접속](#접속)).

`sync-host.sh`는 Terraform의 `instance_name`을 `TAILSCALE_HOSTNAME`으로 전달한다.
`03-private-network.sh`는 최초 인증 때부터 이 이름을 적용하고 제어면 반영을 기다린 뒤 종료하므로,
SSH 접속에 쓰는 MagicDNS 이름이 임시 EC2 호스트명(`ip-172-...`)으로 굳지 않는다.

## 접속

`./util/show-herdr-access.sh`(서버)가 아래 안내를 보여 준다. 로컬에서는
`terraform -chdir=terraform output -raw herdr_access_command`가 그 스크립트를 SSH로 실행하는 명령을 출력한다.
`<호스트>`는 Tailscale MagicDNS 이름(`<호스트>.<tailnet>.ts.net`)이고, tailnet 밖에서는 고정 IP다
(공인 22는 관리자 IP `/32`로만 열려 있다).

1. 서버에 SSH로 들어가 `herdr`를 실행한다 (tmux처럼 쓴다).

   ```bash
   ssh ubuntu@<호스트>
   herdr          # 서버에 붙는다. ctrl+b q 로 떨어져도 패널은 계속 돈다
   ```

2. 관리 PC(Windows)에 herdr를 설치하고 원격으로 붙는다. 클립보드 이미지 붙여넣기가 된다.

   ```powershell
   powershell -ExecutionPolicy Bypass -c "irm https://herdr.dev/install.ps1 | iex"
   ```

   `~/.ssh/config`에 `Host agent-host`(아래 [VS Code Remote-SSH](#vs-code-remote-ssh)의 항목과
   같다)를 두고 `herdr --remote agent-host`로 붙는다.

herdr 서버는 `herdr-server.service`로 부팅과 함께 뜬다. 서버가 재시작되면(재부팅 포함) 패널
레이아웃이 복원되고, `herdr integration install claude|codex`(`HERDR_INTEGRATIONS`)로 설치한
통합이 Claude Code·Codex 대화를 이어 준다. 패널 안에서 돌던 빌드·테스트는 다시 띄워야 한다.

## 에이전트 계정

코드 기본값은 `AGENT_USER=ubuntu`, `AGENT_SUDO=nopasswd`이다. 로컬 비밀번호는
`.env`의 `AGENT_USER_PASSWORD`(템플릿 값 `ubuntu`)로 정한다.

변수 이름은 Orca 시절 `ORCA_*`에서 바뀌었다. 옛 이름으로 적힌 `.env`도 새 이름이 비어 있으면
그대로 읽히지만, 새로 적을 때는 새 이름을 쓴다.

| 옛 이름 | 새 이름 |
|---|---|
| `ORCA_SERVICE_USER` · `ORCA_SERVICE_PASSWORD` · `ORCA_SERVICE_PASSWORD_MIN_LEN` | `AGENT_USER` · `AGENT_USER_PASSWORD` · `AGENT_USER_PASSWORD_MIN_LEN` |
| `ORCA_SERVICE_SUDO` · `ORCA_SUDO_WHITELIST` | `AGENT_SUDO` · `AGENT_SUDO_WHITELIST` (옛 화이트리스트는 이어받지 않는다) |
| `ORCA_SUDO_LOG` · `ORCA_SUDO_LOG_DIR` | `SUDO_IO_LOG` · `SUDO_IO_LOG_DIR` |
| `ORCA_MEMORY_HIGH` · `ORCA_MEMORY_MAX` · `ORCA_MEMORY_SWAP_MAX` | `HERDR_MEMORY_HIGH` · `HERDR_MEMORY_MAX` · `HERDR_MEMORY_SWAP_MAX` |
| `ORCA_SSH_PUBLIC_KEY` · `ORCA_SSH_REUSE_ADMIN_KEY` | `AGENT_SSH_PUBLIC_KEY` · `AGENT_SSH_REUSE_ADMIN_KEY` |
| `ORCA_VERSION` · `ORCA_SHA256` · `ORCA_REQUIRE_CHECKSUM` | `HERDR_VERSION` · `HERDR_SHA256` · `HERDR_REQUIRE_CHECKSUM` (값은 옮기지 않는다) |
| `ORCA_PORT` · `ORCA_PAIRING_ADDRESS` · `ORCA_MIN_BYTES` | 없음 (herdr 는 포트·페어링이 없다) |

기존 `/home/orca`의 프로필과 인증은 기본 설치가 자동으로 옮기지 않는다.
새 서버의 `ubuntu`에서 CLI 인증과 herdr 접속을 확인한다.

## VS Code Remote-SSH

`06-vscode-remote.sh`는 `ubuntu`의 기존 `authorized_keys`를 유지하고 SSH 키 인증을
설정한다(`/etc/ssh/sshd_config.d/60-agent-vscode.conf`). `AGENT_SSH_PUBLIC_KEY`로 키를 추가할
수도 있다. `verify-host.sh`는 herdr 서버의 실행 계정과 자동 시작 여부를 확인한다.

```sshconfig
Host agent-host
    HostName <호스트>.<tailnet>.ts.net
    User ubuntu
    IdentityFile ~/.ssh/orca-lightsail-tokyo
    ServerAliveInterval 30
    ServerAliveCountMax 6
```

VS Code에서 `agent-host`에 접속하고 `/home/ubuntu/workspace`를 연다. 관리 키 파일 이름
(`orca-lightsail-tokyo`)은 Orca 시절 그대로다.

## 구성

| 위치 | 역할 |
|---|---|
| [`terraform/`](terraform/) | 4GB Lightsail, 고정 IP, 키페어, 자동 스냅샷, 공인 방화벽 |
| [`scripts/install/`](scripts/install/) | 호스트, Tailscale, 에이전트 CLI, herdr systemd, 저장소 설치, 감시·감사 |
| [`scripts/util/`](scripts/util/) | 생성·동기화·접속 안내·검증·백업·업데이트 확인·Orca 퇴역 |
| [`docs/lightsail-plan.md`](docs/lightsail-plan.md) | 상세 구축, 운영, 백업, 복구 절차 (Orca 시절 설계 기록 포함) |
| [`docs/stability-plan.md`](docs/stability-plan.md) | 안정성·보안 갭 분석과 개선 계획 (Orca 시절 설계 기록 포함) |
| [`gpu-art/`](gpu-art/) | 그림 생성 전용 GPU 서버 — RunPod(작업할 때만 켜기, 기본, 꺼 두면 0원) 또는 EC2. ComfyUI 는 SSH 터널(RunPod) · Tailscale(EC2)로만, 30분 놀면 스스로 꺼짐 |

기본 `medium_3_0`은 herdr와 에이전트 하나, 입주 앱을 위한 시작점이다. 병렬 에이전트나 큰
빌드를 자주 쓰면 `large_3_0`(8GB) 이상을 권장한다.

## 설정

최상위 `.env`에는 비밀만 둔다: `AGENT_USER_PASSWORD`, `ALERT_WEBHOOK`, `RUNPOD_API_KEY`.
EC2 그림 서버를 쓸 때만 `GPU_TS_AUTHKEY`(선택, [`gpu-art/README.md`](gpu-art/README.md))를 더한다. 나머지는 코드의 기본값을 쓴다. 바꿀 때만 같은 이름으로 `.env`에 한 줄
추가해 덮어쓴다.

### 버전

| 대상 | 기본값 | 기본값 위치 |
|---|---|---|
| herdr | `latest` (설치 시 최신 안정판, 에이전트 계정의 `~/.local/bin/herdr`) | `scripts/util/lib.sh` `HERDR_VERSION` |
| Claude Code · Codex CLI | `latest` | `scripts/util/lib.sh` `CLAUDE_CODE_VERSION` · `CODEX_VERSION` |
| ComfyUI · GGUF 노드 · gguf · PyTorch | [`gpu-art/README.md`](gpu-art/README.md) "판 고정" | `gpu-art/scripts/lib.sh`, `gpu-art/runpod/gpu.py` |

### 자주 덮어쓰는 값

| 변수 | 기본값 | 뜻 |
|---|---|---|
| `REPOS` | `all` | 클론할 저장소(공백 구분). [신뢰경계](#신뢰경계)다 |
| `GITHUB_OWNER` | `tkddls8848` | 클론할 저장소의 소유자 |
| `AGENT_SUDO` | `nopasswd` | `nopasswd` · `whitelist` · `password` · `off` |
| `HERDR_MEMORY_HIGH` · `HERDR_MEMORY_MAX` · `HERDR_MEMORY_SWAP_MAX` | `2600M` · `2800M` · `512M` | `herdr-server` 메모리·스왑 상한 (4GB 호스트 기준, Orca 때 값을 잇는다) |
| `HERDR_INTEGRATIONS` | `claude codex` | 서버 재시작 뒤 대화를 이어 줄 에이전트 통합. 비우면 설치하지 않는다 |
| `AGENT_SSH_PUBLIC_KEY` | 없음 | VS Code용 추가 공개키 (파일 경로 또는 원문) |
| `BACKUP_S3_URI` · `BACKUP_KMS_KEY_ID` | 없음 | 백업 업로드 대상 · SSE-KMS 키 |
| `TERRAFORM_DIR` | `terraform` | 서버 이관 시 `terraform/migration` |

전체 목록과 설명은 `scripts/util/lib.sh`(호스트)와 `gpu-art/scripts/lib.sh` ·
`gpu-art/runpod/gpu.py`(그림 서버)에 있다.

## 일상 운영

```bash
sudo systemctl status herdr-server --no-pager
sudo journalctl -u herdr-server -f
./util/show-herdr-access.sh
free -h

systemctl list-timers 'agent-host-*' 'herdr-*' --no-pager   # 감시 타이머
tail -20 /var/log/agent-host-alert.log                      # 알림 내역
sudo sudoreplay -l                                          # root 로 실행한 내역
./util/check-herdr-update.sh                                # 새 버전 확인
./util/backup-host.sh                                       # 세션 상태·설정 백업
```

`07-monitoring.sh`가 설치하는 감시 계층이 다음을 본다 — `herdr-server` 다운(5분,
`herdr-watch`), 디스크·스왑·OOM(1시간, `agent-host-resource-watch`), 자격증명 유효성(주 1회,
`agent-host-token-check`), herdr 새 버전(주 1회, `herdr-update-check`), `verify-host.sh` 전체
점검(일 1회, `agent-host-verify`). 알림은 `ALERT_WEBHOOK`으로 나가고, 비어 있으면
`/var/log/agent-host-alert.log`에만 쌓인다(`/usr/local/sbin/agent-host-notify`).

`herdr-server.service`는 에이전트 계정으로 `~/.local/bin/herdr server`를 실행한다. 모든 패널이
이 유닛의 cgroup에 들어가므로 `HERDR_MEMORY_*` 상한이 에이전트·빌드 전체에 걸린다.
`OOMPolicy=continue`라 패널 하나가 OOM으로 죽어도 나머지는 살고, 유닛이 재시작 한도를 소진해
failed로 떨어지면 `OnFailure`로 알림이 나간다.

herdr 바이너리는 에이전트 계정 소유다. 갱신은 그 계정에서 **sudo 없이** `herdr update`로
한다 — 돌고 있는 서버와 패널은 그대로 둔다. 서버까지 새 버전으로 바꾸려면 작업을 정리한 뒤
`sudo systemctl restart herdr-server`(패널 프로세스는 끝나고 레이아웃·통합된 대화는 복원된다).
`04-herdr-server.sh`는 실행 중인 서버를 절대 재시작하지 않는다. 바이너리나 유닛이 바뀌었으면
알려만 준다.

`HERDR_VERSION=latest`(기본)는 설치 때 최신 안정판을 받고, GitHub이 릴리스 자산마다 계산해 둔
digest와 대조한다. 특정 버전을 고정하려면 `.env`에 `HERDR_VERSION=v0.9.5`처럼 태그를 적는다
(`HERDR_SHA256`을 적을 때는 반드시 태그로 고정한다). 세션 배치와 설정은
`/home/ubuntu/.config/herdr`, `/home/ubuntu/.local/state/herdr`에 있으므로 스냅샷/백업에 포함한다
(`backup-host.sh`가 담는다).

비밀정보(`.env`, Terraform state/tfvars, Codex·GitHub 자격증명, 알림 웹훅)는 Git에 커밋하지 않는다.

## Orca → herdr 전환

2026-11-17 에 스크립트를 Orca 에서 herdr 로 바꿨다. **이미 Orca 로 떠 있는 서버에는 아직
적용하지 않았다.** 그 서버를 옮길 때는 아래 순서를 따른다.

orca-serve 를 멈추면 Orca 터미널 안에서 돌던 에이전트·명령이 모두 끝난다. 시작 전에 각
저장소의 커밋되지 않은 작업을 push 해 둔다. `04-herdr-server.sh`는 `orca-serve.service`가 실행
중이면 설치를 거부한다(4GB 호스트에서 둘을 같이 띄우면 메모리가 넘친다).

```bash
# 로컬 — 먼저 Lightsail 스냅샷을 만든다 (docs/server-migration.md)
./scripts/util/sync-host.sh

# 서버
cd ~/remote-lightsail-scripts/scripts
./util/backup-host.sh             # Orca 프로필(~/.config/orca)도 함께 담는다
./util/retire-orca.sh             # 계획만 출력한다
./util/retire-orca.sh --yes       # 실제로 내린다
./install/02-agent-cli.sh
./install/04-herdr-server.sh
./install/06-vscode-remote.sh     # sshd 드롭인 이름 갱신 (60-orca-vscode → 60-agent-vscode)
./install/07-monitoring.sh        # herdr 기준 감시·알림
./util/verify-host.sh
```

`retire-orca.sh --yes`는 `orca-serve`와 `orca-*` 감시 유닛을 멈추고 지우며, Orca로 프록시하던
Tailscale Serve를 초기화한다. **데이터는 지우지 않는다** — `/opt/orca`, `~/.config/orca`,
`~/workspace`, `/etc/orca`는 남고, 지운 유닛 파일의 사본은 `/var/lib/agent-host/retired-orca/`에
남는다. 최근 24시간 안의 백업이 없으면 `--yes`를 거부한다(`--skip-backup-check`로만 건너뛴다).
남은 Orca 데이터는 필요 없다고 확인한 뒤에만 손으로 지운다.

관리 PC의 `~/.ssh/config`에 `Host orca`가 있으면 `Host agent-host`로 바꾼다.

## 신뢰경계

에이전트가 읽는 저장소 콘텐츠는 그대로 에이전트의 입력이 되고, 에이전트 계정의 sudo 를 거쳐
호스트 전체에 닿는다. 그래서 이 호스트에서 가장 중요한 설정은 두 개다.

- `REPOS` — 여기 등록한 저장소가 신뢰경계다. 실제 작업 대상만 명시적으로 적는다.
  `REPOS=all` 은 GitHub 계정 상태에 따라 목록이 자동으로 바뀌므로 경계를 사람이 선언한 것이
  아니다. `all` 을 쓰더라도 포크와 보관 저장소는 기본으로 빠진다.
- `AGENT_SUDO` — `nopasswd` 는 이 계정을 root 의 별칭으로 만든다. `whitelist` 로
  좁히거나, 최소한 `SUDO_IO_LOG=on`(기본)으로 실행 내역을 남긴다.

에이전트 각각의 **명령 자동 승인 정책**도 함께 확인한다. 이 값은 이 저장소의 코드가 아니라
Claude Code·Codex 의 런타임 설정에 있다.

전체 분석과 남은 항목은 [`docs/stability-plan.md`](docs/stability-plan.md) 6절에 있다.
