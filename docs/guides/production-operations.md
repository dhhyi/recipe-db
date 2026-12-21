---
publish: true
eleventyNavigation:
  key: Production operations
  parent: Guides
---

# Production operations

This guide orients contributors and operators to Recipe DB's deployment environments and production workflows. It is a front door, not a procedure: follow the linked cookbooks for ordered steps and safeguards, and the operations reference for technical details.

## Contents

- [Deployment model](#deployment-model)
- [Choose an operational path](#choose-an-operational-path)
- [Supporting references](#supporting-references)

## Deployment model

| Environment | Purpose |
| --- | --- |
| Local Docker Compose and project devcontainers | Everyday development and demo use the local stack; open the devcontainer for the project being worked on to use its tools. See [Getting started](getting-started.md). |
| Local k3d | Isolated rehearsal of Kubernetes deployment, backup and recovery workflows. It does not exercise the production Pi, its hardware, HTTPS or real Drive authorization. See [Production Kubernetes operations](../production-kubernetes.md). |
| Raspberry Pi with K3s | The live production deployment. Its host, application recovery and backup workflows are covered by the operational guides and cookbooks below. |

A successful local rehearsal is not production acceptance.

## Choose an operational path

- **Develop or run the local stack:** Start with [Getting started](getting-started.md).
- **Reflash or replace the production Pi:** Follow the [clean Pi rebuild cookbook](../raspberry-pi-rebuild.md). It covers host provisioning and restoring onto the fresh host.
- **Release an application change:** Use the [production release cookbook](../production-release-cookbook.md) for a routine release. For incompatible infrastructure changes that require a dedicated cutover, use the [production infrastructure cutover cookbook](../production-infrastructure-cutover-cookbook.md) instead.
- **Restore application data:** For a fresh, empty cluster, follow the [production restore cookbook](../cookbooks/production-restore.md). If replacing the host, start with the [Pi rebuild cookbook](../raspberry-pi-rebuild.md). For replacing data on a trusted existing Pi, use the [existing-cluster restore cookbook](../production-existing-cluster-restore.md); if the host or disk is lost or suspect, rebuild it instead.

## Supporting references

- [Production Kubernetes operations](../production-kubernetes.md) is the technical reference for deployment, backup, recovery and local Kubernetes rehearsals.
- [Production configuration and recovery](../production-configuration.md) owns the private operator inputs.
- [Production image releases](../production-releases.md) explains release artifacts and registry access.
- Use the [Google Drive authorization cookbook](../google-drive-authorization.md) for new or broken Pi authorization, and [backup-input dotfiles cookbook](../production-backup-dotfiles.md) for syncing backup inputs.
