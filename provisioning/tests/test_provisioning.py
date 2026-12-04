import base64
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from ansible.errors import AnsibleFilterError
import yaml
from jinja2 import Environment, FileSystemLoader, StrictUndefined


ROOT = Path(__file__).resolve().parents[1]


def load_script(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "files" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


storage = load_script("storage-guard")
network = load_script("network-preflight")
host = load_script("host-preflight")
checkout_guard = load_script("checkout-guard")
operator_paths_spec = importlib.util.spec_from_file_location(
    "operator_paths", ROOT / "filter_plugins/operator_paths.py")
operator_paths = importlib.util.module_from_spec(operator_paths_spec)
operator_paths_spec.loader.exec_module(operator_paths)
UUID = "02f61d5e-92cb-4f9c-a781-099d97795020"


class MiseIsolationTests(unittest.TestCase):
    def test_workspace_ceiling_excludes_repository_tasks(self):
        project = next(yaml.safe_load_all((ROOT / ".project.yaml").read_text()))
        ceiling = project["devcontainer"]["environment"]["MISE_CEILING_PATHS"]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            checkout = root / "checkout"
            workspace = checkout / "provisioning"
            parent_tasks = checkout / ".mise" / "tasks"
            local_tasks = workspace / ".mise" / "tasks"
            parent_tasks.mkdir(parents=True)
            local_tasks.mkdir(parents=True)
            (parent_tasks / "repository.toml").write_text('[repository-task]\nrun = "true"\n')
            (local_tasks / "local.toml").write_text('[local-task]\nrun = "true"\n')
            env = os.environ.copy()
            env.update({
                "HOME": str(root),
                "MISE_CONFIG_DIR": str(root / "config"),
                "MISE_STATE_DIR": str(root / "state"),
                "MISE_CACHE_DIR": str(root / "cache"),
                "MISE_OFFLINE": "true",
                "MISE_IGNORED_CONFIG_PATHS": "",
                "MISE_TRUSTED_CONFIG_PATHS": str(checkout),
                "MISE_CEILING_PATHS": ceiling.replace("${containerWorkspaceFolder}", str(workspace)),
            })
            result = subprocess.run(
                ["mise", "tasks", "ls", "--json"], cwd=workspace, env=env,
                check=True, capture_output=True, text=True,
            )
            names = {task["name"] for task in json.loads(result.stdout)}
            self.assertIn("local-task", names)
            self.assertNotIn("repository-task", names)


class OperatorPathTests(unittest.TestCase):
    def test_operator_paths_resolve_from_config_root_and_reject_escape(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "config"
            deployment = root / "deployment"
            ssh = root / "ssh"
            deployment.mkdir(parents=True)
            ssh.mkdir()
            app_input = deployment / "auth-accounts.json"
            app_input.write_text('{"accounts":[]}')
            key = ssh / "recipe-db-pi"
            key.write_text("synthetic private key")

            self.assertEqual(operator_paths._resolve_operator_path(
                "ssh/recipe-db-pi", root), str(key))
            self.assertEqual(operator_paths._resolve_operator_path(
                str(key), root), str(key))
            self.assertEqual(operator_paths._resolve_operator_path(
                "deployment/auth-accounts.json", root, "deployment"), str(app_input))
            for path in ("../outside", "deployment/nested/auth-accounts.json",
                         "deployment/missing.json"):
                with self.subTest(path=path), self.assertRaises(AnsibleFilterError):
                    operator_paths._resolve_operator_path(path, root, "deployment")
            outside = Path(temporary) / "outside.json"
            outside.write_text("not a private input")
            (deployment / "escape.json").symlink_to(outside)
            with self.assertRaises(AnsibleFilterError):
                operator_paths._resolve_operator_path(
                    "deployment/escape.json", root, "deployment")


class CheckoutTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.checkout = root / "checkout"
        self.checkout.mkdir()
        self.state = root / "maintenance/backup-state.json"
        self.state.parent.mkdir()
        self.proc = root / "proc"
        self.proc.mkdir()
        parent = self.proc / str(os.getppid())
        parent.mkdir()
        (parent / "stat").write_text(f"{parent.name} (ansible) S" + " 0" * 18 + " 1234\n")
        self.revision = "a" * 40

    def validate(self, holder=""):
        checkout_guard.validate(self.revision, holder, self.checkout, self.state, self.proc)

    def test_scoped_maintenance_update_requires_exact_holder_and_pinned_revision(self):
        self.state.write_text('{"backupId":"backup-1-2","status":"captured","phase":"captured"}')
        with self.assertRaisesRegex(ValueError, "exact holder"):
            self.validate()
        with self.assertRaisesRegex(ValueError, "exact holder"):
            self.validate("backup-1-3")
        self.validate("backup-1-2")
        self.state.write_text(
            '{"backupId":"backup-1-2","status":"candidate-staged","toolingRevision":"' + "b" * 40 + '"}'
        )
        with self.assertRaisesRegex(ValueError, "recorded tooling"):
            self.validate("backup-1-2")

    def test_active_checkout_process_refuses_update(self):
        process = self.proc / "999999"
        process.mkdir()
        (process / "cwd").symlink_to(self.checkout)
        (process / "cmdline").write_bytes(b"bash\0")
        with self.assertRaisesRegex(ValueError, "process is using"):
            self.validate()
        (process / "cwd").unlink()
        (process / "cwd").symlink_to(self.proc)
        (process / "cmdline").write_bytes(
            b"bash\0" + str(self.checkout / ".scripts/production-k3d.sh").encode() + b"\0"
        )
        with self.assertRaisesRegex(ValueError, "process is using"):
            self.validate()
        (process / "cmdline").write_bytes(b"unrelated-command\0")
        self.validate()

    def test_dangling_state_symlink_and_invalid_revision_are_refused(self):
        self.state.symlink_to(self.proc / "missing")
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.validate()
        self.state.unlink()
        self.revision = "main"
        with self.assertRaisesRegex(ValueError, "immutable"):
            self.validate()

    def test_git_mutation_holds_shared_lock_after_validation(self):
        config = {"stateDirectory": str(self.state.parent.parent)}
        backup = load_script("backup-upload")

        def mutate(arguments, check, pass_fds):
            self.assertEqual(len(pass_fds), 1)
            with self.assertRaises(backup.BackupError):
                backup.acquire_run_lock(config)
            return subprocess.CompletedProcess(arguments, 0)

        with patch.object(checkout_guard.subprocess, "run", side_effect=mutate):
            self.assertEqual(checkout_guard.guarded_git(
                ["--version"], self.revision, "", self.checkout, self.state, self.proc), 0)
        descriptor = backup.acquire_run_lock(config)
        self.addCleanup(os.close, descriptor)
        with patch.object(checkout_guard.subprocess, "run") as git:
            with self.assertRaises(BlockingIOError):
                checkout_guard.guarded_git(
                    ["--version"], self.revision, "", self.checkout, self.state, self.proc)
            git.assert_not_called()

    def test_operation_start_after_initial_guard_prevents_git_mutation(self):
        self.validate()
        marker = self.state.parent.parent / "release-command.json"
        marker.write_text('{"holder":"backup-1-2","token":"test"}')
        with patch.object(checkout_guard.subprocess, "run") as git:
            with self.assertRaisesRegex(ValueError, "stop the workstation"):
                checkout_guard.guarded_git(
                    ["checkout", self.revision], self.revision, "",
                    self.checkout, self.state, self.proc)
            git.assert_not_called()

    def test_git_child_retains_exclusion_after_guard_descriptor_closes(self):
        backup = load_script("backup-upload")
        config = {"stateDirectory": str(self.state.parent.parent)}
        children = []

        def detached_child(arguments, check, pass_fds=()):
            children.append(subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(60)"], pass_fds=pass_fds,
            ))
            return subprocess.CompletedProcess(arguments, 0)

        try:
            with patch.object(checkout_guard.subprocess, "run", side_effect=detached_child):
                checkout_guard.guarded_git(
                    ["--version"], self.revision, "", self.checkout, self.state, self.proc)
            with self.assertRaises(backup.BackupError):
                backup.acquire_run_lock(config)
        finally:
            for child in children:
                child.terminate()
                child.wait(timeout=10)
        descriptor = backup.acquire_run_lock(config)
        os.close(descriptor)

    def test_overlapping_ansible_tasks_cannot_interleave_between_git_calls(self):
        second = self.proc / "999998"
        second.mkdir()
        (second / "stat").write_text("999998 (ansible) S" + " 0" * 18 + " 5678\n")
        with patch.object(checkout_guard.subprocess, "run",
                          return_value=subprocess.CompletedProcess([], 0)) as git:
            checkout_guard.guarded_git(
                ["--version"], self.revision, "", self.checkout, self.state, self.proc)
            with patch.object(checkout_guard.os, "getppid", return_value=999998):
                with self.assertRaisesRegex(ValueError, "another Ansible checkout task"):
                    checkout_guard.guarded_git(
                        ["checkout", self.revision], self.revision, "",
                        self.checkout, self.state, self.proc)
            self.assertEqual(git.call_count, 1)
            (self.proc / str(os.getppid()) / "stat").unlink()
            with patch.object(checkout_guard.os, "getppid", return_value=999998):
                checkout_guard.guarded_git(
                    ["checkout", self.revision], self.revision, "",
                    self.checkout, self.state, self.proc)
            self.assertEqual(git.call_count, 2)


class StorageTests(unittest.TestCase):
    def setUp(self):
        self.mounts = [{"uuid": UUID, "fstype": "ext4", "source": "/dev/sda2"} for _ in range(5)]
        self.devices = [{"name": "sda", "tran": "usb", "children": [{"name": "sda2"}]}]

    def test_correct_usb_root(self):
        storage.validate_identity(UUID, "/srv/recipe-db", self.mounts, self.devices)

    def test_wrong_or_missing_uuid(self):
        for value in ("", "REPLACE-ME", "11111111-1111-1111-1111-111111111111"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                storage.validate_identity(value, "/srv/recipe-db", self.mounts, self.devices)

    def test_every_runtime_path_must_match(self):
        for index in range(5):
            with self.subTest(index=index):
                mounts = [entry.copy() for entry in self.mounts]
                mounts[index]["uuid"] = "different"
                with self.assertRaises(ValueError):
                    storage.validate_identity(UUID, "/srv/recipe-db", mounts, self.devices)

    def test_no_non_usb_or_wrong_filesystem(self):
        self.devices[0]["tran"] = "mmc"
        with self.assertRaises(ValueError):
            storage.validate_identity(UUID, "/srv/recipe-db", self.mounts, self.devices)
        self.devices[0]["tran"] = "usb"
        self.mounts[0]["fstype"] = "btrfs"
        with self.assertRaises(ValueError):
            storage.validate_identity(UUID, "/srv/recipe-db", self.mounts, self.devices)

    def test_unsafe_data_paths(self):
        for path in ("/", "/srv", "/srv/../etc", "/srv/recipe-db/child", "/srv/with space"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                storage.validate_identity(UUID, path, self.mounts, self.devices)


class NetworkTests(unittest.TestCase):
    def test_private_source_and_ipv6_ula(self):
        network.validate_networks(["192.168.1.0/24", "fd00::/64"], ["192.168.1.0/24"], "192.168.1.50")
        network.validate_networks(["fd00::/64"], ["fd00::/64"], "fd00::1")

    def test_reject_lockout_and_public_ranges(self):
        for admin, app, source in (
            ([], ["192.168.1.0/24"], "192.168.1.5"),
            (["0.0.0.0/0"], ["192.168.1.0/24"], "192.168.1.5"),
            (["::/0"], ["fd00::/64"], "fd00::1"),
            (["192.168.2.0/24"], ["192.168.1.0/24"], "192.168.1.5"),
            (["192.168.1.0/24"], ["8.8.8.0/24"], "192.168.1.5"),
            (["192.168.1.0/24"], ["192.168.1.4/24"], "192.168.1.5"),
        ):
            with self.subTest(admin=admin), self.assertRaises(ValueError):
                network.validate_networks(admin, app, source)


class ContractTests(unittest.TestCase):
    def test_uploader_only_install_preserves_pinned_capture_inputs_and_checks_closeout(self):
        tasks = yaml.safe_load((ROOT / "backup-configure.yml").read_text())[0]["tasks"]
        selected = [task for task in tasks if task.get("tags") == "backup-uploader"]
        installer = next(task for task in selected if "ansible.builtin.copy" in task)
        self.assertEqual(installer["ansible.builtin.copy"]["dest"],
                         "/usr/local/sbin/recipe-db-backup-upload")
        self.assertEqual(installer["ansible.builtin.copy"]["src"], "files/backup-upload.py")
        self.assertFalse(any("ansible.builtin.file" in task or
                             "ansible.builtin.import_tasks" in task for task in selected))
        self.assertEqual([task["ansible.builtin.copy"]["dest"] for task in selected
                          if "ansible.builtin.copy" in task],
                         ["/usr/local/sbin/recipe-db-backup-upload"])
        guards = ("Refuse configuration changes while a backup is running",
                  "Refuse backup input changes during release maintenance",
                  "Refuse configuration without checking an existing maintenance operation")
        for name in guards:
            guard = next(task for task in selected if task["name"] == name)
            self.assertLess(selected.index(guard), selected.index(installer))
        timer = selected[0]["ansible.builtin.systemd_service"]
        self.assertEqual(timer, {"name": "recipe-db-backup.timer", "enabled": False, "state": "stopped"})
        capability = selected[-1]["ansible.builtin.assert"]["that"]
        self.assertIn("migrationRecoveryCloseoutVersion == 1", capability[0])
        self.assertIn("maintenanceActive == false", capability[1])

    def setUp(self):
        self.play = yaml.safe_load((ROOT / "site.yml").read_text())[0]
        self.defaults = yaml.safe_load((ROOT / "group_vars/pi.yml").read_text())
        self.environment = Environment(
            loader=FileSystemLoader(ROOT / "templates"), undefined=StrictUndefined,
        )

        self.environment.filters["quote"] = shlex.quote
        self.values = dict(
            self.defaults, expected_root_uuid=UUID, inventory_hostname="recipe-db-pi",
            ansible_facts={"default_ipv4": {"address": "192.168.1.218"}},
            admin_networks=["192.168.1.0/24"], application_networks=["192.168.1.0/24"],
        )

    def test_workstation_recovery_has_pinned_rclone(self):
        project = next(yaml.safe_load_all((ROOT / ".project.yaml").read_text()))
        self.assertIn(
            "RUN mise use -g rclone@1.75.2",
            project["devcontainer"]["build"]["user"],
        )
        version = subprocess.run(
            ["rclone", "version"], check=True, capture_output=True, text=True,
        )
        self.assertEqual(version.stdout.splitlines()[0], "rclone v1.75.2")

    def render(self, name):
        return self.environment.get_template(name).render(self.values)

    def test_private_k3s_config_and_log_bounds(self):
        config = yaml.safe_load(self.render("k3s-config.yaml.j2"))
        # Binding only loopback breaks kubernetes.default.svc for cluster pods.
        self.assertEqual(config["bind-address"], "0.0.0.0")
        self.assertEqual(config["write-kubeconfig-mode"], "0600")
        self.assertEqual(config["data-dir"], "/srv/recipe-db/k3s")
        self.assertEqual(config["default-local-storage-path"], "/srv/recipe-db/storage")
        self.assertEqual(config["kubelet-arg"], [
            "root-dir=/srv/recipe-db/kubelet",
            "container-log-max-size=10Mi", "container-log-max-files=3",
        ])
        for key in ("cluster-init", "datastore-endpoint", "disable", "server", "node-ip", "advertise-address"):
            self.assertNotIn(key, config)

    def test_backup_systemd_contract_is_private_bounded_and_non_catching_up(self):
        service = self.render("recipe-db-backup.service.j2")
        timer = self.render("recipe-db-backup.timer.j2")
        self.assertIn("ConditionPathExists=/etc/recipe-db/backup.json", service)
        self.assertIn("UMask=0077", service)
        self.assertIn("TimeoutStartSec=2h", service)
        self.assertIn("Environment=KUBECONFIG=/etc/recipe-db/backup-kubeconfig.yaml", service)
        self.assertIn("ExecStart=/usr/local/sbin/recipe-db-backup-upload nightly", service)
        self.assertIn("ReadWritePaths=/var/lib/recipe-db-backup", service)
        self.assertIn("ReadWritePaths=/etc/recipe-db", service)
        self.assertIn("OnCalendar=*-*-* 02:15:00", timer)
        self.assertIn("Persistent=false", timer)
        self.assertIn("RandomizedDelaySec=15min", timer)
        self.assertEqual(self.defaults["rclone_version"], "1.75.2")
        self.assertEqual(self.defaults["rclone_sha256"],
                         "b8ba161d5c837206fad79ff1aabf0a81aa02a5fb164cdbc0ff5db4160aecd278")
        tasks = next(task["block"] for task in self.play["tasks"] if "block" in task)
        private_dirs = next(task for task in tasks if task.get("name") == "Create private backup configuration and state directories")
        self.assertEqual(private_dirs["ansible.builtin.file"]["mode"], "0700")
        installs = [task for task in tasks if task.get("name") == "Install nightly backup service and timer"]
        self.assertEqual(len(installs), 1)
        copy_kubeconfig = next(task for task in tasks
                               if task.get("name") == "Copy the root-only local kubeconfig for the backup service")
        self.assertTrue(copy_kubeconfig["no_log"])
        self.assertEqual(copy_kubeconfig["ansible.builtin.copy"]["mode"], "0600")
        self.assertEqual(copy_kubeconfig["ansible.builtin.copy"]["dest"],
                         "/etc/recipe-db/backup-kubeconfig.yaml")
        context_task = next(task for task in tasks if task.get("name") == "Name the local backup kubeconfig context")
        self.assertEqual(context_task["environment"]["KUBECONFIG"],
                         "/etc/recipe-db/backup-kubeconfig.yaml")
        rclone_task = next(task for task in tasks if task.get("name") == "Download checksum-pinned ARM64 rclone package")
        self.assertIn("{{ rclone_sha256 }}", rclone_task["ansible.builtin.get_url"]["checksum"])
        self.assertEqual(rclone_task["ansible.builtin.get_url"]["url"],
                         "https://downloads.rclone.org/v{{ rclone_version }}/rclone-v{{ rclone_version }}-linux-arm64.deb")

    def test_startup_guard_has_no_separate_mount(self):
        unit = self.render("k3s.service.j2")
        self.assertIn(f"ExecStartPre=/usr/local/sbin/recipe-db-storage-guard {UUID} /srv/recipe-db", unit)
        self.assertIn("Requires=recipe-db-firewall.service", unit)
        self.assertNotIn(".mount", unit)
        self.assertNotIn("k3s-killall", unit)

    def test_backup_toolchain_is_pinned_and_has_no_development_hooks(self):
        config = tomllib.loads(self.render("backup-toolchain.toml.j2"))
        self.assertEqual(config, {"tools": {
            "jq": "1.8.2", "yq": "4.54.1", "ytt": "0.55.4",
            "aqua:oras-project/oras": "1.3.6",
            "aqua:kubernetes/kubernetes/kubectl": "1.35.5",
        }})
        self.assertEqual(self.defaults["backup_mise_version"], "2026.10.21")
        self.assertEqual(self.defaults["backup_mise_sha256"],
                         "a7c96627e56c075543fe1c1aafeb289d2588d6ddfd4d705fce4ae140c57e190c")
        self.assertEqual(self.defaults["backup_capture_revision"], "")
        self.assertEqual(self.defaults["backup_toolchain_environment"], {
            "MISE_CONFIG_DIR": "/etc/recipe-db/backup-toolchain",
            "MISE_DATA_DIR": "/var/lib/recipe-db-backup/tooling/data",
            "MISE_STATE_DIR": "/var/lib/recipe-db-backup/tooling/state",
            "MISE_CACHE_DIR": "/var/lib/recipe-db-backup/tooling/cache",
            "MISE_IGNORED_CONFIG_PATHS": "/opt/recipe-db/mise.toml",
        })

    def test_backup_toolchain_adopts_existing_installation_and_refuses_dirty_checkout(self):
        tasks = yaml.safe_load((ROOT / "backup-toolchain.yml").read_text())
        by_name = {task["name"]: task for task in tasks}
        download = by_name["Download checksum-pinned ARM64 Mise binary"]["ansible.builtin.get_url"]
        self.assertEqual(download["checksum"], "sha256:{{ backup_mise_sha256 }}")
        self.assertTrue(download["url"].endswith("-linux-arm64"))
        install = by_name["Install checksum-pinned Mise"]["ansible.builtin.copy"]
        self.assertTrue(install["remote_src"])
        self.assertEqual(install["dest"], "/usr/local/bin/mise")
        probe = by_name["Inspect missing backup capture tools"]
        self.assertEqual(probe["ansible.builtin.command"]["argv"][-3:], ["ls", "--missing", "--json"])
        self.assertFalse(probe["changed_when"])
        install = by_name["Install missing pinned backup capture tools"]
        self.assertEqual(install["when"], "backup_missing_tools.stdout | from_json | length > 0")
        self.assertEqual(install["environment"], "{{ backup_toolchain_environment }}")
        include = by_name["Maintain the selected backup capture checkout"]
        self.assertEqual(include["when"], "backup_capture_revision != ''")
        self.assertEqual(include["vars"]["checkout_revision"], "{{ backup_capture_revision }}")
        checkout_tasks = yaml.safe_load((ROOT / include["ansible.builtin.import_tasks"]).read_text())
        checkout = checkout_tasks[-1]
        self.assertEqual(checkout["ansible.builtin.git"]["version"], "{{ checkout_revision }}")
        self.assertFalse(checkout["ansible.builtin.git"]["force"])
        self.assertFalse(checkout["ansible.builtin.git"]["recursive"])
        self.assertFalse(any("ansible.builtin.shell" in task for task in tasks))
        contents = (ROOT / "backup-toolchain.yml").read_text()
        self.assertNotIn("mise run", contents)
        self.assertNotIn("rclone.conf", contents)
        self.assertFalse(any(
            task.get("ansible.builtin.template", {}).get("dest") == "/etc/recipe-db/backup.json"
            for task in tasks
        ))

    def test_backup_toolchain_maintenance_excludes_scheduled_and_active_capture(self):
        host_tasks = next(task["block"] for task in self.play["tasks"] if "block" in task)
        maintenance = next(task for task in host_tasks
                           if task["name"] == "Provision the backup capture toolchain and selected release checkout")
        self.assertEqual(maintenance["block"][1]["ansible.builtin.systemd_service"]["state"], "stopped")
        self.assertEqual(maintenance["always"][0]["ansible.builtin.systemd_service"]["state"], "stopped")
        self.assertFalse(maintenance["always"][0]["ansible.builtin.systemd_service"]["enabled"])
        self.assertIn("backup_timer_active.rc", maintenance["always"][0]["when"])
        tasks = yaml.safe_load((ROOT / "backup-toolchain.yml").read_text())
        self.assertEqual(tasks[0]["ansible.builtin.command"],
                         "systemctl show --property=ActiveState --value recipe-db-backup.service")
        self.assertIn("backup_service_active.stdout not in ['inactive', 'failed']", tasks[0]["failed_when"])
        inspect = next(task for task in tasks
                       if task["name"] == "Inspect lifecycle state before changing the capture checkout")
        self.assertTrue(inspect["no_log"])
        self.assertIn("status", inspect["ansible.builtin.command"]["argv"])
        guard = next(task for task in tasks
                     if task["name"] == "Refuse capture checkout changes during release maintenance")
        self.assertIn("maintenanceActive", guard["ansible.builtin.assert"]["that"][0])

    def test_release_prepare_closeout_requires_exact_explicit_confirmation(self):
        play = yaml.safe_load((ROOT / "release-prepare.yml").read_text())[0]
        validation = play["tasks"][0]["ansible.builtin.assert"]["that"]
        self.environment.tests["match"] = lambda value, pattern: re.match(pattern, value) is not None
        evaluate = self.environment.compile_expression(" and ".join(
            f"({condition})" for condition in validation
        ))
        defaults = dict(
            groups={"pi": ["pi"]}, ansible_user="administrator",
            checkout_revision="a" * 40, backup_capture_revision="a" * 40,
        )
        self.assertTrue(evaluate(**defaults))
        holder = "backup-20261119144000-123"
        approval = dict(release_closeout_holder=holder,
                        release_closeout_confirmation=f"PREPARE-CLOSEOUT-{holder}")
        self.assertTrue(evaluate(**(defaults | approval)))
        for change in (
            {"release_closeout_holder": holder},
            {"release_closeout_confirmation": f"PREPARE-CLOSEOUT-{holder}"},
            {"release_closeout_holder": holder, "release_closeout_confirmation": "true"},
            approval | {"release_closeout_holder": "backup-20261119144000-124"},
            approval | {"backup_capture_revision": "b" * 40},
            approval | {"checkout_revision": "main"},
        ):
            with self.subTest(change=change):
                self.assertFalse(evaluate(**(defaults | change)))

    def test_release_prepare_closeout_is_separate_from_ordinary_toolchain_maintenance(self):
        play = yaml.safe_load((ROOT / "release-prepare.yml").read_text())[0]
        tasks = play["tasks"]
        timer = next(task for task in tasks if "ansible.builtin.systemd_service" in task)
        toolchain = next(task for task in tasks
                         if task.get("ansible.builtin.import_tasks") == "backup-toolchain.yml")
        idle = "release_closeout_holder | default('') == ''"
        self.assertEqual(timer["when"], idle)
        self.assertEqual(toolchain["when"], idle)
        self.assertFalse(timer["ansible.builtin.systemd_service"]["enabled"])
        block = next(task for task in tasks if "always" in task)
        scoped = block["block"][0]
        self.assertEqual(scoped["when"], "release_closeout_holder | default('') != ''")
        retained = yaml.safe_load((ROOT / scoped["ansible.builtin.include_tasks"]).read_text())
        self.assertIn(
            f"ansible_play_name == '{play['name']}'",
            retained[0]["ansible.builtin.assert"]["that"],
        )
        guard = retained[1]
        self.assertEqual(guard["register"], "release_closeout_preparation")
        self.assertTrue(guard["no_log"])
        command = guard["ansible.builtin.script"]["cmd"]
        for argument in ("--prepare-closeout", "--revision", "--closeout-holder",
                         "--closeout-confirmation"):
            self.assertIn(argument, command)
        self.assertFalse(any("ansible.builtin.systemd_service" in task for task in retained))
        self.assertFalse(any("ansible.builtin.import_tasks" in task for task in retained))
        ordinary = yaml.safe_load((ROOT / "backup-toolchain.yml").read_text())
        ordinary_guard = next(task for task in ordinary
                              if task["name"] == "Refuse capture checkout changes during release maintenance")
        self.assertEqual(ordinary_guard["when"], "backup_configuration.stat.exists")
        self.assertNotIn("release_closeout", str(ordinary_guard))

    def test_release_prepare_closeout_claim_spans_only_reviewed_tool_installation(self):
        play = yaml.safe_load((ROOT / "release-prepare.yml").read_text())[0]
        block = next(task for task in play["tasks"] if "always" in task)
        retained = yaml.safe_load(
            (ROOT / block["block"][0]["ansible.builtin.include_tasks"]).read_text()
        )
        checkout = next(task for task in retained if "ansible.builtin.git" in task)
        self.assertEqual(checkout["ansible.builtin.git"]["version"], "{{ backup_capture_revision }}")
        self.assertFalse(checkout["ansible.builtin.git"]["force"])
        self.assertFalse(checkout["ansible.builtin.git"]["recursive"])
        self.assertEqual(checkout["ansible.builtin.git"]["executable"],
                         "/usr/local/sbin/recipe-db-checkout-git")
        self.assertEqual(checkout["environment"], {
            "RECIPE_DB_CHECKOUT_REVISION": "{{ backup_capture_revision }}",
            "RECIPE_DB_CLOSEOUT_HOLDER": "{{ release_closeout_holder }}",
            "RECIPE_DB_CLOSEOUT_CONFIRMATION": "{{ release_closeout_confirmation }}",
            "RECIPE_DB_CLOSEOUT_TOKEN": "{{ (release_closeout_preparation.stdout | from_json).token }}",
        })
        self.assertTrue(checkout["no_log"])
        installs = retained + block["block"][1:]
        destinations = {
            task[module]["dest"] for task in installs
            for module in ("ansible.builtin.copy", "ansible.builtin.template")
            if module in task
        }
        self.assertEqual(destinations, {
            "/usr/local/sbin/recipe-db-checkout-git",
            "/usr/local/sbin/recipe-db-backup-capture",
            "/usr/local/sbin/recipe-db-backup-upload",
            "/usr/local/sbin/recipe-db-release-files",
        })
        self.assertFalse(any(
            module in task for task in installs
            for module in ("ansible.builtin.file", "ansible.builtin.systemd_service",
                           "ansible.builtin.shell", "ansible.builtin.command")
        ))
        cleanup, = block["always"]
        self.assertEqual(cleanup["ansible.builtin.command"]["argv"],
                         ["/usr/local/sbin/recipe-db-release-files"])
        self.assertIn("'operation': 'end'", cleanup["ansible.builtin.command"]["stdin"])
        self.assertIn("release_closeout_preparation.stdout", cleanup["ansible.builtin.command"]["stdin"])
        self.assertIn("release_closeout_preparation.rc | default(1) == 0", cleanup["when"])
        self.assertTrue(cleanup["no_log"])

    def test_base_provisioning_leaves_backup_timer_disabled(self):
        tasks = next(task["block"] for task in self.play["tasks"] if "block" in task)
        enable = next(task for task in tasks
                      if task["name"] == "Leave scheduled backup timer inactive until operator acceptance")
        self.assertFalse(enable["ansible.builtin.systemd_service"]["enabled"])
        self.assertEqual(enable["ansible.builtin.systemd_service"]["state"], "stopped")

    def test_backup_setup_and_enable_are_separate_private_workflows(self):
        setup = yaml.safe_load((ROOT / "backup-configure.yml").read_text())[0]
        enable = yaml.safe_load((ROOT / "backup-enable.yml").read_text())[0]
        setup_tasks = setup["tasks"]
        enable_tasks = next(task["block"] for task in enable["tasks"]
                            if task["name"] == "Enable scheduling under exclusive cluster ownership")
        self.assertEqual(setup["vars"]["operator_config_directory"],
                         "{{ lookup('ansible.builtin.env', 'HOME') }}/.config/recipe-db")
        self.assertNotIn("/home/vscode", (ROOT / "backup-configure.yml").read_text())
        configure_timer = setup_tasks[0]["ansible.builtin.systemd_service"]
        self.assertFalse(configure_timer["enabled"])
        self.assertEqual(configure_timer["state"], "stopped")
        private_copies = [task for task in setup_tasks
                          if task["name"] in ("Copy prepared backup configuration files",
                                              "Copy referenced private application inputs",
                                              "Install backup values with private Pi input paths")]
        self.assertEqual(len(private_copies), 3)
        self.assertTrue(all(task["no_log"] for task in private_copies))
        self.assertTrue(all(task["ansible.builtin.copy"]["owner"] == "root"
                            and task["ansible.builtin.copy"]["group"] == "root"
                            and task["ansible.builtin.copy"]["mode"] == "0600"
                            for task in private_copies))
        input_copy = next(task for task in private_copies
                          if task["name"] == "Copy referenced private application inputs")
        self.assertEqual(input_copy["ansible.builtin.copy"]["dest"],
                         "/etc/recipe-db/application-inputs/{{ item.key }}")
        self.assertEqual(input_copy["ansible.builtin.copy"]["src"],
                         "{{ operator_backup_secret_sources[item.key] }}")
        self.assertEqual(set(setup["vars"]["allowed_application_inputs"]), {
            "auth-accounts.json", "google-oauth-client-secret",
            "oauth2-cookie-secret", "acme-account-email",
        })
        self.assertIn("ansible.builtin.import_tasks: resolve-backup-inputs.yml",
                      (ROOT / "backup-configure.yml").read_text())
        resolver_tasks = yaml.safe_load((ROOT / "resolve-backup-inputs.yml").read_text())
        self.assertTrue(resolver_tasks[0]["no_log"])
        self.assertIn("operator_deployment_file", str(resolver_tasks[0]))
        path_mapping = next(task for task in resolver_tasks
                            if task["name"] == "Map private application inputs to their Pi paths")
        self.assertIn("'/etc/recipe-db/application-inputs/' ~ item.key",
                      path_mapping["ansible.builtin.set_fact"]["backup_pi_secret_paths"])
        self.assertTrue(any(task.get("ansible.builtin.file", {}).get("mode") == "0700"
                            for task in setup_tasks))
        pi_values = next(task for task in private_copies
                         if task["name"] == "Install backup values with private Pi input paths")
        self.assertEqual(pi_values["ansible.builtin.copy"]["content"],
                         "{{ operator_backup_values_for_pi | to_nice_yaml }}")
        self.assertNotIn("/home/vscode", pi_values["ansible.builtin.copy"]["content"])
        self.assertNotIn("operator_config_directory", pi_values["ansible.builtin.copy"]["content"])
        self.assertTrue(any(task["name"] == "Require a verified explicit capture before enabling the timer"
                            and task["no_log"] for task in enable_tasks))
        marker_removal = next(task for task in setup_tasks
                              if task["name"] == "Invalidate the prior backup configuration generation")
        self.assertEqual(marker_removal["ansible.builtin.file"]["state"], "absent")
        self.assertLess(setup_tasks.index(marker_removal),
                        next(index for index, task in enumerate(setup_tasks)
                             if task["name"] == "Copy prepared backup configuration files"))
        marker_write = next(task for task in setup_tasks
                            if task["name"] == "Save the private backup configuration generation marker")
        self.assertEqual(marker_write["ansible.builtin.copy"]["dest"],
                         "/etc/recipe-db/backup-configured-at")
        self.assertEqual(marker_write["ansible.builtin.copy"]["mode"], "0600")
        self.assertTrue(marker_write["no_log"])
        self.assertGreater(setup_tasks.index(marker_write),
                           next(index for index, task in enumerate(setup_tasks)
                                if task["name"] == "Install backup values with private Pi input paths"))
        timestamp_task = next(task for task in setup_tasks
                              if task["name"] == "Record the completed backup configuration generation")
        self.assertEqual(timestamp_task["ansible.builtin.command"],
                         "date -u +%Y-%m-%dT%H:%M:%S+00:00")
        self.assertLess(setup_tasks.index(timestamp_task), setup_tasks.index(marker_write))
        status_gate = next(task for task in enable_tasks
                           if task["name"] == "Require a verified explicit capture before enabling the timer")
        self.assertTrue(any("lastCheck >" in condition for condition in status_gate["ansible.builtin.assert"]["that"]))
        self.assertTrue(any("maintenanceActive" in condition
                            for condition in status_gate["ansible.builtin.assert"]["that"]))
        maintenance_gate = next(task for task in setup_tasks
                                if task["name"] == "Refuse backup input changes during release maintenance")
        self.assertTrue(maintenance_gate["no_log"])
        self.assertIn("maintenanceActive",
                      maintenance_gate["ansible.builtin.assert"]["that"][0])
        restore_guard = next(task for task in setup_tasks
                             if task["name"] == "Refuse input alignment while a restore Lease is retained")
        self.assertTrue(restore_guard["no_log"])
        self.assertIn("from_json", str(restore_guard["ansible.builtin.assert"]["that"]))
        self.assertLess(setup_tasks.index(restore_guard),
                        next(index for index, task in enumerate(setup_tasks)
                             if task["name"] == "Copy referenced private application inputs"))
        config_check = next(task for task in setup_tasks
                            if task["name"] == "Check whether backup configuration is installed")
        self.assertEqual(config_check["ansible.builtin.stat"]["path"],
                         "/etc/recipe-db/backup.json")
        lifecycle_check = next(task for task in setup_tasks
                               if task["name"] == "Inspect maintenance state without displaying private details")
        self.assertEqual(lifecycle_check["when"], "backup_configuration.stat.exists")
        self.assertEqual(maintenance_gate["when"], "backup_configuration.stat.exists")
        unconfigured_state = next(task for task in setup_tasks
                                  if task["name"] == "Check for retained maintenance state without backup configuration")
        self.assertEqual(unconfigured_state["when"], "not backup_configuration.stat.exists")
        unconfigured_gate = next(task for task in setup_tasks
                                 if task["name"] == "Refuse configuration without checking an existing maintenance operation")
        self.assertTrue(unconfigured_gate["no_log"])
        self.assertEqual(unconfigured_gate["when"], "not backup_configuration.stat.exists")
        marker = "2026-11-06T21:24:08+00:00"
        self.assertFalse("2026-11-06T21:24:07+00:00" > marker)
        self.assertFalse(marker > marker)
        self.assertTrue("2026-11-06T21:24:09+00:00" > marker)
        marker_read = next(task for task in enable_tasks
                           if task["name"] == "Read the private backup configuration generation marker")
        self.assertTrue(marker_read["no_log"])
        timer = next(task for task in enable_tasks if task["name"] == "Enable the scheduled backup timer")
        self.assertTrue(timer["ansible.builtin.systemd_service"]["enabled"])
        self.assertEqual(timer["ansible.builtin.systemd_service"]["state"], "started")

    def test_backup_enable_requires_closed_cluster_ownership(self):
        tasks = yaml.safe_load((ROOT / "backup-enable.yml").read_text())[0]["tasks"]
        ownership = next(task for task in tasks
                         if task["name"] == "Enable scheduling under exclusive cluster ownership")
        owned_tasks = ownership["block"]
        query = next(task for task in tasks
                     if task["name"] == "Inspect cluster operation ownership before enabling the timer")
        guard = next(task for task in tasks
                     if task["name"] == "Refuse scheduling while cluster operation ownership is retained")
        status_gate = next(task for task in owned_tasks
                           if task["name"] == "Require a verified explicit capture before enabling the timer")
        timer = next(task for task in owned_tasks if task["name"] == "Enable the scheduled backup timer")
        claim = next(task for task in owned_tasks
                     if task["name"] == "Claim cluster operation ownership for schedule enablement")
        self.assertEqual(query["ansible.builtin.command"]["argv"], [
            "/usr/local/bin/k3s", "kubectl", "--kubeconfig", "/etc/recipe-db/backup-kubeconfig.yaml",
            "--namespace", "kube-system", "get", "lease", "recipe-db-deploy",
            "--ignore-not-found", "-o", "json",
        ])
        self.assertNotIn("failed_when", query)
        self.assertNotIn("ignore_errors", query)
        self.assertTrue(query["no_log"])
        self.assertLess(tasks.index(query), tasks.index(guard))
        self.assertLess(tasks.index(guard), tasks.index(ownership))
        self.assertLess(owned_tasks.index(claim), owned_tasks.index(timer))
        self.assertNotIn("ignore_errors", claim)
        self.assertNotIn("failed_when", claim)
        self.assertEqual(len(ownership["always"]), 1)

        self.environment.filters["from_json"] = json.loads
        self.environment.filters["b64decode"] = lambda value: base64.b64decode(value).decode()
        self.environment.tests["match"] = lambda value, pattern: re.match(pattern, value) is not None
        evaluate = self.environment.compile_expression(" and ".join(
            f"({condition})"
            for task in (guard, status_gate)
            for condition in task["ansible.builtin.assert"]["that"]
        ))
        status = {
            "status": "verified-upload", "maintenanceActive": False,
            "lastCheck": "2026-11-25T10:00:00+00:00",
            "restoreCapture": {"status": "complete", "phase": "maintenance"},
        }
        inputs = {
            "backup_status": {"stdout": json.dumps(status)},
            "backup_configuration_timestamp": {
                "content": base64.b64encode(b"2026-11-25T09:00:00+00:00").decode(),
            },
        }
        retained = json.dumps({
            "metadata": {"name": "recipe-db-deploy",
                         "annotations": {"recipe-db/operation": "restore"}},
        })
        self.assertFalse(evaluate(backup_enable_lease={"stdout": retained}, **inputs))
        self.assertFalse(evaluate(backup_enable_lease={"stdout": "not valid JSON"}, **inputs))
        self.assertTrue(evaluate(backup_enable_lease={"stdout": ""}, **inputs))
        status["maintenanceActive"] = True
        inputs["backup_status"]["stdout"] = json.dumps(status)
        self.assertFalse(evaluate(backup_enable_lease={"stdout": ""}, **inputs))
        self.assertIn("restoreCapture", guard["ansible.builtin.assert"]["fail_msg"])

    def test_backup_enable_serializes_timer_start_with_restore_acquisition(self):
        for scenario in ("success", "restore-race", "status-change", "timer-failure", "rollback-failure"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                executable = root / "fake-command"
                executable.write_text("""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

root = Path(os.environ["FAKE_ROOT"])
lease = root / "lease.json"
args = sys.argv[1:]
event = "status-owned" if args[0] == "status" and lease.exists() else next(
    (action for action in ("get", "create", "delete") if action in args), args[0])
with (root / "events").open("a") as log:
    log.write(event + "\\n")
if args[0] == "status":
    print(json.dumps({"status": "verified-upload",
                      "maintenanceActive": os.environ["FAKE_SCENARIO"] == "status-change" and lease.exists(),
                      "lastCheck": "2026-11-25T10:00:00+00:00"}))
elif args[0] == "enable":
    current = json.loads(lease.read_text())
    assert current["metadata"]["annotations"]["recipe-db/operation"] == "backup-enable"
    (root / "timer-enabled").write_text("yes")
    if os.environ["FAKE_SCENARIO"] in ("timer-failure", "rollback-failure"):
        sys.exit(1)
elif args[0] == "disable":
    if os.environ["FAKE_SCENARIO"] == "rollback-failure":
        sys.exit(1)
    (root / "timer-enabled").unlink(missing_ok=True)
elif "get" in args:
    if lease.exists():
        print(lease.read_text())
elif "create" in args:
    if os.environ["FAKE_SCENARIO"] == "restore-race":
        lease.write_text(json.dumps({"metadata": {"uid": "restore-uid",
                         "annotations": {"recipe-db/operation": "restore"}}}))
    if lease.exists():
        sys.exit(1)
    claim = json.load(sys.stdin)
    claim["metadata"].update(uid="enable-uid", resourceVersion="1")
    lease.write_text(json.dumps(claim))
    print(json.dumps(claim))
elif "delete" in args:
    current = json.loads(lease.read_text())
    conditions = json.load(sys.stdin)["preconditions"]
    if conditions != {"uid": current["metadata"]["uid"],
                      "resourceVersion": current["metadata"]["resourceVersion"]}:
        sys.exit(1)
    lease.unlink()
else:
    sys.exit(2)
""")
                executable.chmod(0o755)
                marker = root / "backup-configured-at"
                marker.write_text("2026-11-25T09:00:00+00:00\n")
                play = yaml.safe_load((ROOT / "backup-enable.yml").read_text())[0]
                play.update(hosts="localhost", connection="local", become=False)
                ownership = next(task for task in play["tasks"]
                                 if task["name"] == "Enable scheduling under exclusive cluster ownership")
                tasks = [task for task in play["tasks"] if "block" not in task]
                tasks.extend(ownership["block"] + ownership["rescue"] + ownership["always"])
                for task in tasks:
                    command = task.get("ansible.builtin.command")
                    if isinstance(command, dict) and command["argv"][0] == "/usr/local/bin/k3s":
                        command["argv"][0] = str(executable)
                    elif isinstance(command, dict) and command["argv"][0] == "/usr/local/sbin/recipe-db-backup-upload":
                        command["argv"] = [str(executable), "status"]
                    if task["name"] == "Read the private backup configuration generation marker":
                        task["ansible.builtin.slurp"]["src"] = str(marker)
                    if task["name"] == "Enable the scheduled backup timer":
                        del task["ansible.builtin.systemd_service"]
                        task["ansible.builtin.command"] = {"argv": [str(executable), "enable"]}
                    if task["name"] == "Disable the timer after an unsuccessful enablement":
                        del task["ansible.builtin.systemd_service"]
                        task["ansible.builtin.command"] = {"argv": [str(executable), "disable"]}
                playbook = root / "play.yml"
                playbook.write_text(yaml.safe_dump([play]))
                env = dict(os.environ, FAKE_ROOT=str(root), FAKE_SCENARIO=scenario,
                           ANSIBLE_LOCAL_TEMP=str(root / "ansible-local"),
                           ANSIBLE_REMOTE_TEMP=str(root / "ansible-remote"))
                result = subprocess.run(
                    ["ansible-playbook", "-i", "localhost,", str(playbook)],
                    env=env, capture_output=True, text=True, check=False,
                )
                events = (root / "events").read_text().splitlines()
                if scenario == "success":
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("status-owned", events)
                    self.assertIn("enable", events)
                    self.assertIn("delete", events)
                    self.assertTrue((root / "timer-enabled").exists())
                    self.assertFalse((root / "lease.json").exists())
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    if scenario == "rollback-failure":
                        self.assertTrue((root / "timer-enabled").exists())
                        self.assertEqual(json.loads((root / "lease.json").read_text())["metadata"]
                                         ["annotations"]["recipe-db/operation"], "backup-enable")
                    elif scenario == "restore-race":
                        self.assertFalse((root / "timer-enabled").exists())
                        self.assertNotIn("enable", events)
                        self.assertEqual(json.loads((root / "lease.json").read_text())["metadata"]["uid"],
                                         "restore-uid")
                    else:
                        self.assertFalse((root / "timer-enabled").exists())
                        self.assertFalse((root / "lease.json").exists())
                    if scenario == "status-change":
                        self.assertIn("status-owned", events)
                        self.assertNotIn("enable", events)
                        self.assertIn("disable", events)
                        self.assertIn("delete", events)
                    elif scenario in ("timer-failure", "rollback-failure"):
                        self.assertIn("enable", events)
                        self.assertIn("disable", events)
                        self.assertEqual("delete" in events, scenario == "timer-failure")

    def test_backup_configuration_claims_ownership_before_timer_or_input_changes(self):
        for scenario in ("success", "restore-owned", "enable-owned", "unavailable",
                         "task-failure", "replaced-lease"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                executable = root / "fake-command"
                executable.write_text("""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

root = Path(os.environ["FAKE_ROOT"])
lease = root / "lease.json"
scenario = os.environ["FAKE_SCENARIO"]
args = sys.argv[1:]
if "create" in args:
    if scenario == "unavailable" or lease.exists():
        sys.exit(1)
    claim = json.load(sys.stdin)
    claim["metadata"].update(uid="configure-uid", resourceVersion="1")
    lease.write_text(json.dumps(claim))
    print(json.dumps(claim))
elif "delete" in args:
    current = json.loads(lease.read_text())
    conditions = json.load(sys.stdin)["preconditions"]
    if conditions != {"uid": current["metadata"]["uid"],
                      "resourceVersion": current["metadata"]["resourceVersion"]}:
        sys.exit(1)
    lease.unlink()
elif args[0] in ("disable", "apply"):
    current = json.loads(lease.read_text())
    assert current["metadata"]["annotations"]["recipe-db/operation"] == "backup-configure"
    if args[0] == "disable":
        (root / "timer-disabled").write_text("yes")
    else:
        try:
            fd = os.open(lease, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            pass
        else:
            os.close(fd)
            sys.exit(3)
        if scenario == "task-failure":
            sys.exit(1)
        if scenario == "replaced-lease":
            lease.write_text(json.dumps({"metadata": {"uid": "restore-uid", "resourceVersion": "2",
                             "annotations": {"recipe-db/operation": "restore"}}}))
        (root / "inputs-applied").write_text("yes")
else:
    sys.exit(2)
""")
                executable.chmod(0o755)
                lease = root / "lease.json"
                if scenario in ("restore-owned", "enable-owned"):
                    operation = "restore" if scenario == "restore-owned" else "backup-enable"
                    lease.write_text(json.dumps({
                        "metadata": {"uid": "existing-uid", "resourceVersion": "1",
                                     "annotations": {"recipe-db/operation": operation}},
                    }))
                play = yaml.safe_load((ROOT / "backup-configure.yml").read_text())[0]
                play.update(hosts="localhost", connection="local", become=False)
                for task in play["pre_tasks"] + play["post_tasks"]:
                    command = task.get("ansible.builtin.command")
                    if isinstance(command, dict) and command["argv"][0] == "/usr/local/bin/k3s":
                        command["argv"][0] = str(executable)
                timer = play["tasks"][0]
                del timer["ansible.builtin.systemd_service"]
                timer["ansible.builtin.command"] = {"argv": [str(executable), "disable"]}
                play["tasks"] = [timer, {
                    "name": "Simulate input alignment", "tags": "backup-uploader",
                    "ansible.builtin.command": {"argv": [str(executable), "apply"]},
                }]
                playbook = root / "play.yml"
                playbook.write_text(yaml.safe_dump([play]))
                env = dict(os.environ, FAKE_ROOT=str(root), FAKE_SCENARIO=scenario,
                           ANSIBLE_LOCAL_TEMP=str(root / "ansible-local"),
                           ANSIBLE_REMOTE_TEMP=str(root / "ansible-remote"))
                result = subprocess.run(
                    ["ansible-playbook", "-i", "localhost,", str(playbook), "--tags", "backup-uploader"],
                    env=env, capture_output=True, text=True, check=False,
                )
                if scenario == "success":
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertTrue((root / "timer-disabled").exists())
                    self.assertTrue((root / "inputs-applied").exists())
                    self.assertFalse(lease.exists())
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    if scenario in ("restore-owned", "enable-owned", "unavailable"):
                        self.assertFalse((root / "timer-disabled").exists())
                        self.assertFalse((root / "inputs-applied").exists())
                        if scenario != "unavailable":
                            self.assertEqual(json.loads(lease.read_text())["metadata"]["uid"], "existing-uid")
                    elif scenario == "task-failure":
                        self.assertTrue((root / "timer-disabled").exists())
                        self.assertEqual(json.loads(lease.read_text())["metadata"]["uid"], "configure-uid")
                    else:
                        self.assertEqual(json.loads(lease.read_text())["metadata"]["uid"], "restore-uid")

    def test_backup_release_reference_requires_the_canonical_immutable_digest(self):
        setup = yaml.safe_load((ROOT / "backup-configure.yml").read_text())[0]
        read_inputs = next(task for task in setup["tasks"]
                           if task["name"] == "Read prepared backup configuration without displaying it")
        validation = next(task for task in setup["tasks"]
                          if task["name"] == "Validate backup configuration and private input references")
        self.assertTrue(read_inputs["no_log"])
        self.assertTrue(validation["no_log"])
        condition = next(item for item in validation["ansible.builtin.assert"]["that"]
                         if item.startswith("backup_release is match("))
        pattern = re.search(r"match\('([^']+)'\)", condition).group(1)
        accepted = "ghcr.io/dhhyi/recipe-db-releases@sha256:" + "a" * 64
        self.assertIsNotNone(re.match(pattern, accepted))

        rejected = {
            "commit": "a" * 40,
            "tag": "ghcr.io/dhhyi/recipe-db-releases:latest",
            "wrong repository": "ghcr.io/dhhyi/recipe-db@sha256:" + "a" * 64,
            "short digest": "ghcr.io/dhhyi/recipe-db-releases@sha256:" + "a" * 63,
            "long digest": "ghcr.io/dhhyi/recipe-db-releases@sha256:" + "a" * 65,
            "unsupported algorithm": "ghcr.io/dhhyi/recipe-db-releases@sha512:" + "a" * 64,
            "uppercase digest": "ghcr.io/dhhyi/recipe-db-releases@sha256:" + "A" * 64,
        }
        for label, reference in rejected.items():
            with self.subTest(reference=label):
                self.assertIsNone(re.match(pattern, reference))

    def test_backup_sync_preserves_pi_authorization_and_never_uses_a_home_copy(self):
        setup = yaml.safe_load((ROOT / "backup-configure.yml").read_text())[0]
        self.assertNotIn("rclone.conf", setup["vars"]["operator_backup_source_names"])
        self.assertNotIn("rclone.conf", {
            item["name"] for item in setup["vars"]["operator_backup_files"]
        })
        tasks = setup["tasks"]
        service_guard = next(task for task in tasks
                             if task["name"] == "Refuse configuration changes while a backup is running")
        self.assertEqual(
            service_guard["failed_when"],
            "backup_service_active.stdout not in ['inactive', 'failed']",
        )
        inspection = next(task for task in tasks
                          if task["name"] == "Inspect Pi-owned Drive authorization without retrieving it")
        self.assertEqual(inspection["ansible.builtin.stat"]["path"], "/etc/recipe-db/rclone.conf")
        self.assertFalse(inspection["ansible.builtin.stat"]["get_checksum"])
        self.assertTrue(inspection["no_log"])
        validation = next(task for task in tasks
                          if task["name"] == "Require private Pi-owned Drive authorization")
        conditions = validation["ansible.builtin.assert"]["that"]
        expression = self.environment.compile_expression(" and ".join(
            f"({condition})" for condition in conditions
        ))
        valid = dict(exists=True, isreg=True, islnk=False, size=1, uid=0, gid=0, mode="0600")
        self.assertTrue(expression(pi_drive_authorization={"stat": valid}))
        for change in (
            {"exists": False}, {"isreg": False}, {"islnk": True}, {"size": 0},
            {"uid": 1000}, {"gid": 1000}, {"mode": "0644"},
        ):
            with self.subTest(change=change):
                self.assertFalse(expression(pi_drive_authorization={"stat": valid | change}))
        self.assertFalse(expression(pi_drive_authorization={"stat": {"exists": False}}))
        first_copy = next(index for index, task in enumerate(tasks)
                          if task["name"] == "Copy prepared backup configuration files")
        self.assertLess(tasks.index(service_guard), first_copy)
        self.assertLess(tasks.index(validation), first_copy)
        self.assertNotIn("ansible.builtin.fetch", (ROOT / "backup-configure.yml").read_text())

    def test_capture_wrapper_uses_private_inputs_and_isolated_toolchain(self):
        command = self.render("recipe-db-backup-capture.j2")
        subprocess.run(["bash", "-n"], input=command, text=True, check=True)
        self.assertIn('! -e $path && ! -L $path', command)
        for key, value in self.defaults["backup_toolchain_environment"].items():
            self.assertIn(f"export {key}={shlex.quote(value)}", command)
        self.assertIn("export HOME=/root", command)
        self.assertIn('KUBECONFIG="${KUBECONFIG:-/etc/recipe-db/backup-kubeconfig.yaml}"', command)
        self.assertIn("exec /usr/local/bin/mise exec -- bash /opt/recipe-db/.scripts/production-k3d.sh", command)
        self.assertIn('backup-run /etc/recipe-db/backup-values.yaml "$release" "$path"', command)
        self.assertIn('maintenance-enter /etc/recipe-db/backup-values.yaml "$release" "$path"', command)
        self.assertIn('backup-capture /etc/recipe-db/backup-values.yaml "$path"', command)
        self.assertIn('maintenance-restore /etc/recipe-db/backup-values.yaml "$path"', command)
        self.assertIn('restore-capture | restore-upload-retry | restore-maintenance-resume)', command)
        self.assertIn('/var/lib/recipe-db-backup/restore-captures/$restore_id', command)
        self.assertIn('/etc/recipe-db/backup-values.yaml /etc/recipe-db/backup-values.yaml', command)
        self.assertIn('"$path" "$restore_id" "$restore_holder" \\', command)
        self.assertIn('"$restore_lease_uid" "$confirmation"', command)
        self.assertIn("release=$(cat /etc/recipe-db/backup-release-ref)", command)
        self.assertNotIn("mise run", command)

    def test_backup_capture_wrapper_dispatches_each_restore_action(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state_root, checkout, config = root / "state", root / "checkout", root / "config"
            for path in (state_root, checkout, config):
                path.mkdir()
            restore_id = "backup-20261101120000-1"
            holder = "restore-holder"
            lease_uid = "lease-uid-1"
            capture_state = state_root / "restore-captures" / restore_id
            capture_state.mkdir(parents=True)
            (config / "backup-values.yaml").write_text("fixture")
            (config / "backup.json").write_text("{}")
            (config / "backup-release-ref").write_text("fixture-release")
            dispatch_log = root / "dispatch.json"
            mise = root / "mise"
            mise.write_text(
                f"#!{sys.executable}\nimport json, pathlib, sys\n"
                f"pathlib.Path({str(dispatch_log)!r}).write_text(json.dumps(sys.argv[1:]))\n"
            )
            mise.chmod(0o700)
            command = self.render("recipe-db-backup-capture.j2") \
                .replace("/var/lib/recipe-db-backup", str(state_root)) \
                .replace("/opt/recipe-db", str(checkout)) \
                .replace("/etc/recipe-db", str(config)) \
                .replace("/usr/local/bin/mise", str(mise))

            for action, expected_command, confirmation in (
                ("restore-capture", "restore-backup-capture",
                 f"CAPTURE-RESTORE-{restore_id}-{holder}"),
                ("restore-upload-retry", "restore-backup-upload-retry",
                 f"RETRY-UPLOAD-RESTORE-{restore_id}-{holder}"),
                ("restore-maintenance-resume", "restore-backup-maintenance-resume",
                 f"RESUME-MAINTENANCE-RESTORE-{restore_id}-{holder}"),
            ):
                state_file = capture_state / "restore-capture-state.json"
                if action == "restore-capture":
                    state_file.unlink(missing_ok=True)
                else:
                    state_file.write_text("{}")
                subprocess.run(
                    ["bash", "-s", action, str(capture_state), restore_id, holder,
                     lease_uid, confirmation],
                    input=command, text=True, check=True,
                )
                dispatched = json.loads(dispatch_log.read_text())
                self.assertEqual(dispatched[5], expected_command)
                self.assertEqual(dispatched[6:9], [
                    str(config / "backup-values.yaml"),
                    str(config / "backup-values.yaml"),
                    str(config / "backup.json"),
                ])
                self.assertEqual(dispatched[9:], [
                    str(capture_state), restore_id, holder, lease_uid, confirmation,
                ])

    def test_managed_recovery_holds_shared_lock_through_tool_execution(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, checkout, config = root / "state", root / "checkout", root / "config"
            for path in (state, checkout, config):
                path.mkdir()
            (config / "backup-values.yaml").write_text("fixture")
            (config / "backup-release-ref").write_text("fixture-release")
            mise = root / "mise"
            mise.write_text(
                f"#!{sys.executable}\nimport fcntl, os, sys\n"
                f"descriptor = os.open({str(state / 'run.lock')!r}, os.O_RDWR)\n"
                "try:\n    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
                "except BlockingIOError:\n    sys.exit(0)\n"
                "sys.exit(1)\n"
            )
            mise.chmod(0o700)
            command = self.render("recipe-db-backup-capture.j2") \
                .replace("/var/lib/recipe-db-backup", str(state)) \
                .replace("/opt/recipe-db", str(checkout)) \
                .replace("/etc/recipe-db", str(config)) \
                .replace("/usr/local/bin/mise", str(mise))
            subprocess.run(
                ["bash", "-s", "recovery", "release-migration-status", str(state / "maintenance")],
                input=command, text=True, check=True,
            )

    def test_firewall_does_not_flush_cluster_rules_or_expose_admin(self):
        rules = self.render("firewall.nft.j2")
        self.assertNotIn("flush ruleset", rules)
        self.assertIn("destroy table inet recipe_db", rules)
        self.assertIn("policy drop", rules)
        self.assertIn("ip saddr 192.168.1.0/24 tcp dport 22 accept", rules)
        self.assertNotIn("6443 accept", rules)
        self.assertNotIn("8472 accept", rules)
        self.assertNotIn("10250 accept", rules)
        self.assertIn('iifname { "cni0", "flannel.1" } accept', rules)
        input_rules, forward_rules = rules.split("chain input {", 1)[1].split("chain forward {", 1)
        self.assertNotRegex(input_rules, r"tcp dport\b[^\n]*\b(?:80|443)\b")
        self.assertNotRegex(forward_rules, r"ct original proto-dst\b[^\n]*\b(?:80|443)\b")
        self.assertIn("ip saddr 192.168.1.0/24 udp dport 5353 accept", rules)
        self.assertIn("ip6 saddr fe80::/10 udp dport 5353 accept", rules)
        self.assertNotIn("192.168.1.218", rules)
        self.assertNotIn("8081", rules)
        self.assertNotIn("8443", rules)
        self.assertFalse(self.defaults["public_https_enabled"])

    def test_public_https_is_ipv4_only_and_limited_to_dedicated_dnat_ports(self):
        self.values["public_https_enabled"] = True
        rules = self.render("firewall.nft.j2")
        self.assertIn('meta nfproto ipv4 tcp dport { 8081, 8443 } accept comment "recipe-db-public-https"', rules)
        self.assertIn("ct status dnat ct original ip daddr 192.168.1.218 ct original proto-dst { 8081, 8443 } accept", rules)
        input_rules, forward_rules = rules.split("chain input {", 1)[1].split("chain forward {", 1)
        self.assertNotRegex(input_rules, r"tcp dport\b[^\n]*\b(?:80|443)\b")
        self.assertNotRegex(forward_rules, r"ct original proto-dst\b[^\n]*\b(?:80|443)\b")
        self.assertLess(rules.index('ct original proto-dst { 8081, 8443 }'),
                        rules.index('ct state new ip daddr'))
        for line in rules.splitlines():
            if "recipe-db-public-https" in line:
                self.assertNotIn("ip6", line)
                self.assertNotIn("udp", line)
                self.assertNotIn("6443", line)
                self.assertNotIn("8472", line)
        self.assertIn("ip saddr 192.168.1.0/24 tcp dport 22 accept", rules)
        self.values["public_https_enabled"] = False
        self.assertNotIn("recipe-db-public-https", self.render("firewall.nft.j2"))

    def test_firewall_only_run_retains_input_and_lockout_guards(self):
        assertions = self.play["tasks"][0]["ansible.builtin.assert"]["that"]
        self.assertIn("public_https_enabled is boolean", assertions)
        for name in (
            "Validate explicit operator inputs and supported host",
            "Verify root identity before making changes",
            "Verify private network inputs and current SSH source",
            "Stop after read-only preflight when requested",
        ):
            task = next(task for task in self.play["tasks"] if task["name"] == name)
            self.assertEqual(task["tags"], "firewall")
        tasks = next(task["block"] for task in self.play["tasks"] if "block" in task)
        tagged = {task["name"] for task in tasks if task.get("tags") == "firewall"}
        self.assertEqual(tagged, {
            "Install private host firewall configuration",
            "Install firewall service without replacing other nftables tables",
            "Validate firewall syntax before activation",
            "Enable private firewall",
        })

    def test_storage_preflight_can_inspect_root_only_runtime_directories(self):
        task = next(task for task in self.play["tasks"]
                    if task["name"] == "Verify root identity before making changes")
        self.assertTrue(task["become"])
        self.assertFalse(task["changed_when"])
        self.assertIn("--preflight", task["ansible.builtin.script"]["cmd"])

    def test_unsupported_target_and_readonly_preflight(self):
        assertions = self.play["tasks"][0]["ansible.builtin.assert"]["that"]
        self.assertIn("ansible_facts.architecture == 'aarch64'", assertions)
        self.assertIn("ansible_facts.distribution_release == 'trixie'", assertions)
        tasks = self.play["tasks"]
        end = next(i for i, task in enumerate(tasks) if task.get("ansible.builtin.meta") == "end_host")
        self.assertTrue(all(not any(key in task for key in (
            "ansible.builtin.apt", "ansible.builtin.copy", "ansible.builtin.file",
            "ansible.builtin.template", "ansible.builtin.systemd_service",
        )) for task in tasks[:end]))

    def test_no_destructive_or_unattended_reboot_tasks(self):
        contents = (ROOT / "site.yml").read_text()
        for forbidden in ("ansible.builtin.filesystem", "ansible.builtin.parted",
                          "ansible.builtin.reboot", "state: absent", "k3s-uninstall",
                          "cluster-reset", "mkfs"):
            self.assertNotIn(forbidden, contents)
        self.assertIn('Unattended-Upgrade::Automatic-Reboot "false"', contents)
        self.assertIn('SystemMaxUse={{ journal_max_use }}', contents)
        self.assertIn('checksum: "sha256:{{ k3s_sha256 }}"', contents)

    def test_host_packages_do_not_require_unavailable_update_notifier(self):
        tasks = next(task["block"] for task in self.play["tasks"] if "block" in task)
        packages = next(task["ansible.builtin.apt"]["name"] for task in tasks if "ansible.builtin.apt" in task)
        self.assertIn("unattended-upgrades", packages)
        self.assertNotIn("update-notifier-common", packages)

    def test_application_compatibility_does_not_override_the_default_pi_kernel(self):
        contents = (ROOT / "site.yml").read_text()
        self.assertNotIn("/boot/firmware/config.txt", contents)
        self.assertNotIn("kernel8.img", contents)
        self.assertNotIn("getconf PAGESIZE", contents)

    def test_foreign_state_is_refused(self):
        with patch.object(host.subprocess, "run") as run, patch.object(host, "Path") as path, \
                patch.object(host.shutil, "which", return_value=None):
            run.return_value.returncode = 3
            path.return_value.exists.return_value = True
            path.return_value.read_text.return_value = "unmanaged unit"
            with self.assertRaisesRegex(ValueError, "not managed"):
                host.preflight("/srv/recipe-db", "v1.35.5+k3s1", False)

    def test_upgrades_require_approval_and_never_implicitly_downgrade(self):
        host.validate_upgrade("v1.35.5+k3s1", "v1.35.5+k3s1", False)
        host.validate_upgrade("v1.35.5+k3s1", "v1.35.6+k3s1", True)
        for before, after, allow in (
            ("v1.35.5+k3s1", "v1.35.6+k3s1", False),
            ("v1.35.5+k3s1", "v1.35.4+k3s1", True),
            ("unknown", "v1.35.5+k3s1", True),
        ):
            with self.subTest(before=before, after=after), self.assertRaises(ValueError):
                host.validate_upgrade(before, after, allow)

    def test_startup_refuses_missing_directories(self):
        with patch.object(storage.Path, "is_dir", return_value=False):
            with self.assertRaisesRegex(ValueError, "missing"):
                storage.inspect(UUID, "/srv/recipe-db")

    def test_startup_refuses_symbolic_links(self):
        with patch.object(storage.Path, "is_dir", return_value=True), \
                patch.object(storage.Path, "exists", return_value=True), \
                patch.object(storage.Path, "resolve", return_value=Path("/unexpected")), \
                patch.object(storage.subprocess, "run") as run:
            run.return_value.stdout = '{"filesystems":[{"source":"/dev/sda2","uuid":"' + UUID + '","fstype":"ext4"}]}'
            with self.assertRaisesRegex(ValueError, "symbolic"):
                storage.inspect(UUID, "/srv/recipe-db")


if __name__ == "__main__":
    unittest.main()
