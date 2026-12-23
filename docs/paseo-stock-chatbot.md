# Paseo + stock_chatbot 통합 서버

`provision-host.sh`는 Lightsail 생성, 설치 파일 복사, Ubuntu 기본 환경, CLI 권한 복구,
Tailscale, Paseo, stock_chatbot 설치·기동, 관리 PC의 Paseo 호스트 등록까지 실행한다.
최초 Tailscale·Codex·GitHub 인증은 출력된 URL/device code로 완료하면 이어서 진행한다.
Claude 로그인은 사용할 때 ubuntu 셸에서 `claude auth login`으로 한다.

## 준비와 실행

로컬 Paseo 앱/daemon을 실행한다. `.env.example`을 `.env`로,
`terraform/terraform.tfvars.example`을 `terraform/terraform.tfvars`로 복사한다.
호스트 `.env`에 다음 값을 적는다. 공백이 있는 경로는 따옴표로 감싼다.

```bash
STOCK_CHATBOT_ENV_FILE='/c/private/stock-chatbot.env'
PASEO_CLI=paseo
# CLI가 PATH에 없다면 설치된 실행 파일 전체 경로를 지정한다.
# 별도 포트의 로컬 daemon이면 실제 주소를 지정한다.
# PASEO_LOCAL_HOST=localhost:6768
```

앱 env는 stock_chatbot의 운영 dotenv 형식이다. 최소한 `TELEGRAM_BOT_TOKEN`,
`TELEGRAM_CHAT_ID`, `ALLOWED_CHAT_IDS`, `CLOUDFLARE_ACCOUNT_ID`,
`CLOUDFLARE_WORKER_AI_API_TOKEN`을 채운다. 활성 기능의 추가 키는 앱 설정을 따른다.
`TELEGRAM_CHAT_ID`는 `ALLOWED_CHAT_IDS`에도 포함해야 한다. 앱 비밀은 원격
`/srv/stock-chatbot/.env`에 `ubuntu:ubuntu`, `0600`으로 배치하며 호스트 설정과 섞지 않는다.
기본 로컬 파일명 `.stock-chatbot.env`는 Git에서 제외된다.

같은 Telegram 토큰으로 운영하던 다른 봇은 새 서버 기동 전에 중지한다. 기존 `storage/`
데이터 이관은 이 명령이 하지 않으므로 필요하면 앱의 이관 절차로 먼저 옮긴다.
기존 Orca/herdr 세션이 실행 중이면 설치를 중단한다. 작업을 마치고 해당 서비스를 중지한 뒤
재실행하면 구형 코딩 서버의 부팅 자동 시작도 해제한다.

```powershell
# 새 서버 생성부터 전체 설치
& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh

# 같은 Terraform state의 기존 서버에 설치/갱신 (AWS 변경 없음)
& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh --skip-apply
```

인프라와 파일 복사까지만 하려면 `--infra-only`를 추가한다. `-y`는 Terraform 승인만
생략하며 로그인까지 생략하지 않는다. 앱 env와 로컬 Paseo 접근은 AWS 변경 전에 검사한다.
설치 실패는 비정상 종료하며 이후 단계를 완료했다고 보고하지 않는다.

## 계정과 작업 경로

| 용도 | 경로 / 실행 계정 |
|---|---|
| Paseo 프로젝트, 바이브 코딩 | `/home/ubuntu/workspace/stock_chatbot`, `ubuntu` |
| 운영 봇·웹 | `/srv/stock-chatbot`, `ubuntu` |
| Claude·Codex·Paseo 실행 파일 | `/home/ubuntu/.local/bin`, `ubuntu` 소유 |
| npm 전역 prefix·캐시 | `/home/ubuntu/.local`, `/home/ubuntu/.npm` |
| Paseo 상태·CLI 인증 | ubuntu 홈의 `.paseo`, `.claude`, `.codex` |

개발 체크아웃에는 운영 토큰을 복사하지 않는다. 같은 토큰으로 개발 봇을 동시에 실행하지
않는다. 코드를 커밋·푸시한 다음 재배포하면 운영 체크아웃을 fast-forward하고 서비스를
재시작한다. 개발 폴더는 fetch만 하고 수정·브랜치를 보존한다. 운영 폴더에 미커밋 변경,
다른 origin/브랜치, fast-forward 불가능한 이력이 있으면 배포를 중단한다.

통합 설치는 `AGENT_USER=ubuntu`, `AGENT_SUDO=nopasswd`를 전제로 기존 계정·sudo·SSH
공개키 정책을 재사용한다. 코딩과 봇은 별도 서비스지만 같은 계정이므로 파일 접근의 보안
경계는 아니다. 코딩 세션을 닫아도 봇 서비스는 계속 실행된다.

## sudo 없는 CLI 업데이트

ubuntu 셸에서 다음을 실행한다.

```bash
claude update
npm install -g @openai/codex@latest
```

