---
publish: true
eleventyNavigation:
  key: Production image releases
  parent: "Guides: Operations"
  order: 4
---

# Production image releases

This guide explains how to identify and rely on a production release artifact. For ordered release steps, use the [production release cookbook](../cookbooks/production-release-cookbook.md); for an infrastructure cutover, use the [cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md).

**Table of contents**

- [Artifact identity](#artifact-identity)
- [Get and verify a release](#get-and-verify-a-release)
- [Registry access](#registry-access)

## Artifact identity

A published release is an immutable artifact that identifies a source revision and its production images. Use the exact artifact digest reported by the successful publication workflow, for example:

```text
ghcr.io/dhhyi/recipe-db-releases@sha256:<artifact-digest>
```

Do not deploy by a discovery tag such as `sha-<revision>` or a compatibility tag such as `latest`; tags can move, while the digest identifies the selected artifact. Retain the artifact and referenced images for as long as a release may be needed for recovery.

## Get and verify a release

The [production release cookbook](../cookbooks/production-release-cookbook.md) defines the normal release sequence and its acceptance gates. For a reviewed infrastructure cutover, follow [step 1 of the cutover cookbook](../cookbooks/production-infrastructure-cutover-cookbook.md#1-prepare-the-candidate-and-recovery-inputs) to retrieve the exact candidate artifact and verify its source revision before proceeding.

If publication reports an error, do not infer success from a tag or a partially uploaded image. Stop and resolve the publication result using the applicable cookbook before changing production.

## Registry access

Production workloads must be able to retrieve the release artifact and its referenced images from GHCR. Confirm anonymous read access before relying on a new release; an authenticated operator pull does not prove that the Pi can retrieve it. If access fails, resolve package visibility or publication before deployment rather than adding credentials to application workloads.
