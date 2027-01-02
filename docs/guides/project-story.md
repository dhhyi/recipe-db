---
publish: true
eleventyNavigation:
  key: Project story
  parent: "Guides: Development"
---

# The story of Recipe DB

<p><img src="../assets/raspberry-pi.jpg" alt="The Raspberry Pi running Recipe DB" width="303"></p>

## Contents

- [A home for recipes](#a-home-for-recipes)
- [A playground for learning](#a-playground-for-learning)
- [A fresh start](#a-fresh-start)

## A home for recipes

I wanted a place to collect recipes and use my own photos, imperfect as they might be. Google Keep worked for collecting recipes, but organizing and sharing them with my family was harder than I wanted it to be. I could have looked for another app, but as a developer, I wanted to build my own.

## A playground for learning

In 2023, I turned that idea into a chance to get back into backend development. Inspired by [Seven Languages in Seven Weeks](https://pragprog.com/titles/btlang/seven-languages-in-seven-weeks/) and [Seven More Languages in Seven Weeks](https://pragprog.com/titles/7lang/seven-more-languages-in-seven-weeks/), I built small services in different languages and tried different tools for [testing their APIs](testing.md). It was also a chance to try [GraphQL](../../graphql/README.md).

The app ran with Docker Compose and devcontainers, but the Julia-based image management service took so long to compile and rebuild that I eventually stopped working on the project.

## A fresh start

In 2026, nearly three years later, I came back with new skills and ideas: practice AI-backed [specification-driven development](issue-planning.md) and run the project on a [Raspberry Pi](production-operations.md) I already had. With AI's help, I rebuilt and slimmed down services while keeping JavaScript to a minimum.

I had also learned more about design. I wanted a coherent experience, with focused components and shared principles, from spacing to styling, even across apps built with different technologies. That became the project's [shared design](shared-styling.md).

The result is still a recipe collection, but also a [full-stack playground](../projects.md) that keeps evolving.
