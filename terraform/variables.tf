variable "region" {
  description = "Lightsail 리전"
  type        = string
  default     = "ap-northeast-1"
}

variable "availability_zone" {
  description = "인스턴스 AZ. 비우면 <region>a 를 쓴다. region 하위여야 한다."
  type        = string
  default     = ""

  validation {
    condition     = var.availability_zone == "" || can(regex("^[a-z]{2}-[a-z]+-[0-9][a-z]$", var.availability_zone))
    error_message = "availability_zone 은 비우거나 ap-northeast-1a 형식이어야 한다."
  }
}

variable "instance_name" {
  description = "Lightsail 인스턴스 이름"
  type        = string
  default     = "orca-host-tokyo"

  # 이 이름은 고정 IP·키페어 이름의 접두사이자 Tailscale 호스트 이름(MagicDNS)이 된다.
  validation {
    condition     = can(regex("^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$", var.instance_name))
    error_message = "instance_name 은 영문·숫자·하이픈만 쓰고(63자 이하) 하이픈으로 시작하거나 끝날 수 없다."
  }
}

variable "bundle_id" {
  description = "요금제. herdr + 단일 코딩 에이전트 + 입주 앱 최소 권장값은 4GB medium_3_0"
  type        = string
  default     = "medium_3_0"
}

variable "blueprint_id" {
  description = "OS 이미지. scripts/install/ 은 Ubuntu 24.04 이상에서만 검증했다 (lib.sh 의 SUPPORTED_UBUNTU_MIN)."
  type        = string
  default     = "ubuntu_24_04"

  # 다른 배포판 이미지로 만들면 인스턴스는 뜨지만 설치 스크립트가 첫 단계에서 멈춘다.
  # 인스턴스를 만들기 전에 여기서 거른다. (이미 만든 인스턴스의 이 값을 바꾸면 교체된다.)
  validation {
    condition     = can(regex("^ubuntu_(2[4-9]|[3-9][0-9])_04$", var.blueprint_id))
    error_message = "blueprint_id 는 ubuntu_24_04 이상의 Ubuntu LTS 이미지여야 한다 (설치 스크립트의 지원 범위)."
  }
}

variable "key_pair_name" {
  description = "Lightsail에 등록할 키페어 이름. 같은 이름이 이미 있으면 다른 이름을 사용한다."
  type        = string
  default     = "orca-host-tokyo-key"
}

