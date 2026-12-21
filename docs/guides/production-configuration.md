---
publish: true
eleventyNavigation:
  key: Production configuration
  parent: "Guides: Operations"
  order: 2
---

# Production configuration

This guide is the source of truth for operator-held production inputs: what to preserve, what is generated, and which workflow installs each input. For ordered operations, use the [release cookbook](../cookbooks/production-release-cookbook.md), [Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md), or [restore cookbooks](../cookbooks/production-restore.md).

**Table of contents**

- [Private workstation directory](#private-workstation-directory)
- [Input ownership and recovery](#input-ownership-and-recovery)
- [Choose the operational workflow](#choose-the-operational-workflow)

## Private workstation directory

Keep operator configuration outside the repository in `~/.config/recipe-db/`. Restrict the directory to the operator (`0700`) and private files to the operator (`0600`). Do not copy production inputs into the repository's development `.secrets/` fixtures.

| Private input | Purpose |
| --- | --- |
| `deployment/pi-values.yaml` | Production release, HTTPS origin, and references to application inputs. Start from the repository's Pi values; keep the operator-specific values private. |
| `deployment/auth-accounts.json` | Application account policy. |
| `deployment/google-oauth-client-secret` and `deployment/oauth2-cookie-secret` | Optional Google sign-in secrets. Keep both out of values files and backups. |
| `deployment/acme-account-email` | Contact address used for HTTPS certificate issuance and renewal. |
| `provisioning/inventory.yml` | Pi identity and host-specific provisioning settings. |
| `ssh/recipe-db-pi` and `ssh/known_hosts` | Operator SSH key and verified Pi host key. |
| `kubeconfig/pi.yaml` | Generated cluster administrator credential; recreate it from the live Pi when needed. |
| `backup/backup.json`, `backup/backup-values.yaml`, and `backup/backup-release-ref` | Backup service settings and the immutable release to capture. |
| `backup/drive-oauth-client.json` | Dedicated Google Drive OAuth client credentials for backups; keep encrypted and separate from application sign-in credentials. |

In `provisioning/inventory.yml`, reference the SSH key as `ssh/recipe-db-pi`. Existing inventories may retain a legacy `ansible_ssh_private_key_file`; adding `operator_ssh_private_key` alone does not override it. Replace the legacy setting with the resolver shown in the [provisioning inventory example](../../provisioning/inventory.example.yml).

Use the repository's provisioning and release procedures to prepare these inputs. Do not copy secrets into chats, issue comments, release notes, or shared logs.

Production values use the public HTTPS hostname as the application origin. When Google sign-in is enabled, preserve its client credentials and cookie secret separately; when it is disabled, those inputs remain optional.

## Input ownership and recovery

- Repository templates and examples describe supported settings; operator files hold the Pi-specific values and secrets.
- Application backups contain application data, not operator configuration, SSH keys, kubeconfig, Drive authorization, or HTTPS certificate state.
- Google Drive authorization is created and retained on the Pi. Reauthorize after a host rebuild or lost authorization, not after an ordinary release or application-data restore. Follow the [Google Drive authorization cookbook](../cookbooks/google-drive-authorization.md).
- HTTPS certificates and ACME account state are separate from application backups. Preserve them independently or allow certificate reissuance; see [HTTPS certificate operations](production-kubernetes.md#https-certificate-operations-and-recovery).
- Provisioning and backup-input installation leave scheduled backups disabled. Use the [release cookbook](../cookbooks/production-release-cookbook.md) to verify a backup and enable the schedule when appropriate.

## Choose the operational workflow

- For a lost or replaced host, use the [Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md).
- For a fresh, empty cluster, use the [production restore cookbook](../cookbooks/production-restore.md).
- For replacing application data on a trusted, existing Pi, use the [existing-cluster restore cookbook](../cookbooks/production-existing-cluster-restore.md).
- For routine releases or backup-input updates, use the [production release cookbook](../cookbooks/production-release-cookbook.md).
