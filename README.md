# remote_coding

> **현재 운영 상태 (2026-12-23 서버에서 확인).** 운영 호스트는 `stock-chatbot-paseo-tokyo`이고
> 에이전트 런타임은 **Paseo**(`paseo-server.service`)다. 이 호스트에는 Orca도 herdr도 설치돼 있지
> 않다. 2026-11-17의 Orca → herdr 전환은 코드로만 만들었고, 서버에 적용하기 전인 2026-11-27에
> 새 호스트를 Paseo로 세워 옮겼다. 미뤄 둔 작업이 아니라 **건너뛴 단계**다.

기본 구축 경로는 **Paseo + stock_chatbot 통합 설치**다. `ubuntu` 계정으로 코딩하고,
봇은 별도 systemd 서비스로 실행한다. 새 설치·기존 서버 갱신은
[통합 설치 안내](docs/paseo-stock-chatbot.md)를 따른다. 아래 herdr 설명은 기존 수동 경로다.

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
`ubuntu`에는 sudo 권한(`NOPASSWD:ALL`)을 주고 로컬 비밀번호는 잠근다. SSH는 기존
Lightsail 공개키로만 붙는다([보안 기준선](#보안-기준선)).

**이 호스트는 인프라 비용 때문에 다른 프로젝트와 공유한다.** 입주 앱의 설치·유닛·점검·운영
문서는 **그 앱의 저장소가 소유한다.** 이 저장소는 인스턴스·고정 IP·공인 방화벽·스냅샷·herdr·
Tailscale·OS 계정까지만 책임진다. 현재 입주 앱은 `stock_chatbot` 하나이며 그 운영 기준은
해당 저장소의 `infra/`에 있다.

**AWS 자원을 만드는 Terraform은 이 저장소 하나뿐이다.** 입주 앱 저장소는 같은 자원을
선언하지 않고(Lightsail 공개 포트 API는 규칙 전체를 교체하므로 나중에 apply한 쪽이 상대의
규칙을 지운다), 대신 호스트가 제공하는 계약 값 — 리전·AZ·자동 스냅샷 시각·공개 웹 여부·
호스트 타임존(UTC) — 을 읽어 자기 유닛과 cron을 맞춘다. 표와 읽는 법은
[`terraform/README.md`](terraform/README.md)의 "입주 앱과의 계약"에 있다.

> 이전 호스트(`orca-host-tokyo-v2`)는 2026-11-27 전환 때까지 Orca(브라우저 기반 에이전트 서버,
> `orca-serve.service`)를 돌렸다. 지금은 정지한 채 보존한다. Orca 로 떠 있는 서버를 herdr 로 바꾸는
> 절차는 [Orca → herdr 전환](#orca--herdr-전환)에 참고용으로 남긴다.

## 빠른 시작

이 절은 기존 herdr 수동 경로다. 현재 기본 명령은 앱 운영 env와 로컬 Paseo CLI를 요구하며,
아래와 같이 `--infra-only`를 지정해야 예전처럼 파일 복사 뒤에 멈춘다.

Windows PowerShell에서 설정 예시를 복사한 뒤 값을 확인한다.

비밀은 저장소 최상위 `.env` 하나에 둔다. 나머지 설정은 코드의 기본값을 쓴다([설정](#설정)).
`.env.example`은 템플릿이며 실제 값은 커밋하지 않는다.

```powershell
Copy-Item .\terraform\terraform.tfvars.example .\terraform\terraform.tfvars
Copy-Item .\.env.example .\.env

& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh --infra-only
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

코드 기본값은 `AGENT_USER=ubuntu`, `AGENT_SUDO=nopasswd`이다. 로컬 비밀번호는 기본으로
잠근다(`AGENT_USER_PASSWORD` 비움). 예전 기본값은 계정 이름과 같은 `ubuntu`였는데, 그 값은 같은
호스트의 다른 계정(웹 서버, 입주 앱)이 `su` 한 번으로 root가 되는 길이었다. `.env`에 그 값이
남아 있으면 설치기는 쓰지 않고 잠근 뒤 경고한다 — 그 줄을 지운다. 비밀번호가 꼭 필요한
`AGENT_SUDO=password`에서는 16자 이상을 요구하고, 짧으면 설치를 멈춘다.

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

최상위 `.env`에는 비밀만 둔다: `ALERT_WEBHOOK`, `RUNPOD_API_KEY`. `AGENT_USER_PASSWORD`는
비워 둔다 — 비어 있으면 설치기가 계정 비밀번호를 잠그고 SSH는 공개키로만 붙는다(값을 적으려면
16자 이상, [보안 기준선](#보안-기준선)).
EC2 그림 서버를 쓸 때만 `GPU_TS_AUTHKEY`(선택, [`gpu-art/README.md`](gpu-art/README.md))를 더한다. 나머지는 코드의 기본값을 쓴다. 바꿀 때만 같은 이름으로 `.env`에 한 줄
추가해 덮어쓴다.

### 버전

| 대상 | 기본값 | 기본값 위치 |
|---|---|---|
| herdr | `latest` (설치 시 최신 안정판, 에이전트 계정의 `~/.local/bin/herdr`) | `scripts/util/lib.sh` `HERDR_VERSION` |
| Claude Code · Codex CLI | `latest` | `scripts/util/lib.sh` `CLAUDE_CODE_VERSION` · `CODEX_VERSION` |
| Paseo | `latest` | `scripts/util/lib.sh` `PASEO_VERSION` |
| Node.js | 메이저 `22` (NodeSource APT 저장소, 서명 키는 이 저장소에만 쓴다) | `scripts/util/lib.sh` `NODE_MAJOR` |
| OS | Ubuntu 24.04 이상 (다르면 설치 스크립트와 Terraform 이 시작 전에 멈춘다) | `scripts/util/lib.sh` `SUPPORTED_UBUNTU_MIN`, `terraform/variables.tf` `blueprint_id` |
| Terraform · provider | `>= 1.5.0, < 2.0.0` · `.terraform.lock.hcl` 고정 | `terraform/versions.tf` |

버전 값은 `latest`(Claude Code 는 `stable` 도) 또는 `1.2.3` 같은 정확한 버전만 받는다. URL·git
주소·옵션이 섞인 값은 설치 명령에 닿기 전에 거부한다. 서버를 다시 세울 때 같은 조합을
받으려면 서버의 `./util/verify-security.sh` 가 끝에 보여 주는 "설치된 버전"을 `.env` 에 적는다.
| ComfyUI · GGUF 노드 · gguf · PyTorch | [`gpu-art/README.md`](gpu-art/README.md) "판 고정" | `gpu-art/scripts/lib.sh`, `gpu-art/runpod/gpu.py` |

### 자주 덮어쓰는 값

| 변수 | 기본값 | 뜻 |
|---|---|---|
| `REPOS` | 없음 | 클론할 저장소(공백 구분). 비우면 `05-repos.sh`가 멈춘다. [신뢰경계](#신뢰경계)다 |
| `GITHUB_OWNER` | `tkddls8848` | 클론할 저장소의 소유자 |
| `AGENT_SUDO` | `nopasswd` | `nopasswd` · `whitelist` · `password` · `off` |
| `HERDR_MEMORY_HIGH` · `HERDR_MEMORY_MAX` · `HERDR_MEMORY_SWAP_MAX` | `2600M` · `2800M` · `512M` | `herdr-server` 메모리·스왑 상한 (4GB 호스트 기준, Orca 때 값을 잇는다) |
| `HERDR_INTEGRATIONS` | `claude codex` | 서버 재시작 뒤 대화를 이어 줄 에이전트 통합. 비우면 설치하지 않는다 |
| `AGENT_SSH_PUBLIC_KEY` | 없음 | VS Code용 추가 공개키 (파일 경로 또는 원문) |
| `BACKUP_S3_URI` · `BACKUP_KMS_KEY_ID` | 없음 | 백업 업로드 대상 · SSE-KMS 키 |
| `TERRAFORM_DIR` | `terraform` | 서버 이관 시 `terraform/migration`, 현재 운영 서버는 `terraform/paseo-tokyo` |
| `PASEO_WEB_UI` | `0` | `1`이면 Paseo 웹 UI를 Tailscale Serve로 tailnet 안에서만 연다 |
| `PASEO_MEMORY_HIGH` · `PASEO_MEMORY_MAX` · `PASEO_MEMORY_SWAP_MAX` | `2500M` · `2800M` · `1536M` | `paseo-server` 메모리·스왑 상한. 한도에 닿으면 Paseo 전체가 응답을 멈추므로 무거운 렌더는 다른 곳에서 돌린다 |
| `AUTO_REBOOT_TIME` | 없음 | 비우면 재부팅 대기를 알리기만 한다. `HH:MM`(UTC)이면 그 시각에 자동 재부팅 |
| `AGENT_USER_PASSWORD_LOCK` | `1` | 비밀번호가 비었거나 너무 약하면 계정 비밀번호를 잠근다 |
| `SUDO_IO_LOG_RETENTION_DAYS` | `90` | sudo I/O 로그 보존 일수 |
| `ALLOWED_PUBLIC_TCP_PORTS` | `22 80 443` | loopback·Tailscale 밖에서 들어도 되는 TCP 포트 (점검 기준) |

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

## 보안 기준선

설치 스크립트가 선언하고 `util/verify-security.sh`(일일 점검에 포함)가 확인하는 상태다.

| 영역 | 기준 | 거는 곳 |
|---|---|---|
| SSH | 전 계정 공개키 전용, root 로그인 금지. 문법·계정별 실효값 검사를 통과해야 반영하고 실패하면 되돌린다 | `install/09-host-hardening.sh` |
| 계정 | 로컬 비밀번호 잠금(기본). 16자 미만 비밀번호는 쓰지 않는다 | `install/04-herdr-server.sh` |
| 노출 | 공인 방화벽 22(관리자 IP)·80/443, UFW 기본 거부. loopback·Tailscale 밖 리스너는 허용 목록만. Tailscale Funnel 금지 | `terraform/firewall.tf`, `install/04-*.sh` |
| 설치 출처 | 내려받은 스크립트를 root 셸로 실행하지 않는다. APT 저장소는 `signed-by` 키로만 신뢰하고, 버전 값은 형식을 검사한다 | `install/01` · `02` · `03` |
| 패치 | 보안 패치 매일 자동 적용 — Ubuntu 저장소와 함께 Tailscale·NodeSource 저장소도 대상이다(갱신 때 tailnet 연결이 1분 안팎 끊긴다). 재부팅 대기는 알림(또는 `AUTO_REBOOT_TIME`). 패키지 갱신이 에이전트 서버를 재시작하지 않는다 | `install/01-host-base.sh`, `install/07-monitoring.sh` |
| 추적 | sudo I/O 로그(보존 90일), auditd(권한·접속·계정·유닛·예약 실행·패키지 출처), SSH 로그인 알림 | `install/04` · `07` |
| 드리프트 | sshd 드롭인·sudoers·서버 유닛·authorized_keys 해시를 설치 시점 값과 대조 | `util/verify-*.sh` |
| 프로비저닝 | 인스턴스·고정 IP처럼 데이터를 담은 자원을 지우거나 교체하는 plan은 `--allow-destroy` 없이는 적용하지 않는다(방화벽 규칙 교체는 일상 변경이라 막지 않는다). SSH 호스트 키는 Lightsail API 값으로 확인하고, 바뀐 키는 `--reset-host-key` 없이는 받아들이지 않는다 | `util/provision-host.sh` |

남는 위험: 에이전트 계정은 비밀번호 없이 root다(`AGENT_SUDO=nopasswd`). 그 계정에 닿는 경로 —
SSH 키, tailnet 기기(Paseo 웹 UI를 켰다면), 에이전트가 읽는 저장소 콘텐츠 — 가 곧 호스트
root다. 좁히는 방법은 [신뢰경계](#신뢰경계)와 `docs/stability-plan.md` 6절에 있다.

로컬 검증(외부 서비스 없이): `python scripts/tests/test_provision.py`

## Orca → herdr 전환

2026-11-17 에 스크립트를 Orca 에서 herdr 로 바꿨지만 **운영 서버에는 적용하지 않았고, 적용할
계획도 없다.** 2026-11-27 에 새 호스트를 Paseo 로 세워 운영을 옮겼기 때문이다. 아래 순서는 Orca 로
떠 있는 서버를 herdr 로 바꿔 쓸 일이 있을 때의 참고 절차다. 정지해 둔 `orca-host-tokyo-v2` 를 다시
켠다면 외부에 열기 전에 커널 보안 업데이트와 재부팅부터 한다(CVE-2026-98432 패치 전에 멈췄다).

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

- `REPOS` — 여기 등록한 저장소가 신뢰경계다. 실제 작업 대상만 명시적으로 적는다. 기본값은
  없다(2026-12-23 까지는 `all`). `REPOS=all` 을 직접 적으면 계정의 저장소를 전부 열거하지만,
  GitHub 계정 상태에 따라 목록이 바뀌므로 경계를 사람이 선언한 것이 아니다.
- `AGENT_SUDO` — `nopasswd` 는 이 계정을 root 의 별칭으로 만든다. **에이전트 계정이 `ubuntu` 인
  동안에는 `whitelist`·`password`·`off` 로 바꿔도 좁혀지지 않는다** — Ubuntu 클라우드 이미지가
  `/etc/sudoers.d/90-cloud-init-users` 로 `ubuntu` 에 `NOPASSWD:ALL` 을 따로 준다. 실제로 좁히려면
  에이전트를 별도 계정(`AGENT_USER`)으로 분리해야 하고, Paseo 통합 설치는 아직 그 구성을 지원하지
  않는다. 그때까지의 보완 통제는 `SUDO_IO_LOG=on`(기본)과 auditd 다.

에이전트 각각의 **명령 자동 승인 정책**도 함께 확인한다. 이 값은 이 저장소의 코드가 아니라
Claude Code·Codex 의 런타임 설정에 있다.

전체 분석과 남은 항목은 [`docs/stability-plan.md`](docs/stability-plan.md) 6절에 있다.
