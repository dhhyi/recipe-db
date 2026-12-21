---
publish: true
eleventyNavigation:
  key: Production Kubernetes
  parent: "Guides: Operations"
  order: 3
---

# Production Kubernetes operations

This guide describes the operational boundaries of Recipe DB's Kubernetes deployment. It is a reference, not a release or recovery procedure; use the [production operations guide](production-operations.md) to choose a workflow.

**Table of contents**

- [Environment boundaries](#environment-boundaries)
- [Runtime modes and access](#runtime-modes-and-access)
- [Release, backup and recovery boundaries](#release-backup-and-recovery-boundaries)
  - [End-to-end backup and recovery rehearsal](#end-to-end-backup-and-recovery-rehearsal)
  - [Snapshot capture](#snapshot-capture)
  - [Verified remote packaging](#verified-remote-packaging)
- [Backup cleanup](#backup-cleanup)
- [Backup-participant development checklist](#backup-participant-development-checklist)
- [Operator configuration and secrets](#operator-configuration-and-secrets)
- [HTTPS and certificate recovery](#https-and-certificate-recovery)
  - [Production HTTPS on the Pi](#production-https-on-the-pi)
  - [Google sign-in on the existing HTTPS application](#google-sign-in-on-the-existing-https-application)
  - [HTTPS certificate operations and recovery](#https-certificate-operations-and-recovery)
- [Local HTTP rehearsal](#local-http-rehearsal)
- [Monitoring](#monitoring)
- [Public ingress boundaries](#public-ingress-boundaries)
- [Check Traefik after a K3s upgrade](#check-traefik-after-a-k3s-upgrade)
- [Deployment behavior](#deployment-behavior)
- [Storage, Pi adaptation and destructive deletion](#storage-pi-adaptation-and-destructive-deletion)

## Environment boundaries

| Environment | Purpose | Boundary |
| --- | --- | --- |
| Docker Compose and project devcontainers | Local development and demo use | Not a production deployment or backup target. |
| Local k3d | Isolated rehearsal of Kubernetes workflows | Disposable; it does not prove Pi hardware, production HTTPS, or real Drive access. |
| Raspberry Pi with K3s | Live production deployment | Changes to the host, public exposure, or application data require the corresponding approved cookbook. |

Use the [Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md) for host replacement, and the [production restore cookbook](../cookbooks/production-restore.md) for fresh-target recovery. Do not treat successful provisioning, rollout, or local rehearsal as production acceptance.

## Runtime modes and access

| Mode | Purpose |
| --- | --- |
| `production` | Normal application operation. An unset mode uses this mode; empty or unsupported values fail startup. |
| `backup` | Application requests and writes are blocked while private maintenance work runs. |
| `testing` | Enables isolated test-reset behavior; never use it for production data. |

Separately, GraphQL can be placed in read-only maintenance during an approved operation. Normal client data operations go through GraphQL and trusted ingress. Backend REST, maintenance, administration, and test-reset operations are not public interfaces. Public static and image delivery is the intended exception. Keep application authorization separate from HTTPS exposure: identity does not itself grant application permissions.

## Release, backup and recovery boundaries

Follow the [production release cookbook](../cookbooks/production-release-cookbook.md) for ordinary releases and backup schedule changes. Use the [infrastructure cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md) for a reviewed incompatible infrastructure change, the [production restore cookbook](../cookbooks/production-restore.md) for a fresh empty target, and the [existing-cluster restore cookbook](../cookbooks/production-existing-cluster-restore.md) only for a trusted existing host.

Operations that can affect application data or access are guarded and require explicit operator decisions. Keep writes blocked and preserve operation state when a result is uncertain; do not bypass a guard, repeat an uncertain import, or assume a reachable page means recovery is complete.

### End-to-end backup and recovery rehearsal

Local rehearsals use disposable k3d clusters and synthetic data to exercise the documented workflows. They do not access the Pi, use production Drive authorization, or prove production hardware, HTTPS, or power-loss recovery. Use the release and restore cookbooks for operator acceptance; rehearsal test inventories and results belong with the test suite or issue record.

### Snapshot capture

Production capture is coordinated with application maintenance. It covers the selected application data and verifies the resulting package before treating it as a backup. It does not include operator secrets, host state, Drive authorization, or HTTPS certificate state. On the Pi, use the [release cookbook](../cookbooks/production-release-cookbook.md); do not manually copy live application volumes or chain lower-level operations to bypass its guards.

### Verified remote packaging

A backup is usable only after its complete manifest and archive have been verified and the remote copy has been checked. A partial transfer or a successful capture alone is not a verified off-device backup. Retrieve and restore through the [production restore cookbook](../cookbooks/production-restore.md).

## Backup cleanup

Deleting a recipe does not synchronously delete every related image or derived record. A guarded cleanup operation removes data no longer referenced by authoritative recipes and may compact eligible image data. This work is separate from the recipe request; do not assume related files disappear immediately.

## Backup-participant development checklist

- Declare each API/backend's role in backup and cleanup, and keep credentials and external caches outside application data.
- Ensure services remain recoverable from their saved data and can rebuild derived state without inventing or overwriting records.
- Keep maintenance and cleanup interfaces private; test-reset behavior must remain testing-only and non-mutating when denied.
- Provide non-mutating health checks and clean shutdown on the container's required signals.
- Exercise backup, restore, failure handling, and read verification in an isolated environment. Never treat rollout status alone as proof that restored data is usable.

## Operator configuration and secrets

The [production configuration guide](production-configuration.md) owns private inputs and their lifecycle. Application backups do not replace operator-held values, credentials, Drive authorization, or certificate state. Keep those inputs private and install them only through the documented release, rebuild, or restore workflow.

## HTTPS and certificate recovery

The Pi serves the application on its configured HTTPS hostname. Keep backend, maintenance, and administrative paths private; router or firewall changes belong to the separately reviewed [infrastructure cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md).

Application backups do not contain the HTTPS certificate or ACME account state. Preserve certificate state separately or allow it to be reissued after recovery. Keep the dedicated [Google Drive authorization cookbook](../cookbooks/google-drive-authorization.md) separate as well: Drive access is authorized on the Pi and is not restored from an application backup.

### Production HTTPS on the Pi

Before accepting a Pi release, verify the trusted HTTPS hostname and certificate, expected application routes, HTTP-to-HTTPS behavior, and that backend and administrative paths remain private. The [release cookbook](../cookbooks/production-release-cookbook.md) owns the ordered acceptance checks.

### Google sign-in on the existing HTTPS application

Google sign-in is optional. When enabled, application roles and permissions remain controlled by the account policy; a successful Google login does not itself grant elevated access. Follow the [authentication and authorization guide](authentication-and-authorization.md) and the [production configuration guide](production-configuration.md) for the applicable policy and private inputs.

### HTTPS certificate operations and recovery

Certificate and ACME state is separate from application data. Protect it independently or plan for certificate reissuance; do not assume a database restore recovers it. The [Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md) and [infrastructure cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md) define the host and exposure boundaries.

## Local HTTP rehearsal

Local Kubernetes rehearsals use HTTP and isolated values. They do not exercise the Pi's public certificate, router, or Drive authorization. Use a disposable cluster and do not copy production credentials into local demo fixtures.

## Monitoring

The public monitoring overview reports observed Kubernetes readiness and traffic; it does not prove every route, user workflow, or the health of a fully unavailable cluster. Keep detailed diagnostics and metrics private. Use the [release cookbook](../cookbooks/production-release-cookbook.md) for application acceptance rather than relying on monitoring alone.

## Public ingress boundaries

The managed ingress exposes only approved application routes. Backend, maintenance, and administrative interfaces remain private. Change public routing or firewall exposure only through the reviewed [infrastructure cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md).

## Check Traefik after a K3s upgrade

After an approved K3s upgrade, confirm the new ingress controller is active, the public HTTPS site is reachable, and private application paths remain inaccessible. A ready node or successful installer alone is not proof that the upgraded ingress is working. Follow [Check Pi infrastructure before rehearsal](../cookbooks/production-release-cookbook.md#check-pi-infrastructure-before-rehearsal) for the ordered checks and stop conditions; do not retry an uncertain upgrade or change public access blindly.

## Deployment behavior

Production deployments use an immutable release artifact and preserve the operator's selected target and storage. Routine releases, host changes, and infrastructure cutovers are separate workflows. A deployment does not authorize router changes, erase existing data, or substitute a new release during restore.

## Storage, Pi adaptation and destructive deletion

Pi application data resides on the provisioned USB storage and is not interchangeable with local rehearsal storage. Local k3d data is disposable: deleting its cluster destroys its data. Preserve anything needed for investigation, verify the exact cluster, and use its configured local values with an exact confirmation:

```fish
mise run production-k3d delete "$LOCAL_VALUES" \
  "DELETE-$LOCAL_CLUSTER-AND-ALL-DATA"
```
