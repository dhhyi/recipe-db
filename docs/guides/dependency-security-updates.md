---
publish: true
eleventyNavigation:
  key: Dependency security updates
  parent: "Guides: Development"
  order: 8
---

# Dependency security updates

Dependabot provides security updates for supported dependency sources. Review its pull requests and require successful checks before merging.

## Contents

- [Coverage](#coverage)
- [Maintaining coverage](#maintaining-coverage)

## Coverage

The [Dependabot configuration](../../.github/dependabot.yml) covers npm/pnpm, Cargo, Go, pip, Maven, Gradle and GitHub Actions. Its security-only policy disables routine version-update pull requests. The repository must enable the dependency graph, Dependabot alerts and Dependabot security updates in GitHub settings.

Dependabot security updates do not cover Docker/Compose images, Hex/Mix, Elm or devcontainer dependencies, even though Dependabot supports version updates for those ecosystems. LuaRocks, Nimble, opam, Mise pins, embedded tool downloads and OS packages also need separate handling.

## Maintaining coverage

For new supported ecosystems or manifest layouts, update the configuration and its coverage checks. Document unsupported sources in this guide.

Do not edit generated devcontainer or Compose files to update dependencies; change their source configuration instead.
