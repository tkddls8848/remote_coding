# terraform/

herdr(코딩 에이전트용 터미널 멀티플렉서) 에이전트 호스트의 Lightsail 리소스를 관리한다. 기본값은
도쿄 리전(ap-northeast-1) Ubuntu 24.04, `medium_3_0`(4GB RAM, 2 vCPU), 고정 IPv4다.

이 호스트는 2026-11-17 까지 Orca 를 돌렸다. AWS 자원 이름(`orca-host-tokyo-v2` 등, IAM 정책
`OrcaHostLightsail`)과 리소스 주소(`aws_lightsail_instance.orca` 등)는 **일부러 그대로 둔다** —
이름이나 주소를 바꾸면 terraform 이 인스턴스·고정 IP 를 지우고 새로 만든다. 바뀐 것은 주석과
접속 안내 output(`browser_access_command` → `herdr_access_command`)뿐이다.

```powershell
Copy-Item .\terraform\terraform.tfvars.example .\terraform\terraform.tfvars
terraform -chdir=terraform init
terraform -chdir=terraform plan
terraform -chdir=terraform apply
```

## 사전 준비 (IAM)

Lightsail 은 EC2 와 별개 서비스이고 `AmazonLightsailFullAccess` 같은 AWS 관리형 정책이
없으므로, 이 디렉터리의 `iam-policy.json` 을 직접 만들어 붙인다. 이 파일은 이 모듈이
실제로 호출하는 작업(키페어·인스턴스·고정 IP·공인 방화벽·AutoSnapshot 애드온·스냅샷)만
담고, `aws:RequestedRegion` 을 `ap-northeast-1` 로 묶는다 — `region` 을 바꾸면 이 조건도
같이 고친다.

```powershell
aws iam create-policy --policy-name OrcaHostLightsail --policy-document file://iam-policy.json
aws iam attach-user-policy --user-name <내 IAM 사용자> --policy-arn <위 출력의 Arn>
```

이미 붙어 있는 정책을 고칠 때는 `create-policy` 가 아니라 새 버전을 만든다(관리형 정책은
버전이 5개가 차면 오래된 것부터 지워야 한다).

```powershell
$arn = (aws iam list-policies --query "Policies[?PolicyName=='OrcaHostLightsail'].Arn" --output text)
aws iam create-policy-version --policy-arn $arn --policy-document file://iam-policy.json --set-as-default
```

AutoSnapshot 애드온에는 `lightsail:EnableAddOn` 이 필요하다. 이 권한이 빠진 정책으로는
`enable_auto_snapshot = true` 인 apply 가 `AccessDeniedException` 으로 멈춘다.

## 입주 앱과의 계약

이 호스트는 입주 앱과 공유한다. **AWS 자원을 만드는 Terraform 은 이 디렉터리 하나뿐이고**,
입주 앱 저장소는 아래 값을 읽어서 자기 유닛·cron·문서를 맞춘다. 앱 저장소가 같은 자원을
따로 선언하면(특히 `aws_lightsail_instance_public_ports`) 나중에 apply 한 쪽이 상대의 규칙을
통째로 덮으므로 하지 않는다.

| 계약 값 | 현재 | 읽는 법 |
|---|---|---|
| 리전 / AZ | `ap-northeast-1` / `ap-northeast-1a` | `terraform output -raw region`, `-raw availability_zone` |
| 인스턴스 이름 | `stock-chatbot-paseo-tokyo` | `terraform -chdir=terraform/paseo-tokyo output -raw instance_name` |
| 자동 스냅샷 시각 | 매일 19:00 UTC | `terraform output -raw auto_snapshot_time_utc` |
| 공개 웹 80/443 | `enable_public_web` | `terraform output -raw public_web_enabled` |
| 호스트 타임존 | `UTC` | `scripts/util/lib.sh` 의 `HOST_TIMEZONE` 기본값 |
| 실행 계정 | `ubuntu` 단일 계정 (에이전트와 입주 앱이 함께 쓴다) | `scripts/util/lib.sh` 의 `AGENT_USER` |
| 에이전트 런타임 | Paseo (`paseo-server.service`) | `docs/paseo-stock-chatbot.md` |
| 입주 앱 배치 | `/srv/<앱>` | 앱 저장소가 소유 |

운영 인스턴스의 state 는 `terraform/paseo-tokyo/` 다. 위 표에서 `-chdir` 를 적지 않은 output 도 그
디렉터리에서 읽는다. output 이 아직 state 에 없으면(추가된 뒤 apply 전) 같은 값이
`terraform/paseo-tokyo/main.tf` 에 적혀 있다.

