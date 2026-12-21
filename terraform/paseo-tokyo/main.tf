# Replacement host only. The production static IP remains separately owned.
terraform {
  required_version = ">= 1.5.0, < 2.0.0"
}

variable "ssh_public_key_path" {
  type = string
}

module "host" {
  source               = "../"
  instance_name        = "stock-chatbot-paseo-tokyo"
  key_pair_name        = "stock-chatbot-paseo-tokyo-key"
  allocate_static_ip   = false
  region               = "ap-northeast-1"
  availability_zone    = "ap-northeast-1a"
  bundle_id            = "medium_3_0"
  blueprint_id         = "ubuntu_24_04"
  ssh_public_key_path  = var.ssh_public_key_path
  phase                = "final"
  enable_public_web    = true
  enable_auto_snapshot = true
  auto_snapshot_time   = "19:00"
}

output "public_ip" {
  value = module.host.static_ip
}
output "instance_name" {
  value = module.host.instance_name
}

# scripts/util/ (provision-host.sh · sync-host.sh)가 TERRAFORM_DIR 의 output 으로 읽는 값.
# 이 디렉터리를 TERRAFORM_DIR 로 지정해도 같은 스크립트가 그대로 돌게 최상위 모듈과 이름을 맞춘다.
# 주의: static_ip 는 이 인스턴스 자신의 공인 IP 다. 운영 고정 IP 를 CLI 로 이 인스턴스에 붙인
# 뒤에는 `terraform apply -refresh-only` 로 state 를 맞춰야 그 주소가 나온다.
output "static_ip" {
  value = module.host.static_ip
}
output "region" {
  value = module.host.region
}
output "availability_zone" {
  value = module.host.availability_zone
}
output "auto_snapshot_time_utc" {
  value = module.host.auto_snapshot_time_utc
}
output "public_web_enabled" {
  value = module.host.public_web_enabled
}
