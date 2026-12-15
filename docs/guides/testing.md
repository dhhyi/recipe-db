---
publish: true
eleventyNavigation:
  key: Testing
  parent: Guides
  order: 2
---

# Testing guide

This guide helps contributors and AI agents choose where behavior should be tested and keep script tests targeted. Use it when adding tests or reviewing existing coverage.

Related reading: [Project checks, tests, and formatting](../../CONTRIBUTING.md#project-checks-tests-and-formatting).

## Contents

- [Backend testing](#backend-testing)
- [Frontend testing](#frontend-testing)
  - [Three testing buckets](#three-testing-buckets)
  - [Choosing where a test belongs](#choosing-where-a-test-belongs)
    - [What behavior must the test protect?](#what-behavior-must-the-test-protect)
    - [Does verification require a browser?](#does-verification-require-a-browser)
    - [Does verification require real backend interaction?](#does-verification-require-real-backend-interaction)
    - [When does verification require real-stack E2E?](#when-does-verification-require-real-stack-e2e)
  - [Assertion boundaries](#assertion-boundaries)
    - [Unit tests](#unit-tests)
    - [Browser tests](#browser-tests)
  - [Screenshots and explicit assertions](#screenshots-and-explicit-assertions)
    - [When to use screenshots](#when-to-use-screenshots)
    - [When to use explicit assertions](#when-to-use-explicit-assertions)
    - [When to use both](#when-to-use-both)
  - [Avoiding duplicate coverage](#avoiding-duplicate-coverage)
  - [Checking and updating mocks](#checking-and-updating-mocks)
    - [Checking GraphQL mocks](#checking-graphql-mocks)
    - [Updating mocks when the backend changes](#updating-mocks-when-the-backend-changes)
  - [Revisiting existing tests](#revisiting-existing-tests)
- [Script testing](#script-testing)
- [Infrastructure and operational testing](#infrastructure-and-operational-testing)
- [Test infrastructure](#test-infrastructure)
- [Test credentials](#test-credentials)

## Backend testing

| Boundary | Responsibility |
| --- | --- |
| **Service-local tests** | Verify internal implementation details, such as helper logic or behavior under an injected database failure. |
| **REST integration tests** | Verify the service's observable API contract, including validation, errors, persistence and edge cases. |
| **GraphQL tests** | Verify GraphQL's glue and its own behavior, such as mapping, authorization, error translation and integration between services. |
| **MCP tests** | Verify tool mapping and error conversion locally with mocked GraphQL; use real MCP clients for protocol, session and authorization integration. |

Put service contract cases at the REST boundary rather than repeating them in service-local tests. For example, test tag-name collisions through the REST API, while testing rollback after an injected database failure locally.

GraphQL should not repeat the full REST contract matrix. Keep tests for its distinct responsibilities, including representative real-provider checks for error codes, nullability and partial responses where those are part of the integration. Keep frontend-specific behavior at the frontend boundary and representative cross-service journeys in end-to-end tests.

Likewise, MCP tests protect its adapter and protocol contracts rather than repeating GraphQL or REST business-rule matrices.

## Frontend testing

### Three testing buckets

Frontend coverage has three responsibilities:

| Bucket | Responsibility |
| --- | --- |
| **Unit tests** | Verify deterministic logic, state transitions, transformations, payloads and derived messages without a browser. |
| **Mocked browser tests** | Verify browser-dependent behavior using controlled backend responses, without changing backend data. |
| **Real-stack end-to-end tests** | Verify representative cross-application journeys, actual persistence and real integration boundaries. |

Choose the lowest boundary that reliably protects the intended behavior. Do not repeat the same behavioral coverage across buckets.

The bucket describes what a test verifies, not merely how its environment starts. A mocked browser suite may use an application served by the running stack while intercepting its backend requests.

Keep coverage with the application or component that owns the behavior. Shared-component internals belong with the shared component; application wiring belongs with the application. Follow the [Design testing guidance](../../design/README.md#storybook) for Storybook and standalone component-browser tests.

### Choosing where a test belongs

#### What behavior must the test protect?

Describe the observable contract and the regression the test should catch before choosing a tool or fixture.

Classify the behavior, not the existing test file. A test containing several responsibilities may need splitting.

Organize test files around cohesive behavioral responsibilities, with names that make their purpose clear. When adding or relocating coverage, review whether it belongs in the existing file or a separate focused file. Do not collect unrelated scenarios in one large suite merely because they exercise the same application. A representative E2E journey may span several behaviors when their integration is the contract being tested.

#### Does verification require a browser?

If the behavior can be verified reliably through deterministic inputs, outputs or state transitions, use unit tests.

Examples include:

- Comparing edited state with a saved baseline.
- Constructing a save payload.
- Selecting an error message from a response.

Use browser coverage when the contract depends on real rendering, layout, focus, user interaction, animation or native browser behavior.

A browser test is not justified solely because the result eventually appears on screen. Conversely, testing state alone does not verify that browser controls are wired correctly.

#### Does verification require real backend interaction?

If controlled responses can faithfully verify the browser behavior, use mocked browser tests.

Examples include:

- Controls remaining disabled while a save is pending.
- Error feedback and retry interaction.
- Focus restoration and unsaved-change prompts.

Mock all relevant backend requests. Unexpected requests must fail the test rather than reach a real backend. Mocks and mutable test state must be isolated between tests.

Mocked success verifies the frontend's response handling; it does not prove that data was persisted.

#### When does verification require real-stack E2E?

Use real-stack E2E when the contract depends on real integration, such as:

- Creating or editing a recipe and observing persisted changes in another application.
- Navigating between applications and verifying their integration.
- Representative assembled-page rendering that protects a distinct integration risk.

Real-stack E2E is also appropriate when faithful mocking would require disproportionately complex or fragile fixtures.

Keep E2E journeys focused. They should not repeat exhaustive lower-level permutations.

### Assertion boundaries

Assert the contract exposed at the chosen boundary, rather than incidental implementation details.

#### Unit tests

- Assert logic, state transitions, outputs and payloads.
- Avoid incidental internal structure that is not part of the tested contract.

#### Browser tests

These rules apply to both mocked browser tests and real-stack E2E tests:

- Assert observable outcomes, not CSS classes or private application state. Tailwind utility classes are implementation details, not proof of visibility, sizing or interaction behavior.
- Assert browser-calculated geometry when it verifies a meaningful requirement, such as no horizontal overflow or a minimum interactive target size. Avoid incidental pixel values that are not part of the contract.

Register independent Playwright scenarios as separately named parameterized tests rather than looping over them inside one test. This gives each case its own report and retry; isolate fixtures and mutable data as appropriate.

Keep sequential journeys, collection assertions and shared-state or cross-user isolation checks together. Loops are appropriate for collections or repeated actions in a journey, but explicit steps may be clearer. Runtime-discovered Storybook stories may remain together in a smoke test. Parameterization does not change the E2E suite's shared-stack sequencing requirements.

Within those boundaries:

- **Mocked browser tests** assert rendered behavior, accessibility, focus, interaction and frontend requests to mocked backends.
- **Real-stack E2E tests** remain black-box: assert what a user or external consumer can observe, including cross-application navigation and real persistence. Avoid exhaustive lower-level cases.

E2E fixtures disable View Transitions by default, and the Playwright configuration requests reduced motion. Tests specifically covering View Transitions opt in with `test.extend({ viewTransitions: true })`; tests covering CSS motion also select `reducedMotion: "no-preference"`.

Browse, image-editor, recipe-editor and E2E Playwright suites select profiles through explicit filename suffixes:

- `*.mobile-desktop.spec.js`: browser interaction journeys on mobile and desktop, including search, history, tags, and native intersection loading.
- `*.desktop.spec.js`: desktop-specific mouse interactions, device-independent browser/HTTP checks, and single-run shared-layout or Storybook smoke coverage.
- `*.mobile.spec.js`: touch-specific interaction coverage.
- `*.nojs.desktop.spec.js`: no-JavaScript coverage once, with JavaScript explicitly disabled. A focused layout check may set a narrower viewport.
- `*.visual.spec.js`: mocked-browser appearance coverage across mobile, landscape, tablet, and desktop, preserving each scenario's roles.

Let projects supply device settings rather than repeating device loops inside a suite.

The root [`playwright-profiles.js`](../../playwright-profiles.js) is the source for shared device settings and project selection. `mise run sync-playwright-profiles` copies it beside every project-root `playwright.config.js`, with a generated-file warning. `mise run sync` includes this task. Edit only the root source: project copies are Git-ignored and keep Docker build contexts project-local.

Import `playwrightProjects` from `./playwright-profiles.js`. Call `playwrightProjects(devices, { visuals: true })` for the four-profile visual matrix, or `playwrightProjects(devices)` for mobile/desktop journeys. Pass `devices` from the consuming project's `@playwright/test`; the shared source has no separate Playwright dependency.

| Profile | Viewport (CSS px) | Emulation | Theme |
| --- | --- | --- | --- |
| `mobile` | 390 x 844 | Pixel 7, mobile and touch | Light |
| `mobile-landscape` | 844 x 390 | Pixel 7 landscape, mobile and touch | Light |
| `tablet` | 768 x 1024 | Desktop Chrome with touch, not iPad emulation | Dark |
| `desktop` | 1280 x 900 | Desktop Chrome | Light |

These are Chromium profiles, not cross-browser or physical-device coverage. All use `de-DE` and `Europe/Berlin`. Roles, JavaScript disabling, motion settings, backend isolation, concurrency and screenshot styles remain explicit suite/project responsibilities. Local tooling may use `playwrightProfiles(devices)` directly to retain intentional overrides without filename filtering.

### Screenshots and explicit assertions

Screenshots are an assertion method, not another testing bucket. Both mocked browser tests and real-stack E2E tests may use them.

#### When to use screenshots

Use screenshot comparisons when the contract is approved appearance, including spacing, typography, colors and composition.

#### When to use explicit assertions

Use explicit assertions when the contract is a specific behavioral or layout requirement, including visibility, focus, interaction or required size constraints.

These assertions protect requirements independently of the screenshot baseline. Accepting a changed screenshot must not make a violated requirement pass.

#### When to use both

Combine screenshots and explicit assertions when they protect distinct contracts: approved appearance and specific requirements within that appearance. Do not add assertions for every CSS property or pixel already represented in a screenshot.

Follow the [screenshot baseline rules](../../CONTRIBUTING.md#e2e-screenshot-baselines). Review baseline changes against the intended appearance and requirements rather than accepting them solely because the implementation changed.

### Avoiding duplicate coverage

Give each behavioral contract a clear testing home.

Higher-level tests will naturally exercise lower-level functionality. That is acceptable when they verify a distinct boundary. Repeating the same edge cases and assertions at several levels is not.

Keep exhaustive logic cases in unit tests, browser-specific cases in mocked browser tests, and representative real integration journeys in E2E.

### Checking and updating mocks

#### Checking GraphQL mocks

The shared GraphQL mock server validates actual operations and mock responses against its distributed schema during browser tests. Projects using it may rely on this runtime validation rather than duplicating it in `check`. Run all mocked browser tests in CI so their mocks are validated.

Other mocked browser projects must declare `graphqlSchema` in their metadata and use a GraphQL parser and schema-aware validator to validate queries, mutations and response data against the distributed schema, including selected fields and their types. Explicit mock documents can be validated in `check`; mocks identified by operation name and variables must be validated against the actual request document during browser tests, without requiring the application's operations file. Checking JSON syntax or matching field names alone is not sufficient. See the [schema distribution](../../CONTRIBUTING.md#generated-source-synchronization) and [project script contract](../../CONTRIBUTING.md#project-checks-tests-and-formatting).

A GraphQL response can contain both data and errors. Compose mocks to reflect real backend responses, including scenarios where some data is available despite an error.

Write mock responses for the scenario being tested. There is no need to record real responses or run every mocked scenario again against a real backend. Existing API and service contract tests check the real backend.

#### Updating mocks when the backend changes

Passing schema validation does not prove that a mock matches the backend's behavior. For example, a mock can use the right field types but return an error code that the backend no longer uses.

When backend behavior changes, check the mocks for that behavior and update them too. This includes changed error codes, returned fields and which data remains available after an error.

### Revisiting existing tests

Revisit a test's placement when the behavior or its owner changes. For example:

- Behavior moves from an application into a shared component.
- Logic is extracted into a helper with unit coverage.
- A test grows to cover several unrelated responsibilities.
- New coverage makes an existing test redundant.

Apply the same placement questions as for a new test. Its current location is not a reason to keep it there.

Before moving or removing coverage, identify the behavior and boundaries it protects. A test may be removed without replacement if its value does not justify its maintenance cost and the remaining risk is acceptable. Otherwise, confirm that existing coverage or a tested replacement still protects those behaviors and boundaries. Keep higher-level coverage when it verifies a distinct integration contract, even if the underlying logic now has unit tests.

## Script testing

Declare ignored generated files needed by a suite as exact paths in [the script input manifest](../../.scripts/tests/groups.yaml). They must exist before BUILD generation; glob patterns only discover non-ignored files.

Each Bats suite must complete in at most three minutes so it remains useful for targeted testing. When adding, changing, or relocating script tests, review each affected suite as a whole; split or improve a suite that exceeds the limit without losing its behavioral coverage.

Measure each affected suite's wall-clock time with a complete, uncached run using the normal configuration, for example:

```sh
/usr/bin/time -p mise run --raw bazel test --nocache_test_results --test_output=errors //:test_scripts_suite_production-k3d-backup
```

Use the reported `real` time, not a cached Bazel result or a subset of tests. Record the command, elapsed time, result, and skipped or opt-in tests in the validation evidence. A failed run or missing timing does not establish compliance. Report over-limit or unverified suites as unresolved; do not claim the limit is met.

## Infrastructure and operational testing

Classify tests by the boundary they verify, not their runner. Shell or Bats orchestration can exercise real infrastructure; stubbing commands does not prove that infrastructure works.

| Boundary | Responsibility |
| --- | --- |
| **Script regression tests** | Verify guards, sequencing and failure cleanup with controlled command responses. |
| **Real infrastructure integration** | Use real dependencies when routing, protocol behavior, event delivery or outage recovery is the contract. See the [validation tasks](../../.mise/tasks/validation.toml) and [authentication verification](../browser-authentication.md#session-lifecycle-and-verification-status). |
| **Image and migration contracts** | Verify the built image and data transformation. Keep migration behavior with its migrator, separate from generic synthetic packaging checks; see [production image releases](../production-releases.md). |
| **Operational rehearsals** | Verify deployed wiring, persistence, upgrades and recovery with real workloads. Follow the [protocol smoke](../production-kubernetes.md#what-the-protocol-smoke-verifies) and [backup/recovery rehearsal](../production-kubernetes.md#end-to-end-backup-and-recovery-rehearsal) contracts. |

Use the smallest real environment that proves the contract. Reserve full rehearsals for risks lower-level tests cannot establish, rather than repeating their exhaustive cases. Use owned, isolated test resources, bound waits and report cleanup failures.

Compose image health checks verify local service availability; startup dependencies wait for healthy prerequisites. They do not prove ingress routing, required assets, or Search index readiness. Integration tests retain checks for those behaviors and for fixture and mock routing. Kubernetes probes and message-bus restart checks use separate environments and remain independent of Compose startup.

Asset and configuration checks, such as PWA icon dimensions or provisioning input validation, belong in their owning project's local tests; they do not require another testing layer.

## Test infrastructure

Keep fixtures and test tooling simple. Prefer application tests that exercise them over separate tests of test infrastructure. Add focused infrastructure tests only when they protect a meaningful risk not already covered by application tests; avoid exhaustive meta-testing.

Set `graphqlMock: true` for fail-closed GraphQL mock routing; this also replaces the real GraphQL branch with `graphql-mock` in that suite's integration cache dependencies.

## Test credentials

Use generated credentials dedicated to isolated test clusters, never production credentials. Test credentials may appear in local and CI logs or artifacts; do not add redaction machinery or disable useful diagnostics solely to hide them. This does not apply to production or shared-environment credentials.