Codex의 npm 설치 갱신 명령은 위 명령이다. `sudo npm install`, `sudo claude update`는
다시 root 소유 파일을 만들 수 있다. 설치기는 이전 시스템 전역 Claude/Codex 설치를
정리하고 ubuntu 홈의 소유권, npm prefix/cache, PATH, 실제 쓰기 권한을 복구한다.
기존 서버에서 이 문제만 고치려면 동기화된 `install/02-agent-cli.sh`를 ubuntu로 실행한다.

Paseo 서비스 PATH도 `.local/bin`을 우선한다. 실행 중인 Paseo는 설치 재실행으로
패키지를 교체하거나 재시작하지 않는다. 업데이트는 코딩 작업을 마친 뒤 수행한다.
서비스 제어에는 sudo를 쓰지만 npm 설치는 ubuntu 권한으로 한다.

```bash
sudo systemctl stop paseo-server
npm install -g @getpaseo/cli@latest
sudo systemctl start paseo-server
```

## 접속과 점검

Paseo는 `127.0.0.1:6767`에만 듣는다(유닛의 `PASEO_LISTEN`이 설정 파일보다 우선한다). 접속
경로는 SSH 터널(기본)과, `.env`에 `PASEO_WEB_UI=1`을 둔 경우의 Tailscale Serve 둘뿐이다.

`PASEO_WEB_UI=1`이면 설치기가 유닛 환경값(`PASEO_WEB_UI_ENABLED=true`)으로 웹 UI를 켜고,
`paseo daemon config set`으로 허용 호스트에 이 서버의 MagicDNS 이름을 더하고,
`tailscale serve --bg http://127.0.0.1:6767`을 건다. 주소는
`https://<서버 이름>.<tailnet>.ts.net/`이며 tailnet에 연결된 기기에서만 열린다. 공개 Funnel이
Paseo로 이어져 있으면 설치를 멈추고, 일일 점검도 Funnel을 실패로 본다. **Paseo에는 기본 인증이
없다** — 이 주소에 닿는 tailnet 기기는 `ubuntu` 계정(sudo 포함)과 같다. tailnet ACL로 접근
기기를 좁히고, 더 좁히려면 `ubuntu` 셸에서 `paseo daemon set-password`를 실행한다(재시작 필요.
비밀번호를 건 뒤에는 설치기의 `paseo daemon status`·프로젝트 등록이 경고로 끝날 수 있다).
현재 운영 서버는 웹 UI를 켠 상태이므로 `.env`에 `PASEO_WEB_UI=1`을 적어 코드와 맞춘다.