variable "ssh_public_key_path" {
  description = "Lightsail에 등록할 OpenSSH 공개키 경로. ~ 는 자동으로 홈 디렉터리로 풀린다."
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "static_ip_name" {
  description = "고정 IP 이름. 비우면 <instance_name>-ip 를 쓴다."
  type        = string
  default     = ""
}

variable "allocate_static_ip" {
  description = "Create a static IP. Disable on a replacement host when reusing the production IP managed by the original state."
  type        = bool
  default     = true
}

variable "static_ip_target_instance_name" {
  description = "Attach the static IP to a replacement instance. Empty selects this state's own instance."
  type        = string
  default     = ""
}

variable "phase" {
  description = <<-EOT
    방화벽 최종 상태.
      build = 22(내 IP만) — 호스트 구축
      final = 22(내 IP만) — 평상시 비상 관리

    herdr 는 포트를 열지 않는다. 접속은 SSH(공인 22 는 내 IP만, 평소에는 Tailscale 사설망)뿐이다.
  EOT
  type        = string
  default     = "final"

  validation {
    condition     = contains(["build", "final"], var.phase)
    error_message = "phase 는 \"build\" 또는 \"final\" 이어야 한다."
  }
}

variable "my_ip" {
  description = "SSH 를 허용할 내 공인 IP. 비우면 checkip.amazonaws.com 으로 자동 감지."
  type        = string
  default     = ""

  validation {
    condition     = var.my_ip == "" || can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$", var.my_ip))
    error_message = "my_ip 는 비우거나 203.0.113.10 형식의 IPv4 주소여야 한다."
  }

  # 모양만 맞고 주소가 아닌 값(999.1.1.1)은 apply 도중 API 오류로 드러난다. 그 전에 거른다.
  validation {
    condition     = var.my_ip == "" || can(cidrhost("${var.my_ip}/32", 0))
    error_message = "my_ip 가 유효한 IPv4 주소가 아니다 (각 자리는 0~255)."
  }
}

variable "admin_cidrs" {
  description = <<-EOT
    SSH(22) 를 허용할 CIDR 목록. 비우면 my_ip 하나로 /32 규칙을 만든다.

    단일 /32 만 두면 ISP DHCP·VPN 전환·출장으로 IP 가 바뀌는 순간 잠긴다. 장애가
    난 상태에서 IP 까지 바뀌어 있으면 긴급 접속 경로가 없다
    (docs/stability-plan.md 3.2). 집·사무실처럼 고정된 곳이 둘 이상이면 여기에
    함께 적는다:

      admin_cidrs = ["203.0.113.10/32", "198.51.100.0/29"]

    근본 해결은 Tailscale SSH 다 — tailnet 안에서는 공인 방화벽과 무관하게 붙는다.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for c in var.admin_cidrs : can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}/[0-9]{1,2}$", c))
    ])
    error_message = "admin_cidrs 의 각 항목은 203.0.113.10/32 형식이어야 한다."
  }

  validation {
    condition     = !contains(var.admin_cidrs, "0.0.0.0/0")
    error_message = "admin_cidrs 에 0.0.0.0/0 은 둘 수 없다. SSH 를 인터넷 전체에 여는 것이다."
  }

  # 0.0.0.0/0 만 막으면 0.0.0.0/1 + 128.0.0.0/1 처럼 쪼갠 값이 그대로 통과한다. 관리자 접속
  # 위치는 /16 보다 넓을 이유가 없다 — 그보다 넓은 대역은 사실상 인터넷 공개다.
  validation {
    condition = alltrue([
      for c in var.admin_cidrs : can(cidrhost(c, 0)) && try(tonumber(split("/", c)[1]) >= 16, false)
    ])
    error_message = "admin_cidrs 의 각 항목은 유효한 IPv4 CIDR 이고 /16 이상으로 좁아야 한다 (예: 203.0.113.10/32)."
  }
}

variable "enable_public_web" {
  description = "이 호스트에 입주한 앱이 공개 웹을 서비스할 때만 HTTP/HTTPS(80/443)를 허용한다. 앱 내부 포트는 열지 않으며, 유효한 DNS와 리버스 프록시가 준비된 뒤에만 켠다."
  type        = bool
  default     = false
}

variable "enable_auto_snapshot" {
  description = "영속 앱 데이터 보호를 위한 Lightsail 일일 자동 스냅샷 활성화 여부."
  type        = bool
  default     = true
}

variable "auto_snapshot_time" {
  description = <<-EOT
    자동 스냅샷 시작 시각(UTC 정시). 기본 19:00 UTC는 04:00 KST/JST다.

    **입주 앱과의 계약.** 입주 앱은 자기 데이터 백업을 이 시각보다 앞에 끝내도록
    잡는다(현재 stock_chatbot 은 18:00 UTC). 호스트 타임존은 UTC 고정이므로
    (.env 의 HOST_TIMEZONE) 앱의 cron 시각도 UTC 로 읽힌다.
    이 값을 바꾸면 입주 앱 저장소의 백업 시각도 함께 옮긴다.
  EOT
  type        = string
  default     = "19:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):00$", var.auto_snapshot_time))
    error_message = "auto_snapshot_time은 UTC 정시 HH:00 형식이어야 한다."
  }
}

variable "tags" {
  description = <<-EOT
    태그를 지원하는 모든 리소스에 붙일 기본 태그. provider 의 default_tags 로 들어가며
    Project 는 instance_name 으로 자동으로 채워진다. 고정 IP 처럼 태그 인자가 없는
    리소스에는 적용되지 않는다.
  EOT
  type        = map(string)
  default = {
    ManagedBy = "terraform"
  }
}
