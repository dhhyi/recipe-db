---
publish: true
eleventyNavigation:
  key: Seed local demo data
  parent: "Cookbooks: Development"
  order: 3
---

# Seed local demo data

Use this cookbook to replace the disposable local development cluster's data with the [`demo-data` project's](../../demo-data/README.md) recipes, tags, ratings, inspirations and images.

## Contents

1. [Prepare the local cluster](#prepare-the-local-cluster)
2. [Seed the data](#seed-the-data)
3. [Run non-interactively](#run-non-interactively)
4. [Verify and troubleshoot](#verify-and-troubleshoot)
5. [Related documents](#related-documents)

## Prepare the local cluster

Run workstation commands in fish, from the repository root. Confirm that the selected Docker Compose project is the intended disposable local demo cluster, not production, a shared environment or another user's project.

Start the local development stack if it is not already running:

```fish
mise run dev-up
```

The launcher needs the generated local owner token in `e2e-test/.secrets/auth-tokens.json`, and GraphQL must have loaded the matching account fixture. If the fixture is missing, run `mise run create-auth-test-fixture` and restart GraphQL. See [development identities](../guides/authentication-and-authorization.md#development-identities) for the local policy and identity behavior. Keep these credentials private.

## Seed the data

**This deletes existing recipes, ratings, inspirations, images and tags in the selected local cluster.** Only proceed when that data is disposable.

```fish
mise run seed-demodata
```

The launcher rebuilds the image to include local changes, waits for the services, clears existing data, imports fresh demo data and exits.

If recipes already exist, it asks for confirmation with a `[y/N]` prompt. Answering anything other than `y` or `yes` aborts before deletion. The confirmation checks recipes only: other data is still cleared when no recipes exist.

## Run non-interactively

When recipes already exist and no TTY is attached, the job refuses to delete them and exits with an error instead of prompting. After confirming the target and accepting deletion, explicitly bypass the confirmation:

```fish
env FORCE_DELETE=1 mise run seed-demodata
```

This also skips confirmation in an interactive terminal. It does not limit what is deleted.

## Verify and troubleshoot

Check that the job exits successfully and that [Browse](../../browse/README.md) displays the seeded recipes and photos.

If the launcher reports a missing owner token, follow the linked token-identity setup. For authorization failures, confirm GraphQL has loaded the matching fixture. For unavailable services or import failures, inspect the job output and local service logs before retrying. A failed import can leave partial data; rerunning repeats the deletion procedure.

## Related documents

- [`demo-data` project](../../demo-data/README.md)
- [Development identities](../guides/authentication-and-authorization.md#development-identities)
- [Project overview](../projects.md)