앱의 데이터 백업은 자동 스냅샷 시각보다 앞에 끝낸다(현재 `stock_chatbot` 은 18:00 UTC).
호스트 타임존이 UTC 이므로 앱의 `cron.d` 시각도 UTC 로 읽힌다 — 타임존을 선언할 수 있는
systemd timer 와 달리 cron 은 호스트 설정을 그대로 따른다.

공인 방화벽의 기본 의도 상태는 TCP 22 하나다. 허용 대상은 다음 순서로 정해진다.

1. `admin_cidrs` (목록) — 값이 있으면 이것만 쓴다
2. `my_ip` (단일 IP → `/32`)
3. 둘 다 비면 `checkip.amazonaws.com` 으로 자동 감지 (3회 재시도, IPv4 형식 검증)

**단일 `/32` 하나만 두면 IP 가 바뀌는 순간 잠긴다.** ISP DHCP, VPN 전환, 출장이면 그렇고,
장애가 난 상태에서 IP 까지 바뀌어 있으면 긴급 접속 경로가 없다. 고정된 위치가 둘 이상이면
`admin_cidrs` 에 함께 적고, 근본 경로로는 Tailscale SSH 를 확보해 둔다 — tailnet 안에서는
공인 방화벽과 무관하게 붙는다 (`docs/stability-plan.md` 3.2).

IP 가 바뀌었을 때는 `scripts/util/update-admin-ip.sh` 가 현재 공인 IP 를 감지해
`terraform.tfvars` 의 `my_ip` 를 갱신하고 `apply` 까지 한다.

herdr 는 포트를 열지 않고 SSH 로만 붙으므로 Terraform 방화벽에 더할 포트가 없다.
입주 앱의 내부 포트도 루프백 전용이다. 공개 DNS와 리버스 프록시가 준비된 경우에만
`enable_public_web=true`로 80/443을 연다.

영속 운영 데이터 보호를 위해 `enable_auto_snapshot=true`가 기본이며, 매일 19:00 UTC
(04:00 KST/JST)에 Lightsail 자동 스냅샷을 시작한다.

### 스냅샷 보존과 비용

Lightsail 자동 스냅샷은 **최근 7일치만 보관**하고 그보다 오래된 것은 자동으로 지워진다.
따라서 자동 스냅샷만으로는 7일 넘게 지난 시점으로 돌아갈 수 없다.

- 월 1회 수동 스냅샷을 만들고 이름 규칙을 지킨다: `orca-host-YYYYMMDD-manual`

  ```powershell
  aws lightsail create-instance-snapshot --region ap-northeast-1 `
    --instance-name orca-host-tokyo `
    --instance-snapshot-name "orca-host-$(Get-Date -Format yyyyMMdd)-manual"
  ```

