---
publish: true
eleventyNavigation:
  key: Issue planning and workflow
  parent: "Guides: Development"
  order: 3
---

# Issue planning and workflow

Use GitHub issues to capture and refine future work. Issue types describe the kind of work; workflow labels describe its definition, structure or execution requirements. Open and closed states track completion.

## Contents

- [Planning and authorization](#planning-and-authorization)
- [Workflow labels](#workflow-labels)
- [Issue statuses](#issue-statuses)
- [Issue types](#issue-types)
- [Hierarchy and relationships](#hierarchy-and-relationships)
- [Umbrella diagrams](#umbrella-diagrams)
- [Completion](#completion)

## Planning and authorization

Present proposed issue content and related metadata or hierarchy changes, then wait for a separate confirmation before applying them. Implementation, including documentation edits, requires separate authorization. Clarify mixed requests when authorization is unclear.

Revise existing issues in place, preserving discussion, settled requirements, acceptance criteria and progress unless changes are agreed. Separate automatable work from human-only steps when practical.

## Workflow labels

Every issue in this process has exactly one workflow label. Other metadata labels may coexist.

- **`idea`:** Problem or wish, context and desired outcome. Research and unresolved requirements stay ideas; implementation hints are optional.
- **`umbrella`:** Overall outcome, scope, completion criteria, native children, base-contract decisions and dependency diagram.
- **`spec`:** Settled scope, behavior, constraints, dependencies and verifiable acceptance criteria for autonomous implementation. Minor implementation choices remain open.
- **`manual`:** Required human actions or approvals, prerequisites, evidence, safety boundaries and unresolved requirements. Human-only steps must be performed by the operator; assistance may prepare and support them. Blockers still apply.
- **`decision`:** Agreed context, approach, alternatives and consequences. May stand alone or belong to an umbrella; affected specs must conform.

```mermaid
flowchart TD
    Idea[Standalone idea] --> Spec[spec]
    Idea --> Umbrella[umbrella]
    Idea --> Manual[manual]
    Idea --> Decision[decision]
    Spec -->|Requires direct human involvement| Manual
    Spec -->|Split, preserving settled scope| Umbrella
    Umbrella -.->|Create native sub-issues| Child[Scoped idea]
    Umbrella -.->|Preserve settled split-out scope| ChildSpec[spec]
    Child --> ChildSpec[spec]
    Child --> Manual
    Child --> Decision
    Child --> Nested[umbrella]
    Decision -.->|Defines base contract| Umbrella
```

Solid arrows change workflow labels; dashed arrows create children or reference contracts, not blockers. Nodes represent workflow categories, not individual issues.

Replace the workflow label only when the category changes; preserve other metadata except for the [decision type rule](#issue-types). Resolve missing or conflicting workflow labels with the operator.

## Issue statuses

Issue status tracks execution progress, independently of issue type and workflow labels. It is separate from the issue's open or closed state. The repository's RecipeDB project syncs its **Status** field with matching native issue statuses; keep the two in sync by changing the issue status or moving its project item to the matching option.

Use these transitions:

| When | Native issue status |
| --- | --- |
| Work is captured but not yet refined | **Backlog** |
| Refinement is concluded and the workflow label is set to `spec` or `manual` | Move from **Backlog** to **Todo** |
| Authorized implementation is starting and blockers are resolved | **In progress** |

Only make the refinement transition from **Backlog**; preserve an issue's other existing status. Assigning `idea`, `umbrella` or `decision` does not by itself move an issue to **Todo**. A `manual` issue can be **Todo** while its documented human actions remain to be done.

Project synchronization only applies when a project's **Status** option matches the native issue status. Do not assume changing a workflow label changes issue status, or that a project column with a different name will sync.

## Issue types

Assign one of these native GitHub issue types when creating or refining a non-decision issue:

| Type | Use when the primary outcome is | Examples |
| --- | --- | --- |
| **Feature** | A new capability for visitors, editors, API clients or operators. | Recipe collections, an editor image gallery, new telemetry and dashboard insights. |
| **Improvement** | Making an existing capability simpler, faster, clearer or more maintainable. | Drag-and-drop for existing button-based reordering, recurring build-cache housekeeping, WebMCP discovery of existing website actions. |
| **Bug** | Correcting behavior that violates an established or reasonably expected contract. | Configuration paths that unexpectedly depend on one workstation's absolute home directory. |
| **Task** | Supporting work, assessment, preparation, routine execution or enforcement of repository standards. | Feasibility research, forwarding established operations through GraphQL or MCP, synchronizing Python versions. |

- Classify each issue by its own primary outcome, not its parent, size, implementation layer or title verb. A child is not automatically a Task, and an umbrella is not automatically a Feature.
- Distinguish introducing a capability from carrying it through a required access layer. Forwarding an established operation is usually a Task; genuinely new behavior in that layer may be a Feature.
- New telemetry sources and useful dashboard views are Features when they add information for analysis, not merely transport existing information.
- An assessment that may recommend no change is a Task. Investigative wording alone does not make an issue a Task when its scope includes delivering a capability or improvement.
- Issues labeled `decision` must have no native type: their outcome is an agreement, not implementation. Exclude them from missing-type checks. When changing to or from the `decision` workflow label, clear or assign the native type accordingly.
- Type and workflow label are independent for other issues: a Feature can be `idea`, `spec`, `manual` or `umbrella`. Changing readiness does not by itself change the native type.

## Hierarchy and relationships

- Add, remove or change native issue relationships (parent/sub-issue, blocked-by or relates-to) only with explicit operator authorization covering those changes. General refinement approval does not authorize undisclosed relationship changes.
- Preserve blocked-by relationships after prerequisites close or merge; GitHub handles whether they currently block work. Completion alone never authorizes relationship cleanup.
- Only umbrellas may have native sub-issues. If a child becomes an umbrella, attach its children directly to that new umbrella, not to ordinary issues.
- Model dependencies with GitHub's native **blocked by** relationships, not labels or diagrams alone. These may cross umbrella boundaries or involve standalone ideas and specs.
- When relating issues that are not blockers or parent/child, use GitHub's native **Relates to** relationship. A prose or Markdown reference alone does not establish this relationship; keep references in descriptions when useful for context.
- Relate standalone decisions to affected issues natively and link the contract in their descriptions. Do not create an umbrella solely to hold a decision.
- Supersede material changes to accepted decisions in a new linked decision; preserve history and review affected specs.
- When splitting a spec, convert it into an umbrella and map every original requirement and acceptance criterion to children or overall completion criteria. Preserve settled child specs. Fully settled split-out scopes may be specs directly; unresolved children start as ideas.
- Review incoming and outgoing dependencies and update affected umbrellas when restructuring.

In GitHub issue descriptions, reference issues using GitHub's autolink syntax (`#123` in this repository, `owner/repo#123` elsewhere) instead of manually titled Markdown links. In lists, GitHub can show the current title and state. Mermaid diagrams are excluded; follow the diagram rules below.

## Umbrella diagrams

Every umbrella includes a Mermaid `flowchart TD` of its direct children:

- Node labels contain only the issue number and current title.
- Color closed issue nodes using `classDef closedIssue fill:#e6d9f7,stroke:#8250df,color:#1f2328` and assign them the class, for example `class I123,I456 closedIssue`. Leave open issue nodes unstyled and omit a legend.
- Each issue node links to its GitHub URL with a `click` directive.
- Arrows run prerequisite-to-dependent and match native blockers; contract references are not automatically blockers.
- Document external dependencies separately. No PR references or other metadata belong in the diagram.

Whenever a child, dependency or decision changes, update the umbrella's main description and diagram in the same task, not only its comments. Manual children retain native hierarchy and dependencies; keep workflow metadata outside diagram node labels.

## Completion

- Implement specs only after authorization, settled material requirements and resolved blockers.
- Verify acceptance criteria, but keep PR-backed issues open with `Closes #…` in the PR description. Direct closure requires an explicit request.
- Tests, commits and publication mean **implemented, awaiting review**, not complete. Keep umbrella progress and blockers pending until merge.
- Close accepted decisions after approval, manual tasks after verified human actions, and umbrellas after their overall completion criteria are met.
- Refinement alone never completes implementation.
