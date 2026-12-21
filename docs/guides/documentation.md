---
publish: true
eleventyNavigation:
  key: Documentation standards
  parent: Guides
  order: 1
---

# Documentation standards

This guide is the authoritative standard for repository documentation. It applies to Markdown, issue-facing documentation, skills and agent instructions unless a narrower source explicitly owns a subject.

## Contents

- [Categories](#categories)
- [Placement](#placement)
- [Structure](#structure)
- [Implementation detail](#implementation-detail)
- [Project READMEs](#project-readmes)
- [Integration-test READMEs](#integration-test-readmes)
- [Repository routing surfaces](#repository-routing-surfaces)
- [Publication](#publication)
- [Accuracy and ownership](#accuracy-and-ownership)
- [Reviewer expectations](#reviewer-expectations)

## Categories

Every published or maintained document must have one dedicated category.

**Guides** explain concepts, responsibilities, boundaries, ownership, architecture or decisions. A guide answers what, why and which place. Keep procedures brief or link to a cookbook.

**Cookbooks** give ordered, reproducible procedures with prerequisites, commands, expected results, failure handling and recovery. A cookbook answers how. Put choices and checks in the order readers encounter them.

Do not add a third general category. Split mixed documents: concepts and decisions belong in guides; execution belongs in cookbooks. Specialized project READMEs and issue descriptions are routing surfaces or working records, not substitutes for a guide or cookbook.

## Placement

Place subject documentation near the subject it describes. Keep one source of truth and link to it instead of repeating the facts.

- Put cross-repository standards in `docs/guides/`.
- Put operator or contributor procedures in `docs/cookbooks/`.
- Put subject-local API, development and ownership information in the subject project's README.
- Put architecture overviews and project relationships in the project overview.
- Put test placement and validation policy in `docs/guides/testing.md`.
- Put investigation evidence, test inventories and delivery history in issues or pull requests.

Do not copy an authoritative statement into a skill, agent definition, README or other guide. A skill may define responsibility or pacing, but must derive procedures from an authoritative cookbook or guide.

## Structure

Every guide and cookbook has a table of contents after its introduction. Use a list, not pipe-separated links. Include section and subsection headings (levels 2 and 3), nesting entries to reflect heading depth; omit deeper headings.

- Guides use an unordered list.
- Cookbooks use an ordered list, matching the order and numbering of their procedures.

## Implementation detail

Guides and cookbooks must not contain private implementation structures, helper behavior, test inventories, investigation evidence, migration archaeology or delivery history.

They may contain reader-visible architecture, public contracts, ownership, consequences, operational boundaries and reproducible procedures. Implementation-only configuration or infrastructure mechanics belong in code, scripts or issue/PR evidence rather than published documentation.

When a public contract or procedure changes, update the existing authoritative guide or cookbook. Do not add a second explanation in an implementation summary.

## Project READMEs

Use the lowercase project-directory name as the document title, formatted in monospace. Use the same name and monospace styling in the documentation menu. Publish all project READMEs, including test projects, under **Projects**, not a separate top-level test category. Follow the [documentation-site cookbook](../cookbooks/documentation-site.md#2-opt-in-to-publishing) for publishing steps and category metadata.

Project READMEs have a dedicated layout:

- briefly introduce the project;
- identify the technologies used;
- briefly reference API endpoints when applicable;
- link to the project overview; and
- link to integration-test projects that test the project.

Do not turn project READMEs into long guides or procedural cookbooks. Link to the dedicated source instead of duplicating it. Include execution or task-running instructions only in integration-test READMEs.

## Integration-test READMEs

Integration-test READMEs must link to:

- every project they test; and
- the project overview.

Keep their suite overview short and link to the testing guide for placement and validation policy.

Include the prerequisites needed to run the suite and warn explicitly when it modifies or deletes existing data.

## Repository routing surfaces

`CONTRIBUTING.md` provides short contributor routing and normal proposal requirements. It must link to this guide rather than duplicate these standards.

`AGENTS.md` provides concise agent routing and modification boundaries. It must link to this guide rather than become a second documentation manual.

Other metadata or skill files may enforce an instruction, but they must not become a second source of truth for the documented procedure or policy.

## Publication

Repository Markdown remains usable on GitHub. Publishing is explicit:

- add `publish: true` and navigation metadata to a Markdown file that is intentionally published;
- organize site navigation under four top-level entries: **Home** (the root document), **Guides**, **Cookbooks** and **Projects**; place every other published page under the appropriate entry;
- keep navigation keys unique and hierarchical;
- use ordinary relative links for repository targets;
- let the documentation build route published targets to site pages;
- let unpublished targets link to GitHub; and
- validate local targets and published-page anchors.

External URLs are optional explicitly invoked checks, not normal build dependencies. New assets require a dedicated repository and publishing decision; do not add unapproved assets to this standard.

Use the [documentation-site cookbook](../cookbooks/documentation-site.md) for publishing and validation procedures.

## Accuracy and ownership

The owner of a fact is the document that defines or operates the subject. Update it when the subject changes. Cross-reference the owner; do not maintain competing copies.

Agents must not touch guides or cookbooks merely because implementation changed nearby code. Modify an existing guide or cookbook only when:

- an observable contract changed;
- an ordered procedure changed;
- a placement or ownership rule changed; or
- existing reader-facing documentation became inaccurate.

Add new reader-facing documentation only for an approved, dedicated purpose. Do not create a new guide or cookbook solely to repeat implementation discussion or because code changed. Link the new document into the relevant project overview or subject documentation instead of leaving it disconnected.

Before documentation changes, choose the dedicated owner and reject duplicated, evidence-oriented or implementation-specific additions.

## Reviewer expectations

Documentation changes should be rare and justified. A documentation-placement reviewer should push back unless the addition has a clear reader need and the correct dedicated placement.
