---
publish: true
eleventyNavigation:
  key: design
  parent: Projects
---

# `design`

Shared UI component library, implemented using [Lit](https://lit.dev/) web components with [Blades CSS](https://blades.ninja/) and spacing/layout tools from [Tailwind CSS](https://tailwindcss.com/), documented in [Storybook](https://storybook.js.org/).

## Testing

Run Design's local browser tests with `mise run --raw in-devcontainer design test`. They cover Storybook rendering and `play` assertions, plus standalone browser interaction and visual tests.

## Tailwind CSS

The shared `design` project builds the Tailwind stylesheet used by frontend projects. A frontend that loads `/design/styles.css` declares the files or directories containing its utility classes with `tailwind.sources` in the second document of its `.project.yaml`. Use `tailwind.ignore` to exclude paths from scanning and the Design Docker context.

The Tailwind CSS IntelliSense extension is installed in each frontend devcontainer and configured to use `design/src/design.css`, so no copied Tailwind configuration is necessary.

## Related documents

- [Design guidelines](../docs/guides/design.md)
- [Storybook and shared-component testing](../docs/guides/testing.md#storybook-and-shared-components)
- [Project overview](../docs/projects.md)
- [`e2e-test`](../e2e-test/README.md) suite
