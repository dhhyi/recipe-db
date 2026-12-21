---
publish: true
eleventyNavigation:
  key: Production operations
  parent: "Guides: Operations"
  order: 1
---

# Production operations

This guide orients contributors and operators to Recipe DB's deployment environments and production workflows. It is a front door, not a procedure: follow the linked cookbooks for ordered steps and safeguards, and the operations reference for deployment boundaries.

## Contents

- [Deployment model](#deployment-model)
- [Choose an operational path](#choose-an-operational-path)
- [Supporting references](#supporting-references)

## Deployment model

The project uses Docker Compose with per-project devcontainers for development and demo use, local k3d for Kubernetes rehearsals, and K3s on a Raspberry Pi for production. See [Production Kubernetes operations](production-kubernetes.md) for the environment boundaries. A successful local rehearsal is not production acceptance.

## Choose an operational path

- **Develop or run the local stack:** Start with [Getting started](getting-started.md).
- **Reflash or replace the production Pi:** Follow the [clean Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md). It covers host provisioning and restoring onto the fresh host.
- **Release an application change:** Use the [production release cookbook](../cookbooks/production-release-cookbook.md) for a routine release. For incompatible infrastructure changes that require a dedicated cutover, use the [production infrastructure cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md) instead.
- **Restore application data:** For a fresh, empty cluster, follow the [production restore cookbook](../cookbooks/production-restore.md). If replacing the host, start with the [Pi rebuild cookbook](../cookbooks/raspberry-pi-rebuild.md). For replacing data on a trusted existing Pi, use the [existing-cluster restore cookbook](../cookbooks/production-existing-cluster-restore.md); if the host or disk is lost or suspect, rebuild it instead.

## Supporting references

- [Production Kubernetes operations](production-kubernetes.md) is the reference for deployment, backup, recovery and local Kubernetes rehearsal boundaries.
- [Production configuration and recovery](production-configuration.md) owns the private operator inputs.
- [Production image releases](production-releases.md) explains release artifacts and registry access.
- Use the [Google Drive authorization cookbook](../cookbooks/google-drive-authorization.md) for new or broken Pi authorization, and the [backup-input dotfiles cookbook](../cookbooks/production-backup-dotfiles.md) to sync private backup inputs.