- 업그레이드 전에도 같은 규칙으로 하나 더 만든다 (`-preupgrade` 접미사).
- 수동 스냅샷은 지울 때까지 남으므로 비용이 누적된다. 분기 1회 목록을 확인해 정리한다:

  ```powershell
  aws lightsail get-instance-snapshots --region ap-northeast-1 `
    --query "instanceSnapshots[].{name:name,created:createdAt,gb:sizeInGb}" --output table
  ```

- AWS Cost Explorer 에 월 예산 알림을 걸어 둔다 (Billing → Budgets, 이메일 알림).

복구 시 어느 스냅샷을 쓸지는 `docs/lightsail-plan.md` 8절의 복구 절차를 따른다.

## Remote backend (state)

### state 는 셋으로 나뉘어 있다

| 디렉터리 | 소유하는 것 | 상태 |
|---|---|---|
| `terraform/` | 첫 인스턴스 `orca-host-tokyo`, **운영 고정 IP** | IP 를 계속 소유한다. 이 state 를 destroy 하면 운영 IP 가 풀린다 |
| `terraform/migration/` | `orca-host-tokyo-v2` | 2026-11-27 부터 정지·보존 |
| `terraform/paseo-tokyo/` | `stock-chatbot-paseo-tokyo` | **현재 운영** |

셋 다 `apply` 한 PC 의 로컬 파일이다. 한 PC 에 셋이 모두 있다고 가정하지 않는다 — state 파일이
없는 디렉터리에서 `apply` 하면 Terraform 은 자원이 없다고 보고 **새로 만들려 한다.** `apply` 전에
`terraform -chdir=<디렉터리> state list` 가 비어 있지 않은지 확인한다.

> **고정 IP 주의.** 운영 IP 는 2026-11-27 에 AWS CLI 로 새 인스턴스에 옮겼다. `terraform/` state 를 가진
> PC 의 `terraform.tfvars` 에 아래 값이 없으면, 그곳의 다음 `apply` 가 운영 IP 를 옛 인스턴스로
> 되돌려 서비스가 끊긴다.
>
> ```hcl
> static_ip_target_instance_name = "stock-chatbot-paseo-tokyo"
> ```

### S3 로 모으기

state 에는 SSH 공개키·IP·리소스 ID 가 들어 있고, PC 를 잃으면 함께 사라진다. 두 곳에서 동시에
`apply` 하면 충돌해 리소스가 중복 생성된다 (`docs/stability-plan.md` 3.1). 버킷 하나에 디렉터리마다
다른 `key` 로 모은다. **`key` 가 같으면 한 state 가 다른 state 를 덮는다.**

1. `backend.tf.example` 의 주석대로 버킷을 한 번 만든다(버저닝·암호화·공개 차단).
2. 각 디렉터리의 state 파일을 **가진 PC 에서** 그 디렉터리로 `backend.tf` 를 복사하고 `key` 를 표대로 고친다.

   | 디렉터리 | `key` |
   |---|---|
   | `terraform/` | `remote_coding/terraform.tfstate` |
   | `terraform/migration/` | `remote_coding/migration/terraform.tfstate` |
   | `terraform/paseo-tokyo/` | `remote_coding/paseo-tokyo/terraform.tfstate` |

3. 옮기고 확인한다. 자원 목록이 옮기기 전과 같고 `plan` 에 뜻밖의 변경이 없어야 한다.

   ```powershell
   Copy-Item .\terraform\backend.tf.example .\terraform\paseo-tokyo\backend.tf   # key 를 고친다
   terraform -chdir=terraform/paseo-tokyo init -migrate-state
   terraform -chdir=terraform/paseo-tokyo state list
   terraform -chdir=terraform/paseo-tokyo plan
   ```

4. 확인한 뒤에만 로컬 `terraform.tfstate*` 와 저장된 `*.tfplan` 을 지운다.

잠금은 S3 네이티브 `use_lockfile = true` 로 한다 — **DynamoDB 테이블은 필요 없다.** 실행 환경의
Terraform 이 1.10 이상이어야 한다(`terraform version`). 1.10 미만이면 `dynamodb_table` 을 쓴다.

`phase=build|final`은 기존 state 호환성을 위해 유지하며 현재 두 값의 방화벽 결과는 같다.

## 도쿄 신규 배포

기본 리전이 도쿄(`ap-northeast-1`)이므로 그대로 `apply` 하면 도쿄에 인스턴스·고정 IP·키페어가
새로 만들어진다. 인스턴스는 `ap-northeast-1a` 에 놓인다(`availability_zone` 은 `<region>a` 로 유도).

다른 리전에 이미 배포한 것이 로컬 state 에 있다면, 같은 state 에서 리전만 바꿔 `apply` 하지 않는다.
provider 리전이 바뀌면 기존 리소스를 조회하지 못해 state 에서 빠지고(실물은 계정에 그대로 남는다)
새 리전에 새로 만들려 한다. 도쿄를 별개 배포로 두려면 state 를 분리한다.

```powershell
terraform -chdir=terraform workspace new tokyo
terraform -chdir=terraform apply
```

기존 배포는 `default` workspace 에 그대로 남는다. 리소스 이름 기본값은 `orca-host-tokyo`,
`orca-host-tokyo-key`, `orca-host-tokyo-ip` 라서 다른 리전의 기존 `orca-host` 계열과 콘솔에서 바로
구분된다. Lightsail 이름은 리전별로 관리되어 같은 이름을 써도 충돌하지는 않지만, 한 계정에서 두
대를 함께 볼 때를 위해 리전 접미사를 기본값으로 둔다.

새로 만든 인스턴스는 고정 IP가 새로 발급되므로, 접속 주소와 `~/.ssh/known_hosts` 는 새 IP 기준으로
쓴다. 다른 AZ가 필요하면 `aws lightsail get-regions --include-availability-zones --region ap-northeast-1`
로 확인한다.

## 용량

- `medium_3_0`(4GB): herdr + 동시 에이전트 1개 + 입주 앱 시작점
- `large_3_0`(8GB): 병렬 에이전트, 큰 빌드에 권장

번들을 바꾸면 인스턴스 교체가 발생할 수 있다. 먼저 Lightsail 수동 스냅샷과
`scripts/util/backup-host.sh` 백업(`/home/ubuntu/.config/herdr` 등)을 만들고,
`/home/ubuntu/workspace`의 커밋되지 않은 작업은 push 한다.

## 출력과 폐기

```powershell
terraform -chdir=terraform output
terraform -chdir=terraform plan

# 정말 폐기할 때만
terraform -chdir=terraform destroy
```

`herdr_access_command`는 SSH로 붙어 `show-herdr-access.sh`(서버 상태와 접속 방법)를 실행하는
명령이다. herdr 에는 페어링 URL 같은 접근 비밀이 없고 인증은 SSH 키가 전부다.

Terraform state와 `terraform.tfvars`에는 인프라 정보가 있으므로 커밋하지 않는다.
