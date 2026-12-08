# Clean Raspberry Pi rebuild cookbook

This cookbook is for operators replacing or erasing the Raspberry Pi boot device and restoring the Recipe DB application onto a newly provisioned host. It covers hardware, host provisioning, and data restoration; the [production configuration and recovery guide](production-configuration.md) defines private inputs, and the [production release cookbook](production-release-cookbook.md) covers deployment and backup activation after restore.

**Table of contents**

1. [Confirm recovery readiness](#1-confirm-recovery-readiness)
2. [Verify hardware and flash the OS](#2-verify-hardware-and-flash-the-os)
3. [Record the new host identity](#3-record-the-new-host-identity)
4. [Prepare private configuration](#4-prepare-private-configuration)
5. [Provision the host](#5-provision-the-host)
6. [Verify cluster access and host safety](#6-verify-cluster-access-and-host-safety)
7. [Restore the application](#7-restore-the-application)
8. [Configure automated backups](#8-configure-automated-backups)

## 1. Confirm recovery readiness

Use the latest complete off-device backup from the tested backup workflow. A separate pre-erase download and validation rehearsal is not required; restore validates the selected package before importing data. Confirm the matching immutable release artifact remains available and required operator inputs are accessible under `~/.config/recipe-db/`. Confirm access to the dedicated Google account and backup Desktop OAuth client: the rebuilt Pi will require interactive Drive authorization. Confirm who authorizes erasing the selected USB stick. Rebuild is destructive: the boot device also holds all Pi application data and its current Drive authorization.

## 2. Verify hardware and flash the OS

Supported baseline:

- Raspberry Pi 5, 8 GB RAM; official 27 W USB-C supply, cooling case, Ethernet, and one 128 GB USB stick.
- Raspberry Pi OS Lite 64-bit, ext4 root, default Pi 5 16 KiB pages. The currently tested OS baseline is Debian 13/Trixie; confirm the provisioning scripts support the selected release before rebuilding.

In Raspberry Pi Imager:

- Choose the current supported Raspberry Pi OS Lite 64-bit image for Pi 5 and select the USB stick.
- Configure a non-root administrator (username `piadmin`), strong local password, hostname (`recipe-pi`), locale, and public-key-only SSH. The local network resolves it as `recipe-pi.home`.
- Wi-Fi is optional; Ethernet is preferred.
- Confirm erasure only after checking the selected device. Do not format Linux partitions when Windows prompts after flashing.
- Let Pi Imager complete writing and verification successfully; no separate OS-image checksum step is required.

Use the dedicated SSH key at `~/.config/recipe-db/ssh/recipe-db-pi`; preserve it across a rebuild unless intentionally replacing it. Configure its public key in Pi Imager.

Boot from USB and make the first SSH connection directly from the workstation. This is a one-time host-key enrollment step, not the routine connection method:

```sh
ssh -i ~/.config/recipe-db/ssh/recipe-db-pi -o IdentitiesOnly=yes piadmin@recipe-pi.home
```

Confirm the host is the newly flashed Pi before accepting its SSH fingerprint. Do not trust unverified `ssh-keyscan` output or disable host-key checking. Copy the accepted key entry into the central private directory; provisioning reads its `known_hosts` from there:

```sh
mkdir -p ~/.config/recipe-db/ssh
ssh-keygen -F recipe-pi.home -f ~/.ssh/known_hosts \
  > ~/.config/recipe-db/ssh/known_hosts
chmod 600 ~/.config/recipe-db/ssh/known_hosts
```

After enrollment, use `mise run pi-ssh` for routine interactive access.

## 3. Record the new host identity

On the Pi, check each result as you go:

- `hostname` → `recipe-pi`
- `cat /etc/os-release` → a supported Raspberry Pi OS release
- `uname -m` → `aarch64`
- `findmnt -no SOURCE,FSTYPE,UUID /` → root on the USB device, `ext4`, and its new UUID; record the UUID in the private inventory
- `lsblk -o NAME,TRAN,SIZE,FSTYPE,MOUNTPOINTS,MODEL` → confirm the root device is the intended USB stick
- `ip -br addr` and `ip route` → the expected network address and route
- `sudo -v` → succeeds
- `vcgencmd get_throttled` → `throttled=0x0`

Confirm cooling is installed before sustained workloads.

## 4. Prepare private configuration

Create the private directory structure from the [configuration guide](production-configuration.md#private-workstation-directory). From the repository root:

```sh
umask 077
mkdir -p ~/.config/recipe-db/{deployment,provisioning,ssh,kubeconfig,backup}
chmod 700 ~/.config/recipe-db ~/.config/recipe-db/{deployment,provisioning,ssh,kubeconfig,backup}
```

For a rebuild, retain your existing private inventory and values and update them below. **Do not replace them with templates.** Only on first-time setup, when these files do not exist, copy the templates:

```sh
cp -i provisioning/inventory.example.yml ~/.config/recipe-db/provisioning/inventory.yml
cp -i deploy/pi.yaml ~/.config/recipe-db/deployment/pi-values.yaml
```

Restrict both files:

```sh
chmod 600 ~/.config/recipe-db/provisioning/inventory.yml \
  ~/.config/recipe-db/deployment/pi-values.yaml
```

Update `inventory.yml` to match the Pi Imager settings and the checks above:

- `ansible_host`: `recipe-pi.home`; `ansible_user`: `piadmin`
- Set `operator_ssh_private_key` to `ssh/recipe-db-pi`, relative to `~/.config/recipe-db/`. For an existing inventory, also [adopt the resolver wiring](production-configuration.md#private-workstation-directory). The dedicated operator provisioning command mounts that root at `/home/vscode/.config/recipe-db`; the mount path is container-only.
- `expected_root_uuid`: the UUID you just recorded
- `admin_networks` and `application_networks`: the actual trusted network ranges

Update `pi-values.yaml`:

- Set `piStorage.expectedRootUuid` to the UUID recorded above.
- Update the same UUID in `backup/backup-values.yaml`.
- Set `origin` to the deployment's `https://` URL and set `https.hostname` to the same hostname without the scheme.
- Set private input references as listed in the [configuration inventory](production-configuration.md), preferably relative to `~/.config/recipe-db/`. Backup provisioning copies those source files into `/etc/recipe-db/application-inputs/` and writes those absolute Pi paths into installed values.
- Keep the template's data path, images and resource defaults unless intentionally changing them.

Create `~/.config/recipe-db` before starting the operator provisioning session. Its dedicated container mounts this directory at `/home/vscode/.config/recipe-db`.

## 5. Provision the host

Run the generic provisioning check; it uses the example inventory and does not need the private mount:

```sh
mise run --raw in-devcontainer provisioning check
```

Then, from workstation fish at the repository root, open the dedicated operator provisioning container's SSH-agent Bash shell:

```fish
mise run --raw provisioning
```

In that Bash shell, add the key and run the read-only preflight. Enter the key passphrase and Pi sudo password at the prompts, then review the results:

```sh
ssh-add ~/.config/recipe-db/ssh/recipe-db-pi
ansible-playbook -i ~/.config/recipe-db/provisioning/inventory.yml site.yml \
  --ask-become-pass -e preflight_only=true
```

If preflight passes, provision the host twice; the second run checks repeatability. Then export cluster access:

```sh
ansible-playbook -i ~/.config/recipe-db/provisioning/inventory.yml site.yml --ask-become-pass
ansible-playbook -i ~/.config/recipe-db/provisioning/inventory.yml site.yml --ask-become-pass
ansible-playbook -i ~/.config/recipe-db/provisioning/inventory.yml access.yml --ask-become-pass
```

The access playbook creates `kubeconfig/pi.yaml` with mode `0600`. It is tied to this cluster and must be regenerated if the cluster is replaced.

Expect `changed=2` on repeat runs: the backup kubeconfig is recopied and its context renamed. Investigate other changes or failures.

Every `site.yml` run disables scheduled backups. After maintenance, [verify a backup and re-enable the timer](production-release-cookbook.md#verify-a-backup-then-re-enable-its-schedule).

## 6. Verify cluster access and host safety

From a workstation terminal, open the loopback-only Kubernetes API tunnel:

```fish
mise run pi-kubernetes-tunnel
```

Keep the task running in the foreground. It uses the dedicated Pi key and verified host key in the central SSH directory; stop if host-key verification fails.

In another terminal, check that the node and system pods are ready:

```sh
# The Pi node should be Ready.
mise exec -- kubectl --kubeconfig "$HOME/.config/recipe-db/kubeconfig/pi.yaml" \
  --context recipe-db-pi get nodes -o wide

# System pods should be ready.
mise exec -- kubectl --kubeconfig "$HOME/.config/recipe-db/kubeconfig/pi.yaml" \
  --context recipe-db-pi -n kube-system get pods
```

## 7. Restore the application

If the existing host and disk are trustworthy and only application data needs replacing, use the [existing-cluster restore cookbook](production-existing-cluster-restore.md) instead of rebuilding. Continue here for a lost or suspect host.

First [authorize Drive interactively on the new Pi](google-drive-authorization.md#1-authorize-on-a-new-pi). No authorized rclone config is restored from operator home. Then follow the [production recovery guide](production-kubernetes.md#fresh-deployment-restore), which explains how to download and verify the backup and its matching release artifact. For a cutover release that must be backed up before sign-off, prepare the private backup inputs for that exact artifact and install them with `backup-configure.yml` before importing when possible; this install leaves the timer disabled. See [restore-owned Pi capture and local rehearsal](production-kubernetes.md#restore-owned-pi-capture-and-local-rehearsal) for the retained-Lease capture and exact-package rehearsal. If the verified package was already downloaded before the rebuild, Drive authorization can wait until backup configuration.

Set the paths below to your backup manifest and archive. Use a new directory for restore progress. Restore into the empty cluster—**do not deploy the application first**.

During import, restore blocks public application routes. After the required non-mutating reads pass, it exposes the public read-only site but leaves GraphQL in maintenance and retains its Lease pending operator sign-off. Do not bypass the barrier or use ordinary deployment to reopen writes. HTTPS certificate-challenge access is separate from application access; router forwarding need not be disabled solely to run the guarded restore.

Traefik's Let's Encrypt HTTPS certificate and ACME account key are stored separately from application backups. Preserve that state separately or allow certificate reissuance; see [HTTPS certificate operations and recovery](production-kubernetes.md#https-certificate-operations-and-recovery).

Replace `MANIFEST` and `ARCHIVE` with the matching files obtained through the [recovery guide](production-kubernetes.md#fresh-deployment-restore). Leave the remaining lines unchanged.

```sh
VALUES="$HOME/.config/recipe-db/deployment/pi-values.yaml"
MANIFEST=/absolute/path/to/backup/manifest.json
ARCHIVE=/absolute/path/to/backup/snapshot.tar
BACKUP_ID=$(jq -er .backupId "$MANIFEST")
STATE="$HOME/.config/recipe-db/backup/restore-$BACKUP_ID"
KUBECONFIG="$HOME/.config/recipe-db/kubeconfig/pi.yaml" \
  mise run production-k3d restore "$VALUES" "$MANIFEST" "$ARCHIVE" \
  "$BACKUP_ID" "$STATE" "RESTORE-$BACKUP_ID"
```

If restore fails, keep the target isolated and follow the [failure-recovery procedure](production-kubernetes.md#fresh-deployment-restore). Don't copy PVC data, apply rendered manifests, delete data or release a recovery lock manually to force success. A successful command means the restore is awaiting sign-off, not that writes are open:

```sh
KUBECONFIG="$HOME/.config/recipe-db/kubeconfig/pi.yaml" \
  mise run production-k3d restore-status "$VALUES" "$STATE"
HOLDER=$(jq -er .holder "$STATE/restore-state.json")
```

For a cutover restore, stop here: capturing a Pi backup of the restored release and successfully rehearsing that exact package locally are required before sign-off. Follow the [restore-owned Pi capture and local rehearsal procedure](production-kubernetes.md#restore-owned-pi-capture-and-local-rehearsal). Do not run `restore-reopen` until both steps succeed. For other restores, inspect status and approve reopening only after confirming the intended target, retained Lease, passed read checks and observed maintenance mode:

```sh
KUBECONFIG="$HOME/.config/recipe-db/kubeconfig/pi.yaml" \
  mise run production-k3d restore-reopen "$VALUES" "$STATE" "OPEN-RESTORE-$BACKUP_ID-$HOLDER"
```

If reopening fails or its result is uncertain, inspect status and preserve the state and Lease; do not assume writes stayed blocked or restore the previous backup automatically.

Before sign-off, verify reads:

- Open Recipe DB; view a recipe and its image.
- Search for a recipe.
- Verify sign-in if configured.

After separate operator sign-off and reopening, any write check is operator-directed and outside restore. Then verify:

- Edit a recipe and confirm the change appears.
- Reboot the Pi and confirm Recipe DB becomes accessible again.

## 8. Configure automated backups

After restore acceptance, [authorize Drive](google-drive-authorization.md#1-authorize-on-a-new-pi) if it was not needed in step 7. Keep any authorization already established on this Pi; restoring application data does not change it. Follow [backup-input installation after standalone restore](production-release-cookbook.md#install-backup-inputs-after-a-standalone-restore) to install the operator-prepared backup inputs, verify a capture, and enable scheduled backups with inputs matching the deployed application.