설치 마지막 단계가 로컬
`~/.ssh/stock-chatbot-<IP>.conf`를 만들고 `~/.ssh/config` 맨 위에 Include를 추가한다.
Terraform에 사용한 키를 지정한 후 `ssh://stock-chatbot-<IP>`를 로컬 Paseo에 등록한다.
[공식 SSH 연결 문서](https://paseo.sh/docs/connectivity.md)의 방식을 따른다.

Telegram 롱폴링에는 외부에서 들어오는 웹 포트가 필요 없다. 읽기 웹은 localhost:8788로
기동하며 출력된 SSH 포워딩 명령으로 확인한다. 공개 도메인/HTTPS는 별도다. 앱의 Caddy와
DNS를 준비하고 Terraform의 `enable_public_web` 및 호스트 UFW 80/443을 설정한다.
Paseo와 앱 내부 포트는 공인 방화벽에 열지 않는다.

```bash
~/remote-lightsail-scripts/scripts/util/verify-stock-host.sh
systemctl status paseo-server stock-chatbot stock-chatbot-web
journalctl -u stock-chatbot --since '10 minutes ago'
```

설치 시 Telegram getMe·webhook·허용 chat ID, 서비스 자동 시작·활성화, 웹 응답을 검사한다.
최근 기동 로그의 Telegram 중복 polling/토큰 오류도 실패로 처리한다. 실제 대화 응답이나
모든 외부 API 기능을 검증한 것은 아니므로 설치 후 허용된 채팅에서 봇을 사용해 확인한다.
호스트 모니터링과 일일 점검은 Paseo용 점검 스크립트를 사용한다.

Paseo에는 메모리 상한(High 2500M · Max 2800M · 스왑 1536M)을 두며 5분 감시가 유닛 상태와 `/api/health` 응답을 함께 본다(30초 간격 두 번 실패하면 알림). 봇·웹은 앱 저장소의 별도 유닛과 한도를 사용한다.
재부팅 시 모두 자동 시작한다. 앱 백업 cron은 Terraform 스냅샷 시각 한 시간 전에 맞춘다.
앱의 `infra/scripts/verify-app.sh`는 Caddy·최근 백업까지 검사하므로 공개 웹과 첫 백업이
준비된 뒤 전체 운영 점검으로 실행한다. 쇼츠의 별도 venv/자격증명은 통합 설치에 포함하지 않는다.

## 보안 기준선과 기존 서버 반영

통합 설치는 `06-vscode-remote.sh` 뒤에 `09-host-hardening.sh`(sshd 전역 정책·sysctl)를 돌리고,
끝에서 `verify-security.sh`로 기준선을 확인한다. 항목은 최상위 README의 "보안 기준선" 표에 있다.
기준선에 실패 항목이 있어도 설치는 끝까지 가고 크게 경고한다 — 일일 점검이 같은 항목을 매일
보고 알림을 보낸다.

이미 운영 중인 서버에는 `--host-only`로 호스트 기준선만 다시 건다. AWS 자원을 바꾸지 않고
(`--skip-apply`), 입주 앱은 설치·재배포하지 않으며 앱 운영 env도 보내지 않는다.

```powershell
$env:TERRAFORM_DIR = "terraform/paseo-tokyo"   # 현재 운영 서버의 state
& "C:\Program Files\Git\bin\bash.exe" ./scripts/util/provision-host.sh --skip-apply --host-only
```

서버에서 도는 것은 `util/apply-host-baseline.sh`다: `01-host-base`(패치 정책) →
`04-herdr-server --account-only`(계정·sudo·방화벽) → `09-host-hardening`(sshd·sysctl) →
`04-paseo-server`(유닛·웹 UI 설정) → `07-monitoring`(감시·감사) → `verify-security`.
`02`(CLI 재설치) · `03`(Tailscale) · `05`(저장소) · `08`(앱)은 돌지 않는다.

전체 설치(`--host-only` 없이)를 운영 서버에 다시 돌리지 않는 이유: `08-stock-chatbot.sh`는 앱
설치기를 그대로 실행해 백업 cron과 타이머를 다시 만들고 봇·웹을 재시작한다. 앱을 새 커밋으로
올릴 때만 전체 설치나 앱의 `deploy.sh`를 쓴다. (2026-11-27 이관 때는 백업 cron을 옮기지 않았지만,
이후 앱 배포가 `install-shared-host.sh`를 돌리면서 2026-12-16에 다시 생겼다.)

적용 전에 로컬 `.env`를 맞춘다.

- `ORCA_SERVICE_PASSWORD=ubuntu`(또는 `AGENT_USER_PASSWORD=ubuntu`) 줄을 지운다. 남아 있어도
  설치기는 그 값을 쓰지 않고 잠근 뒤 경고한다.
- 웹 UI를 켠 서버면 `PASEO_WEB_UI=1`.
- 백업 cron을 두지 않은 서버면 `STOCK_CHATBOT_BACKUP_CRON=0` (일일 점검이 cron 파일을 찾지 않는다).
- 알림을 받으려면 `ALERT_WEBHOOK`.

적용하면 달라지는 것:

- `ubuntu`의 로컬 비밀번호를 잠근다. SSH 공개키 로그인은 그대로다.
- sshd가 전 계정 공개키 전용·root 로그인 금지가 된다. 반영은 reload라 붙어 있는 세션은 유지된다.
- 호스트 방화벽(UFW)을 켠다. 이미 80/443을 서비스 중이면 그 규칙을 함께 둔다.
- sudo로 실행한 명령의 입출력이 `/var/log/sudo-io`에 남는다(보존 90일, `sudo sudoreplay -l`).
- 감시 타이머·auditd·SSH 로그인 알림이 설치된다. 일일 점검이 실패하면 알림이 간다.
- 패키지를 갱신한다(`apt-get upgrade`). 오래된 라이브러리를 쓰는 서비스(봇·웹·Caddy)는 잠깐
  재시작될 수 있고, 에이전트 서버(Paseo)는 재시작하지 않는다.
- 실행 중인 Paseo는 그대로 둔다. 유닛(재시작 한도, `OOMPolicy=continue`, 로케일)과 설정이
  바뀐 부분은 다음 `sudo systemctl restart paseo-server`부터 적용된다.
- 재부팅이 필요한 패치가 깔려 있으면 알림이 온다. 자동으로 하려면 `AUTO_REBOOT_TIME`.

`provision-host.sh`는 인스턴스·고정 IP처럼 데이터를 담은 자원을 지우거나 교체하는 plan을
`--allow-destroy` 없이는 적용하지 않고(관리자 IP가 바뀔 때의 방화벽 규칙 교체는 그대로 적용한다),
SSH 호스트 키를 Lightsail API 값과 맞춰 본 뒤에 비밀(`.env`, 앱 운영 env)을 보낸다. 키가
바뀌었는데 이번 실행이 인스턴스를 만든 것이 아니면 `--reset-host-key` 없이는 붙지 않는다.

## 로컬 검증

```powershell
python scripts/tests/test_provision.py
```

셸 문법·줄바꿈, 설치 순서, 실패 전파, 비밀파일 누락, 운영 저장소 변경 보호, 비밀번호 정책,
버전 값 검사, 노출 리스너 판정, 지우는 plan 차단, 바뀐 호스트 키 거부, 서버로 보내는 `.env`의
인용을 외부 서비스 없이 검사한다(terraform·aws·ssh는 가짜로 바꿔 끼운다). 실제 AWS 생성·Linux
설치·Telegram 통신은 실서버에서 별도로 확인해야 한다.
