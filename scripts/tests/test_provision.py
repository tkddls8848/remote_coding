"""Offline orchestration/guard regressions. No AWS, SSH or package installs.

External commands (terraform, aws, ssh, scp, ssh-keygen) are replaced by fakes on PATH,
so these tests exercise the real scripts' control flow without touching any host.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash")
if os.name == "nt":
    BASH = r"C:\Program Files\Git\bin\bash.exe"

FAKE_TERRAFORM = r'''#!/usr/bin/env bash
# Fake terraform: records calls, replays a canned plan, serves outputs.
case "${1:-}" in -chdir=*) shift ;; esac
cmd="${1:-}"; shift || true
echo "terraform $cmd" >> "$FAKE_LOG"
case "$cmd" in
    init)  exit 0 ;;
    plan)  echo "PLAN_CALLED"; exit 0 ;;
    show)  printf '%s\n' "$FAKE_PLAN_TEXT"; exit 0 ;;
    apply) echo "APPLY_CALLED"; exit 0 ;;
    output)
        case "${!#}" in
            static_ip) printf '203.0.113.10' ;;
            instance_name) printf 'test-host' ;;
            region) printf 'ap-northeast-1' ;;
            auto_snapshot_time_utc) printf '19:00' ;;
        esac
        exit 0 ;;
esac
exit 0
'''

FAKE_AWS = r'''#!/usr/bin/env bash
echo "aws $*" >> "$FAKE_LOG"
case "$1 ${2:-}" in
    "sts get-caller-identity") exit 0 ;;
    "configure export-credentials") exit 0 ;;
esac
exit 1
'''

FAKE_SSH = r'''#!/usr/bin/env bash
echo "ssh" >> "$FAKE_LOG"
printf '%s\n' "${!#}" >> "$FAKE_LOG.cmds"     # the remote command
if [ "${FAKE_SSH_MODE:-ok}" = changed ]; then
    echo "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @" >&2
    exit 255
fi
case "${!#}" in
    *"systemctl cat paseo-server.service"*) echo "${FAKE_AGENT_SERVER-paseo}" ;;
esac
exit 0
'''

FAKE_SCP = r'''#!/usr/bin/env bash
echo "scp" >> "$FAKE_LOG"
# Keep a copy of the generated host .env so the test can inspect it.
args=("$@")
last="${args[$((${#args[@]} - 1))]}"
case "$last" in
    */.env) cp "${args[$((${#args[@]} - 2))]}" "$FAKE_CAPTURE" ;;
esac
exit 0
'''

FAKE_SSH_KEYGEN = r'''#!/usr/bin/env bash
echo "ssh-keygen $*" >> "$FAKE_LOG"
exit 0
'''


class ProvisionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.scripts = self.root / "scripts"
        for name in ("util", "install"):
            (self.scripts / name).mkdir(parents=True)
        self.env = dict(os.environ, HOME=str(self.root), RETRY_BASE_DELAY="0")
        # Local operator settings must not leak into the scripts under test.
        for name in list(self.env):
            if name.startswith(("AGENT_", "ORCA_", "PASEO_", "STOCK_CHATBOT_", "TERRAFORM_DIR",
                                "ALERT_", "REPOS", "HERDR_", "TAILSCALE_HOSTNAME", "SSH_KEY",
                                "STATIC_IP", "AUTO_REBOOT", "NODE_MAJOR", "CODEX_", "CLAUDE_CODE_")):
                del self.env[name]

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, content):
        path = self.scripts / name
        path.write_text(content, encoding="utf-8", newline="\n")

    def run_script(self, name, *args):
        return subprocess.run([BASH, str(self.scripts / name), *args],
                              env=self.env, capture_output=True, text=True, encoding="utf-8",
                              stdin=subprocess.DEVNULL)

    def bash(self, code):
        """Run a snippet with the real lib.sh sourced from the temp root (no .env there)."""
        shutil.copy(ROOT / "scripts/util/lib.sh", self.scripts / "util")
        return subprocess.run([BASH, "-c", '. "$1"; shift; eval "$1"', "bash",
                               str(self.scripts / "util/lib.sh"), code],
                              env=self.env, capture_output=True, text=True, encoding="utf-8",
                              stdin=subprocess.DEVNULL)

    # --- static checks -------------------------------------------------------

    def test_all_shell_syntax(self):
        paths = list((ROOT / "scripts").rglob("*.sh")) + list((ROOT / "gpu-art").rglob("*.sh"))
        self.assertGreater(len(paths), 20)
        for path in paths:
            result = subprocess.run([BASH, "-n", str(path)], capture_output=True, text=True, encoding="utf-8")
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")

    def test_shell_scripts_use_lf_line_endings(self):
        # A CRLF shebang reads as `bash\r` on the server and the script does not start.
        for path in list((ROOT / "scripts").rglob("*.sh")) + list((ROOT / "gpu-art").rglob("*.sh")):
            self.assertNotIn(b"\r\n", path.read_bytes(), str(path))

    def test_no_installer_pipes_a_download_into_a_root_shell(self):
        # `curl ... | sudo bash` runs whatever the network returned as root.
        for path in (ROOT / "scripts").rglob("*.sh"):
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                self.assertNotRegex(line, r"curl[^|#]*\|\s*sudo\s+(-E\s+)?(ba)?sh\b", f"{path}:{number}")

    def test_weak_default_password_is_gone(self):
        text = (ROOT / ".env.example").read_text(encoding="utf-8")
        self.assertNotRegex(text, r"(?m)^AGENT_USER_PASSWORD=ubuntu\s*$")
        self.assertNotIn("AGENT_USER_PASSWORD=ubuntu", (ROOT / "scripts/util/lib.sh").read_text(encoding="utf-8"))

    def test_terraform_is_formatted(self):
        terraform = shutil.which("terraform")
        if not terraform:
            self.skipTest("terraform not installed")
        result = subprocess.run([terraform, "fmt", "-check", "-recursive", str(ROOT / "terraform")],
                                capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # --- lib.sh policy helpers ----------------------------------------------

    def test_version_strings_are_validated(self):
        result = self.bash(r'''
            for v in latest stable 1.2.3 v0.9.5 0.1.90-beta.1; do valid_version "$v" || echo "REJECTED:$v"; done
            for v in "" 1.2 "1.2.3 --foo" "x; rm -rf /" "git+https://example.com/x" "../x" '$(id)'; do
                valid_version "$v" && echo "ACCEPTED:$v"
            done
            true
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "")

    def password_action(self, sudo, password, lock="1"):
        self.env.update(AGENT_SUDO=sudo, AGENT_USER_PASSWORD=password, AGENT_USER_PASSWORD_LOCK=lock)
        return self.bash("agent_password_action")

    def test_empty_password_locks_the_account(self):
        result = self.password_action("nopasswd", "")
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "lock"))

    def test_weak_password_is_never_set(self):
        for weak in ("ubuntu", "12345", "short-password"):
            result = self.password_action("nopasswd", weak)
            self.assertEqual((result.returncode, result.stdout.strip()), (0, "lock"), weak)
            self.assertNotIn(weak, result.stdout + result.stderr)

    def test_weak_password_stops_when_sudo_depends_on_it(self):
        result = self.password_action("password", "ubuntu")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("set", result.stdout)

    def test_strong_password_is_set_and_lock_can_be_disabled(self):
        result = self.password_action("nopasswd", "a-long-random-passphrase-0123")
        self.assertEqual(result.stdout.strip(), "set")
        result = self.password_action("nopasswd", "", lock="0")
        self.assertEqual(result.stdout.strip(), "keep")
        result = self.password_action("password", "")
        self.assertEqual(result.stdout.strip(), "keep")

    def test_legacy_password_name_gets_the_same_policy(self):
        self.env.update(AGENT_SUDO="nopasswd", ORCA_SERVICE_PASSWORD="ubuntu")
        result = self.bash("agent_password_action")
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "lock"))

    def test_unexpected_listeners(self):
        result = self.bash(r'''
            printf '%s\n' \
                "LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:*" \
                "LISTEN 0 128 0.0.0.0:22 0.0.0.0:*" \
                "LISTEN 0 128 [::]:22 [::]:*" \
                "LISTEN 0 511 127.0.0.1:6767 0.0.0.0:*" \
                "LISTEN 0 4096 [::1]:6767 [::]:*" \
                "LISTEN 0 4096 100.101.102.103:443 0.0.0.0:*" \
                "LISTEN 0 4096 [fd7a:115c:a1e0::1234]:443 [::]:*" \
                "LISTEN 0 4096 10.0.0.5:443 0.0.0.0:*" \
                "LISTEN 0 511 *:8788 *:*" \
                "LISTEN 0 511 0.0.0.0:8188 0.0.0.0:*" \
                "LISTEN 0 511 100.128.0.1:9000 0.0.0.0:*" \
                | unexpected_listeners "22 80 443"
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)
        # 100.128.0.1 is outside Tailscale's 100.64.0.0/10 and must not be treated as private.
        self.assertEqual(result.stdout.split(), ["*:8788", "0.0.0.0:8188", "100.128.0.1:9000"])

    def test_loopback_only_listener_reports_nothing(self):
        result = self.bash(r'''
            printf '%s\n' "LISTEN 0 511 127.0.0.1:6767 0.0.0.0:*" | unexpected_listeners ""
        ''')
        self.assertEqual((result.returncode, result.stdout.strip()), (0, ""))

    # --- remote setup order ---------------------------------------------------

    def setup_fixture(self, failing="", security="echo security\n"):
        shutil.copy(ROOT / "scripts/util/setup-stock-host.sh", self.scripts / "util")
        self.write("util/lib.sh", '''set -euo pipefail
UTIL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(dirname "$UTIL_DIR")"
AGENT_USER=ubuntu
AGENT_SUDO=nopasswd
AGENT_SERVER=paseo
die() { echo "$*" >&2; exit 1; }
ok() { :; }
warn() { echo "WARN $*" >&2; }
systemctl() { return 1; }
sudo() { return 0; }
agent_home() { echo /home/ubuntu; }
as_agent() { return 0; }
''')
        self.stages = ["01-host-base", "02-agent-cli", "03-private-network",
                       "04-herdr-server", "06-vscode-remote", "09-host-hardening",
                       "04-paseo-server", "08-stock-chatbot", "07-monitoring"]
        for name in self.stages:
            self.write("install/" + name + ".sh",
                       f'echo {name}\n' + ("exit 23\n" if name == failing else ""))
        self.write("util/verify-stock-host.sh", 'echo "verified skip_security=${VERIFY_SKIP_SECURITY:-0}"\n')
        self.write("util/verify-security.sh", security)

    def test_complete_setup_order(self):
        self.setup_fixture()
        result = self.run_script("util/setup-stock-host.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(),
                         self.stages + ["verified skip_security=1", "security"])

    def test_sshd_policy_is_applied_after_keys_are_registered(self):
        # Disabling password login before a public key exists would lock the host.
        self.setup_fixture()
        self.assertLess(self.stages.index("06-vscode-remote"), self.stages.index("09-host-hardening"))

    def test_install_failure_prevents_start_and_success(self):
        self.setup_fixture("04-paseo-server")
        result = self.run_script("util/setup-stock-host.sh")
        self.assertEqual(result.returncode, 23)
        self.assertNotIn("08-stock-chatbot", result.stdout)
        self.assertNotIn("verified", result.stdout)

    def test_hardening_failure_stops_before_services(self):
        self.setup_fixture("09-host-hardening")
        result = self.run_script("util/setup-stock-host.sh")
        self.assertEqual(result.returncode, 23)
        self.assertNotIn("04-paseo-server", result.stdout)

    def test_security_baseline_failure_is_loud_but_not_fatal(self):
        self.setup_fixture(security="echo security\nexit 1\n")
        result = self.run_script("util/setup-stock-host.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARN", result.stderr)

    # --- application checkout guards ---------------------------------------

    def app_fixture(self, dirty=False, origin="https://github.com/tkddls8848/stock_chatbot.git"):
        shutil.copy(ROOT / "scripts/install/08-stock-chatbot.sh", self.scripts / "install")
        self.write("util/lib.sh", '''set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AGENT_USER=ubuntu
die() { echo "$*" >&2; exit 1; }
sudo() { return 0; }
git() { return 0; }
as_agent() {
    case "$*" in
        *"remote get-url"*) echo "$TEST_ORIGIN" ;;
        *"status --porcelain"*) printf '%s' "$TEST_DIRTY" ;;
        *"branch --show-current"*) echo main ;;
        *) echo UNEXPECTED_MUTATION; exit 99 ;;
    esac
}
''')
        self.env.update(TEST_ORIGIN=origin, TEST_DIRTY=" M app.py" if dirty else "")

    def test_dirty_application_is_not_updated(self):
        self.app_fixture(dirty=True)
        result = self.run_script("install/08-stock-chatbot.sh")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("UNEXPECTED_MUTATION", result.stdout)

    def test_wrong_repository_is_not_updated(self):
        self.app_fixture(origin="https://github.com/other/repo.git")
        result = self.run_script("install/08-stock-chatbot.sh")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("UNEXPECTED_MUTATION", result.stdout)

    def test_repository_trust_boundary_must_be_declared(self):
        for name in ("lib.sh",):
            shutil.copy(ROOT / "scripts/util" / name, self.scripts / "util")
        shutil.copy(ROOT / "scripts/install/05-repos.sh", self.scripts / "install")
        for value in (None, "", "   "):
            self.env.pop("REPOS", None)
            if value is not None:
                self.env["REPOS"] = value
            result = self.run_script("install/05-repos.sh")
            self.assertEqual(result.returncode, 1, repr(value))
            self.assertIn("REPOS", result.stderr)

    # --- local provisioning ---------------------------------------------------

    def test_missing_app_env_stops_before_terraform(self):
        for name in ("provision-host.sh", "lib.sh"):
            shutil.copy(ROOT / "scripts/util" / name, self.scripts / "util")
        (self.root / "terraform").mkdir()
        # Hide every external command behind sentinels after library loading.
        with (self.scripts / "util/lib.sh").open("a", encoding="utf-8") as file:
            file.write('\nneed() { :; }\n')
        self.env.pop("STOCK_CHATBOT_ENV_FILE", None)
        result = self.run_script("util/provision-host.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("STOCK_CHATBOT_ENV_FILE", result.stderr)
        self.assertNotIn("terraform apply", result.stdout)

    def provision_fixture(self, plan_text):
        for name in ("provision-host.sh", "sync-host.sh", "lib.sh"):
            shutil.copy(ROOT / "scripts/util" / name, self.scripts / "util")
        terraform_dir = self.root / "terraform"
        terraform_dir.mkdir()
        key = self.root / "id_test"
        key.write_text("private\n", encoding="utf-8", newline="\n")
        (self.root / "id_test.pub").write_text("ssh-ed25519 AAAA test\n", encoding="utf-8", newline="\n")
        (terraform_dir / "terraform.tfvars").write_text(
            f'ssh_public_key_path = "{key.as_posix()}.pub"\n', encoding="utf-8", newline="\n")
        (self.root / ".env").write_text("", encoding="utf-8", newline="\n")
        fake_bin = self.root / "fakebin"
        fake_bin.mkdir()
        for name, body in (("terraform", FAKE_TERRAFORM), ("aws", FAKE_AWS), ("ssh", FAKE_SSH),
                           ("scp", FAKE_SCP), ("ssh-keygen", FAKE_SSH_KEYGEN)):
            path = fake_bin / name
            path.write_text(body, encoding="utf-8", newline="\n")
            path.chmod(0o755)
        # PATH order is not ours to control (Git Bash puts /usr/bin first, where the real ssh
        # lives), so the fakes are bound as shell functions in the copied lib.sh. Every script
        # under test sources that file, including the child sync-host.sh.
        with (self.scripts / "util/lib.sh").open("a", encoding="utf-8", newline="\n") as file:
            for name in ("terraform", "aws", "ssh", "scp", "ssh-keygen"):
                file.write(f'\n{name}() {{ bash "$FAKE_BIN/{name}" "$@"; }}\n')
        self.log = self.root / "calls.log"
        self.capture = self.root / "captured.env"
        self.env.update(FAKE_BIN=fake_bin.as_posix(),
                        FAKE_LOG=self.log.as_posix(), FAKE_CAPTURE=self.capture.as_posix(),
                        FAKE_PLAN_TEXT=plan_text, AWS_ACCESS_KEY_ID="test")

    def calls(self):
        return self.log.read_text(encoding="utf-8").splitlines() if self.log.exists() else []

    def remote_commands(self):
        path = Path(str(self.log) + ".cmds")
        return path.read_text(encoding="utf-8") if path.exists() else ""

    REPLACE_PLAN = ("  # aws_lightsail_instance.orca must be replaced\n"
                    "Plan: 1 to add, 0 to change, 1 to destroy.")
    CREATE_PLAN = ("  # aws_lightsail_instance.orca will be created\n"
                   "Plan: 3 to add, 0 to change, 0 to destroy.")

    # The provider cannot update firewall rules in place, so every admin-IP change shows up
    # as a replacement of this stateless resource. It must not need --allow-destroy.
    FIREWALL_PLAN = ("  # aws_lightsail_instance_public_ports.orca must be replaced\n"
                     "Plan: 1 to add, 0 to change, 1 to destroy.")
    MIXED_PLAN = ("  # module.host.aws_lightsail_instance_public_ports.orca must be replaced\n"
                  "  # module.host.aws_lightsail_static_ip.orca[0] will be destroyed\n"
                  "Plan: 1 to add, 0 to change, 2 to destroy.")
    UNREADABLE_DESTROY_PLAN = "Plan: 0 to add, 0 to change, 1 to destroy."

    def test_firewall_rule_replacement_is_routine(self):
        self.provision_fixture(self.FIREWALL_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("terraform apply", self.calls())

    def test_static_ip_loss_is_blocked_even_next_to_routine_changes(self):
        self.provision_fixture(self.MIXED_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("aws_lightsail_static_ip.orca", result.stderr)
        self.assertNotIn("public_ports", result.stderr)
        self.assertNotIn("terraform apply", self.calls())

    def test_destroy_that_cannot_be_itemised_is_blocked(self):
        self.provision_fixture(self.UNREADABLE_DESTROY_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("terraform apply", self.calls())

    def test_destroying_plan_is_not_applied(self):
        self.provision_fixture(self.REPLACE_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--allow-destroy", result.stderr)
        self.assertIn("must be replaced", result.stderr)
        self.assertNotIn("terraform apply", self.calls())
        self.assertNotIn("ssh", self.calls())
        self.assertEqual(list((self.root / "terraform").glob("*.tfplan")), [])

    def test_destroying_plan_needs_explicit_flag(self):
        self.provision_fixture(self.REPLACE_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y", "--allow-destroy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("terraform apply", self.calls())

    def test_plan_is_not_applied_without_confirmation(self):
        self.provision_fixture(self.CREATE_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only")   # no -y, no TTY
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("terraform apply", self.calls())

    def test_create_plan_applies_and_syncs(self):
        self.provision_fixture(self.CREATE_PLAN)
        result = self.run_script("util/provision-host.sh", "--infra-only", "-y")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertLess(calls.index("terraform plan"), calls.index("terraform apply"))
        self.assertIn("scp", calls)
        self.assertEqual(list((self.root / "terraform").glob("*.tfplan")), [])

    def test_changed_host_key_is_not_silently_accepted(self):
        self.provision_fixture("")
        self.env["FAKE_SSH_MODE"] = "changed"
        result = self.run_script("util/provision-host.sh", "--infra-only", "--skip-apply", "--ssh-wait", "2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--reset-host-key", result.stderr)
        self.assertFalse(any(call.startswith("ssh-keygen -R") for call in self.calls()))
        self.assertNotIn("scp", self.calls())

    def test_changed_host_key_reset_requires_the_flag(self):
        self.provision_fixture("")
        self.env["FAKE_SSH_MODE"] = "changed"
        result = self.run_script("util/provision-host.sh", "--infra-only", "--skip-apply",
                                 "--reset-host-key", "--ssh-wait", "2")
        # The fake server keeps presenting a changed key, so the run still fails -
        # but only after one deliberate reset, never in a loop.
        self.assertNotEqual(result.returncode, 0)
        resets = [call for call in self.calls() if call.startswith("ssh-keygen -R")]
        self.assertEqual(len(resets), 1)
        self.assertNotIn("scp", self.calls())

    def test_host_only_reapplies_baseline_without_touching_the_app(self):
        self.provision_fixture("")
        result = self.run_script("util/provision-host.sh", "--skip-apply", "--host-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = self.remote_commands()
        self.assertIn("apply-host-baseline.sh", commands)
        # No app redeploy, no app secrets, no local Paseo registration.
        self.assertNotIn("setup-stock-host.sh", commands)
        self.assertNotIn(".stock-chatbot.env", commands)
        # The server kind found on the host is what the synced .env declares.
        self.assertIn("AGENT_SERVER=paseo", self.capture.read_text(encoding="utf-8"))

    def test_host_only_refuses_a_host_without_an_agent_server(self):
        self.provision_fixture("")
        self.env["FAKE_AGENT_SERVER"] = ""
        result = self.run_script("util/provision-host.sh", "--skip-apply", "--host-only")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("scp", self.calls())

    def test_host_baseline_skips_app_and_cli_installers(self):
        shutil.copy(ROOT / "scripts/util/apply-host-baseline.sh", self.scripts / "util")
        self.write("util/lib.sh", '''set -euo pipefail
UTIL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(dirname "$UTIL_DIR")"
AGENT_SERVER=paseo
die() { echo "$*" >&2; exit 1; }
ok() { :; }
warn() { echo "WARN $*" >&2; }
systemctl() { case "$*" in *paseo-server*) return 0 ;; *) return 1 ;; esac; }
''')
        for name in ("01-host-base", "02-agent-cli", "03-private-network", "04-herdr-server",
                     "04-paseo-server", "05-repos", "06-vscode-remote", "07-monitoring",
                     "08-stock-chatbot", "09-host-hardening"):
            self.write("install/" + name + ".sh", f'echo "{name} $*"\n')
        self.write("util/verify-security.sh", "echo security\n")
        result = self.run_script("util/apply-host-baseline.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(),
                         ["01-host-base ", "04-herdr-server --account-only", "09-host-hardening ",
                          "04-paseo-server ", "07-monitoring ", "security"])

    def test_synced_env_is_quoted_and_carries_no_local_secrets(self):
        self.provision_fixture("")
        hostile = 'https://hooks.example/x"; touch PWNED; $(touch PWNED2) `touch PWNED3`'
        self.env.update(ALERT_WEBHOOK=hostile, RUNPOD_API_KEY="rp_local_only_secret",
                        STOCK_CHATBOT_ENV_FILE="/local/only/path.env")
        result = self.run_script("util/provision-host.sh", "--infra-only", "--skip-apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.capture.read_text(encoding="utf-8")
        self.assertNotIn("rp_local_only_secret", text)
        self.assertNotIn("STOCK_CHATBOT_ENV_FILE", text)
        self.assertIn("AGENT_USER_PASSWORD_LOCK=", text)
        # Sourcing the file on the server must yield the literal value and run nothing.
        work = self.root / "sourcing"
        work.mkdir()
        sourced = subprocess.run([BASH, "-c", '. "$1"; printf "%s" "$ALERT_WEBHOOK"', "bash",
                                  self.capture.as_posix()],
                                 cwd=work, capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(sourced.returncode, 0, sourced.stderr)
        self.assertEqual(sourced.stdout, hostile)
        self.assertEqual(list(work.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
