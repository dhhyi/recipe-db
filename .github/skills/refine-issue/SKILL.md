---
name: refine-issue
description: Refine GitHub issues, classify manual tasks requiring human involvement, revise existing specs, split specs into umbrellas and child specs, restructure umbrellas, or record and revisit standalone or umbrella-scoped decisions. Use when asked to refine, split, or reorganize issues or settle their requirements.
---

# Refine an issue

Follow the canonical [issue process](../../../docs/guides/issue-planning.md). This workflow does not authorize implementation, including documentation edits. If the user mixes refinement and implementation without clear authorization, clarify the next action before proceeding.

During a refinement session, change only GitHub issue artifacts needed to record the agreed specification; do not modify repository files or create commits. Record requested code or documentation changes as implementation scope or acceptance criteria. Begin implementation only when the user explicitly requests it.

Never use the Ask User tool (`ask_user`) during a refinement session. Ask all questions and request all confirmations in chat, including missing issue details, design choices and approval to persist changes. End the turn and wait for the user's reply.

- [Gather context](#gather-context)
- [Refine with the user](#refine-with-the-user)
- [Persist and verify](#persist-and-verify)

## Gather context

1. Require an issue number or GitHub URL. If missing, ask for it.
2. Read the issue, discussion, labels, native parent/sub-issues, blocked-by and relates-to relationships. Read applicable decision contracts, its umbrella's base contract if present, and relevant repository context.
3. Check the [workflow label](../../../docs/guides/issue-planning.md#workflow-labels). An existing spec, manual task, umbrella, or decision is not a reason to stop.
4. Explain the problem, known requirements, relevant decisions, dependencies, and open questions in chat. Distinguish existing agreements from suggestions and unresolved choices.

## Refine with the user

Treat the user as a technical design partner. Refinement is a conversation, not a race to produce a spec. Discuss one coherent topic at a time, incorporate the user's ideas, and iterate before moving on. Do not ask the user to choose a workflow label or approve a spec as a substitute for resolving its design.

- Explore the intended user or operator workflow, including important states, failure handling and consequences. Present relevant alternatives and tradeoffs without limiting the user to suggested choices.
- For UI work, develop and revise wireframes together before specifying the interface. Use lightweight text sketches or another suitable format, covering relevant viewport sizes and interaction states; a wireframe is a discussion aid, not an implemented design. Discuss navigation, controls and accessibility where applicable.
- Discuss relevant technologies, architecture and implementation approaches when they affect the outcome or the user wants a say. Explain constraints and tradeoffs, welcome alternatives, and record agreed decisions. Leave only genuinely minor choices that the user is happy to delegate to implementation.
- Separate agreed requirements from proposals and unresolved questions throughout. A user's interest in becoming a spec does not settle the design, search behavior, technology or other details implied by an agent's suggested option.
- Before drafting a spec, review the material open questions with the user and resolve them through discussion. If they remain open, keep the affected scope as an `idea` or capture it as an unresolved child where appropriate; do not fill gaps with assumptions.

Follow the guide's [workflow labels](../../../docs/guides/issue-planning.md#workflow-labels) and [hierarchy and relationship rules](../../../docs/guides/issue-planning.md#hierarchy-and-relationships):

- For existing plans, ask only about new or affected material questions, not requirements already settled.
- When splitting a spec, preserve the existing issue's identity and overall outcome, propose child scopes and reuse existing issues where appropriate.
- For a spec, respect applicable standalone decisions and the umbrella's base contract; leave implementation choices open only when the user agrees to delegate them.
- For a manual issue, record the required actions and evidence. The label does not imply readiness; do not claim completion until the operator's required actions are verified.
- For an umbrella, identify ordering, dependencies and existing base-contract decisions.
- For a decision, record the chosen approach and alternatives. An owning umbrella must reference the decision as part of its base contract.

## Persist and verify

1. Present the proposed issue content and related changes, then end the turn and wait for confirmation. Announcing a plan is not confirmation; approval to persist refinement is not approval to implement.
2. Update the existing issue's description and metadata according to the guide.
   - When refinement concludes with the issue classified as `spec` or `manual`, move an open issue from **Backlog** to **Todo** as specified in the [issue status workflow](../../../docs/guides/issue-planning.md#issue-statuses).
3. For an umbrella, create the agreed native sub-issues or attach existing ones without duplicating work.
4. Update dependencies and decision relationships according to the [relationship rules](../../../docs/guides/issue-planning.md#hierarchy-and-relationships).
5. Update affected umbrellas, including base-contract links, progress, open questions, next steps and [diagrams](../../../docs/guides/issue-planning.md#umbrella-diagrams).
6. Preserve completion state unless an approved change requires otherwise. Follow the [completion rules](../../../docs/guides/issue-planning.md#completion).
7. Re-read affected issues and verify descriptions, exclusive workflow labels, hierarchy, dependencies, native relates-to relationships, and decision links. Verify diagrams against the diagram rules. For splits, verify that every original requirement and acceptance criterion is still covered and progress is preserved. Report issue links and any incomplete updates explicitly; do not claim success if persistence failed.
