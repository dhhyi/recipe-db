---
publish: true
eleventyNavigation:
  key: design
  parent: "Projects: Frontend"
---

# `design`

Shared UI components and styles, implemented using [Lit](https://lit.dev/) web components with [Blades CSS](https://blades.ninja/) and spacing/layout tools from [Tailwind CSS](https://tailwindcss.com/), documented in [Storybook](https://storybook.js.org/).

## Testing

Run Design's local browser tests with `mise run --raw in-devcontainer design test`. They cover Storybook rendering and `play` assertions, plus standalone browser interaction and visual tests.

## Related documents

- [Design guidelines](../docs/guides/design.md)
- [Shared styling](../docs/guides/shared-styling.md)
- [Storybook and shared-component testing](../docs/guides/testing.md#storybook-and-shared-components)
- [Project overview](../docs/projects.md)
- [`e2e-test` suite](../e2e-test/README.md)
