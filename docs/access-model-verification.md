# Access-model verification

This reference consolidates evidence about Recipe DB's authorization behavior for maintainers and operators assessing the access model. It includes prior component checks and operator observations alongside dated targeted verification; it is not final access-model acceptance or go-live approval. See [browser authentication](browser-authentication.md) for the user-facing identity contract and [production Kubernetes operations](production-kubernetes.md) for deployment procedures.

**Table of contents**

- [Permission contract](#permission-contract)
- [Evidence sources and tested configurations](#evidence-sources-and-tested-configurations)
- [Coverage map](#coverage-map)
- [Operator-confirmed browser results](#operator-confirmed-browser-results)
- [Access-model checklist reconciliation](#access-model-checklist-reconciliation)
  - [Route and ingress verification (2026-11-06)](#route-and-ingress-verification-2026-11-06)
  - [VS Code/Copilot MCP client verification (2026-11-06)](#vs-codecopilot-mcp-client-verification-2026-11-06)
  - [Public-only indexing and anonymous markup (2026-11-06)](#public-only-indexing-and-anonymous-markup-2026-11-06)
  - [Ratings and GraphQL partial responses (2026-11-06)](#ratings-and-graphql-partial-responses-2026-11-06)
  - [Access matrix, transport, recovery and browser history (2026-11-06)](#access-matrix-transport-recovery-and-browser-history-2026-11-06)
  - [Integrated mock-OIDC lifecycle and dependency outages (2026-11-06)](#integrated-mock-oidc-lifecycle-and-dependency-outages-2026-11-06)
- [Remaining acceptance and known limitations](#remaining-acceptance-and-known-limitations)
- [Operating and recovery instructions](#operating-and-recovery-instructions)
  - [Verified Google setup and evidence method](#verified-google-setup-and-evidence-method)

Evidence is consolidated through 2026-11-06 for [#52: Verify and document the complete access model](https://github.com/dhhyi/recipe-db/issues/52). Historical component checks and operator observations are reused; new targeted runs are identified individually below.

## Permission contract

GraphQL is the permission authority for the website, MCP and API clients. Authorization follows the effective configured role, not the login mechanism.

| Operation | Anonymous | Member | Owner |
| --- | --- | --- | --- |
| Public recipes, metadata, images, inspirations, search and rating aggregates | Allow | Allow | Allow |
| Own rating lookup and submission/update | Deny | Allow | Allow |
| Recipe, import, inspiration and image management | Deny | Deny | Allow |
| Private backend testing resets through GraphQL/MCP/public ingress | Deny | Deny | Deny |

Backend reset and maintenance APIs remain private and mode-restricted.

The startup-loaded, read-only `/run/secrets/auth-accounts.json` is the sole server-side policy source. Credential-free member/owner roles are supported deliberately; all credential-free callers share one identity. Token IDs and Google issuer/subject identify voters independently of role, display name or email. No voter directory, caller-selected rating author or Google-bound MCP token is part of this model.

## Evidence sources and tested configurations

| Source | Evidence and limits |
| --- | --- |
| [Application enforcement implementation](https://github.com/dhhyi/recipe-db/pull/80), merged as `b9aae7c` | Reported passing ratings integration (21 scenarios), authenticated GraphQL (31), search (11), two-member browser ratings including absent-vote null, auth-context E2E, three real-Traefik ingress tests, project checks and CodeQL (zero alerts). Its historical MCP write failures were explicitly handed to the later MCP implementation, not counted as passes here. |
| [MCP implementation](https://github.com/dhhyi/recipe-db/pull/88), merged as `3b8bf96` | Adds request-local token forwarding and permission/concurrency/upload regressions. [Existing quality checks](https://github.com/dhhyi/recipe-db/actions/runs/40771991077/job/123111316761) and ARM64 validation succeeded. The inspected quality log includes MCP source checks, not a live pytest result; do not infer a live MCP scenario count from that job. The operator reports existing automated MCP permission verification; no duplicate suite was run for this documentation. Real Copilot/VS Code setup is explicitly unverified in the merged implementation. |
| [Physical Pi deployment evidence](https://github.com/dhhyi/recipe-db/issues/45) | Actual ARM64 Pi runtime evidence belongs here, separately from image manifests or cross-platform build checks. The current Google browser observations below were made against the physical Pi. |
| [HTTPS/network and credential evidence](https://github.com/dhhyi/recipe-db/issues/44) | Existing trusted HTTPS/isolation and rotation evidence includes rejection of both old bearer secrets, retained-principal vote continuity and subsequent removal of revoked credential copies. These are historical verified checks, not new probes. |
| [#68: Set up and verify real Google authentication before public go-live](https://github.com/dhhyi/recipe-db/issues/68) | Approved operator-guided local HTTP and Pi HTTPS browser checks on 2026-11-05, with Chrome 156.0.8078.80 (Official Build), 64-bit. Includes successful refresh, upstream revocation and reauthorization recovery. |

The configuration and evidence changes were merged in [#170: Support Google sign-in on Pi deployments](https://github.com/dhhyi/recipe-db/pull/170), merge revision `a1ecd5071a74683a9ea0518995d1939b96f4b1d4`. They include `063117a` (offline consent), `408cf9d` (rendered-configuration rollout), and `3716b23` (approved lifecycle evidence); their normal pre-commit validation passed. This merge is source provenance, not a new deployment or test run.

The tested Pi application images remain the existing immutable release `ghcr.io/dhhyi/recipe-db-releases@sha256:72e8b262a6308b35f0fb3df0125caf0027468c6b14436871a2db5e29c74f125f`, revision `dd5f3a4172b6b7639d6d9ad8e55b5c0e293c7a7f`, deployed with the newer configuration/templates. Do not describe the merged source revision as deployed application images. Local Compose and Pi Kubernetes are distinct topologies.

| Platform | Actual evidence |
| --- | --- |
| Local amd64 | The running Docker engine reports `linux/x86_64`; local Compose real-Google browser/session checks below ran against this engine. This is not a new full integration-suite run or a claim that every image architecture was independently inspected. |
| Physical Pi ARM64 | Physical deployment/runtime evidence is owned by the closed [#45: Set up the physical Raspberry Pi and validate deployment operations](https://github.com/dhhyi/recipe-db/issues/45). Real Google HTTPS browser/session and proxy-log checks below were performed against that Pi, not inferred from a multi-platform manifest. No duplicate hardware test was run for reconciliation. |

## Coverage map

Existing automated coverage is located below. Presence of a regression is not, by itself, a claim that it was run again on this documentation revision.

| Requirement | Reusable implementation/test evidence |
| --- | --- |
| Effective-role matrix, invalid credentials without fallback, Google claim validation, privileged credential-free roles | [GraphQL auth tests](../graphql/src/auth.rs), including unknown/unverified identities and capabilities for every principal source |
| Stable Google identity despite email changes; token rotation retaining identity; policy reload | GraphQL auth tests for issuer/subject identity, token-secret rotation and changed-policy contexts; historical deployment rotation evidence |
| Trusted ingress, forged identity stripping and bearer precedence | [Ingress regression](../.scripts/tests/traefik-ingress.bats), [GraphQL HTTP tests](../graphql/src/main.rs), application implementation's real-Traefik results; Pi genuine-cookie plus invalid-bearer browser probe |
| Browser writes, same-origin checks, mutation-over-GET | GraphQL HTTP tests and [browse request tests](../browse/request_test.go); application implementation's browser-write contract |
| Request-scoped forwarding and cookie relay | Browse request transport tests; bearer-or-cookie forwarding only, renewal/clearing cookie propagation |
| Independent votes, repeated updates, absent-vote null, aggregates | [GraphQL ratings integration](../graphql-test/ratings.feature), [integration scenarios](../graphql-test/integration.feature), [two-member browser scenario](../e2e-test/tests/recipes.mobile-desktop.spec.js); passing counts reported by the application implementation |
| MCP anonymous/denied writes, current bearer after initialize, malformed credentials, cookies and concurrent identities | [MCP auth integration tests](../mcp-test/test_auth.py); explicit denied-write side-effect and independent-vote assertions |
| MCP multipart and external redirect credential isolation | MCP auth integration upload/redirect regression; separate credential-free external download client |
| Shared HTML versus personal fragments, public metadata, editor denials and visual roles | [Browser auth contract](browser-authentication.md), [public/personal isolation journey](../e2e-test/tests/access-model.mobile-desktop.spec.js), [Browse role visual scenarios](../browse-test/tests/recipe-detail.visual.spec.js) and browser rating scenarios. This session refreshed 164 baselines and reported all 116 visual tests passing twice before live Google verification. Baselines assume Google is absent. |
| Backend/admin isolation and optional Google routing | [Kubernetes regressions](../.scripts/tests/kubernetes-templates.bats), [deployment regressions](../.scripts/tests/production-k3d.bats), live Pi private OAuth/admin 404 probes and trusted HTTPS 200 checks |
| Runtime restrictions | Current service/runtime contracts and tests remain authoritative; access roles do not enable production reset routes |

Mixed public/private GraphQL response shapes, browser history isolation, public-only search indexing and auth-service/Redis outage behavior remain requirements of the existing contract. Individually executed results are recorded below; the coverage map alone is not a new runtime-test claim.

## Operator-confirmed browser results

The following observations are recorded in the real-provider issue:

- Local and Pi real Google login, logout, owner recognition, anonymous browsing and direct anonymous editor denial.
- Local and Pi member rating persistence with management controls absent and direct editor access denied. Owner permissions restored afterward.
- Existing Pi sessions lose privileges after role removal and regain them after restoration/restart without another login.
- A new Pi Google login while the account is temporarily unmapped remains read-only. Authentication-success logs corroborate login. The login button can still appear for an authenticated account with anonymous effective role.
- Uppercase spelling of the Pi policy email preserves owner lookup; original spelling restored. This is not Gmail/googlemail alias equivalence.
- Personal ratings persist through logout and new Google login locally and on Pi: behavioral identity continuity, not inspection of raw subject values.
- A real Pi owner cookie alone resolves owner; adding an invalid bearer rejects authentication rather than falling back to that cookie.
- Actual session cookies: HttpOnly and SameSite=Lax on both; Secure on Pi HTTPS, not local HTTP.
- One isolated local Redis session was given a 30-second TTL. After expiry, owner/editor access was denied; re-login restored it. First reload displayed a blank header, second reload the login button. Existing sessions, recipe data and configured lifetimes were unchanged. This is not natural seven-day expiry.
- Upstream Google connection removal was followed by refresh rejection/session removal on both origins at 19:55 CET; the operator confirmed loss of permissions and restored access through explicit reauthorization.
- Existing Pi and local sessions successfully refreshed after approximately 79 minutes without another login and retained owner/editor access. Browser continuity and proxy refresh/error/persistence markers were checked together; no raw tokens were inspected. The earlier pending revocation/refresh observation is complete.

## Access-model checklist reconciliation

The operator approved four additional completed criteria in [#52: Verify and document the complete access model](https://github.com/dhhyi/recipe-db/issues/52): Google lifecycle/setup documentation, durable configuration/version/topology/method evidence, explicit platform verification status, and incorporation of the completed real-provider record. At that reconciliation, the top-level checklist moved from 15 complete / 18 incomplete to 19 complete / 14 incomplete. The route and ingress verification below completed two more (21 complete / 12 incomplete); actual MCP client verification completed another (22 complete / 11 incomplete). Public-only indexing and anonymous recipe markup completed two more (24 complete / 9 incomplete); ratings and partial-response checks completed two more (26 complete / 7 incomplete). The access-matrix, transport, UX, history and browser-write checks below complete five more (31 complete / 2 incomplete). Integrated mock-OIDC lifecycle/outage verification completes another: **32 complete / 1 incomplete**, final operator acceptance. No criterion was removed, split to inflate completion, or waived.

### Route and ingress verification (2026-11-06)

The first two remaining cross-stack criteria are verified against the live Pi preview and current routing configuration. The route snapshot was read through the documented private workstation tunnel; the ingress-token value was not emitted. The deployed application revision remains `dd5f3a4172b6b7639d6d9ad8e55b5c0e293c7a7f`; this is deployed-release evidence, not a claim that the current source checkout is deployed.

| Check | Result |
| --- | --- |
| Caller wiring | Browse and MCP use `http://traefik/graphql`; production search uses `http://traefik:3000/graphql`. Its live `graphql-internal` router is on `rest-internal`, targets the internal GraphQL projection service and has the ingress-token middleware configured. Search, GraphQL, browse and MCP Deployments were ready; search's index-readiness sidecar was ready. |
| Browser/GraphQL/MCP live reads | HTTPS `GET /`, `GET /design/`, `GET /edit`, `GET /images`, full-page browse and an `HX-Request` browse request returned 200. Anonymous GraphQL returned role `anonymous` with no rate or management capabilities. The same query with forged Google identity headers returned the same anonymous capabilities. MCP initialize and anonymous `get_recipe_schema` returned success. No mutation was sent. |
| Public/private route boundary | The live route snapshot showed public web/websecure routes for the frontend, design, editor pages, public images, GraphQL, MCP and configured OAuth endpoints. Representative REST, Typesense/NATS and Traefik admin/configuration paths returned 404 over the public HTTPS route. Private REST/search/admin routers use `rest-internal`; the Traefik Service exposes web ports but not the internal port. `recipe-db-internal` is `ClusterIP`; application and infrastructure Services are `ClusterIP` except the in-namespace Traefik `ExternalName` alias. |
| Direct GraphQL guard and spoof stripping | The live route configuration shows the internal GraphQL router uses the ingress-token middleware. The live HelmChartConfig applies `identity-strip@file` to both `web` and `rest-internal` entrypoints with `aliasHeadersStrategy=delete`; the configured middleware strips identity and ingress-token headers. A real-Traefik Docker fixture passed all three scenarios; the GraphQL ingress unit test passed, including denial without a token and removal of the token before the handler. No live pod-port-forward bypass attempt was made. |

Validation: `mise run --raw test-auth-ingress` passed 3/3; `mise run --raw test-scripts compose` passed 10 tests and skipped its duplicate opt-in Docker ingress case; `mise run --raw in-devcontainer graphql cargo test ingress_guards_graphql_but_not_health_and_consumes_the_token` passed 1/1. The dedicated Kubernetes-template and production route-assembly Bazel targets succeeded from cache for current inputs; those actions were not rerun. No deployment, policy, credential or stored-data changes were made.

The tested deployment topology is the physical Pi Kubernetes preview, queried through its existing private workstation tunnel, plus HTTPS requests through its configured preview origin. These checks do not claim public-Internet reachability from every network or replace the separate operator/client acceptance in [#68 — Set up and verify real Google authentication before public go-live](https://github.com/dhhyi/recipe-db/issues/68) and [#52 — Verify and document the complete access model](https://github.com/dhhyi/recipe-db/issues/52). The observed Traefik Service was `LoadBalancer` with web port 80, staging HTTP 8081 and websecure 8443; `rest-internal` remains cluster-private. Router forwarding, firewall and provider setup remain deployment prerequisites owned by their existing issues.

### VS Code/Copilot MCP client verification (2026-11-06)

The operator started the real VS Code user-profile MCP servers against `https://rezept-db.freeddns.org/mcp`, confirmed successful anonymous reads, and disabled the conflicting localhost-bound server. The refreshed Copilot session then exposed the three profile servers and executed the checks below directly through their MCP tools. Installed client metadata reports VS Code `1.145.1`, build `6bab64e2d12b04d04c0d99c27ff166023efd1dda`, and bundled Copilot extension `0.73.0`. The server remained the existing Pi application release `dd5f3a4172b6b7639d6d9ad8e55b5c0e293c7a7f`; GraphQL's image was `ghcr.io/dhhyi/recipe-db-graphql@sha256:2b461ba9f88099f917506ea13a2187f7eac79a76c871aa708057c58b5b9e2636`.

The live policy initially had `anonymous.role: anonymous`, no bearer tokens and one Google account. With explicit operator approval, two random temporary owner/member tokens were added to that policy and GraphQL restarted. At the operator's request, their client headers were configured privately in the Windows user-profile file, outside the workspace, rather than relying on a newly launched process environment. Existing Google configuration and unrelated MCP servers were preserved. No credential values are part of this record.

| Actual client check | Result |
| --- | --- |
| Anonymous `get_recipe_schema` and `list_recipes` | Returned the live schema and six existing recipes. |
| Owner `add_recipe` | Created disposable recipe `f665f96a-8e8c-4b42-976e-12af71229a46`, named `MCP client verification 2026-11-06`. |
| Anonymous `add_recipe` | Failed explicitly with `authentication-required`, status 401. |
| Member `add_recipe` | Failed explicitly with `forbidden`, status 403. |
| Member `add_rating` | Arguments contained only `recipeId` and `rating: 4`; returned `average: 4`, `count: 1`. Member `get_recipe` confirmed that aggregate. |
| Anonymous `add_rating` | Failed with `authentication-required`, status 401; a subsequent member read still reported `average: 4`, `count: 1`. |
| Denied-create side effects | Anonymous listing showed only the original six recipes and the owner's disposable recipe, with neither denied-create name present. |
| Token revocation | After removing both temporary tokens and restarting GraphQL, owner `list_recipes` and member `get_recipe` both failed with `invalid-credentials`, status 401; anonymous listing returned the original six recipes. |

The client bridge surfaced the denied calls as tool errors. Supplementary raw Streamable HTTP `tools/call` probes confirmed `result.isError: true` for anonymous and member creates, with the same stable codes/statuses. These wire probes supplement, rather than replace, the actual client checks; their SSE `data:` frames were decoded before inspecting JSON.

Cleanup deleted the disposable recipe through trusted GraphQL ingress (`deleteRecipe: true`), removed only the two temporary principals from the current live policy, restarted GraphQL and removed the credential-bearing owner/member profile entries. Anonymous and unrelated GitHub profile entries remain. Private workspace credential copies and temporary policy/transport files were removed; no data-reset or backend-direct API was used. Immediately after the revocation rollout, the first read attempts returned transient 503s; subsequent reads established the stated revoked/anonymous behavior. This is not a full outage-recovery test.

The [verified client setup instructions](browser-authentication.md#verified-vs-code-user-profile-setup-2026-11-06) document the exact user-profile format and secret handling. This completes the real client setup/authorized-denied operation criterion, not the entire permission matrix or final operator acceptance. Environment-reference interpolation, a separate standalone Copilot client and masked-input support were not tested.

### Public-only indexing and anonymous markup (2026-11-06)

Search's `RecipeIds` and `IndexRecipe` operations select only public recipe fields and aggregate ratings; they do not select `myRating`, capabilities, display names or authors. Its GraphQL HTTP call supplies no Typesense key, bearer, cookie or ingress token; only the private Typesense calls receive that service's key. The trusted ingress supplies its own transport token, not owner authority. The existing reload fixture now asserts absence of credential/identity headers on the actual GraphQL request, and operation-generation tests assert absence of individual/private fields.

`mise run --raw in-devcontainer search 'python3 -m unittest -v test_generate_operations && zig build test'` passed all five generation tests and the Zig tests. The live anonymous query for every `IndexRecipe` field returned the existing Milchreis recipe, six ingredients, image presence, three tags and aggregate rating 4.5/count 2 without errors. The live policy remained credential-free anonymous with no bearer tokens after MCP cleanup. No private recipe publication state or personalized search feature is implied.

`mise run --raw in-devcontainer browse go test ./... -run TestDetailHTTPAndLiveWidgets` passed with explicit raw-HTML assertions for Recipe scope, name, ingredient, instructions, image and AggregateRating value/count metadata. A plain anonymous HTTPS GET of `/recipe/0afc12a1-1b28-4879-9873-0934ec36827e` on the Pi preview was parsed without executing JavaScript or supplying cookies: all those properties were present, including six ingredient rows and rating 4.5/count 2. These results establish markup availability only, not an external parser or Bring! integration.

### Ratings and GraphQL partial responses (2026-11-06)

The existing local development Compose stack was started with `mise run dev-up`, using its generated isolated owner/two-member fixture and testing-mode services, not the Pi or Google sessions. New focused E2E tests create and delete their own recipes without resetting shared data or recording token-bearing traces.

`mise run --raw in-devcontainer e2e-test pnpm test tests/access-model.functional.spec.js --project=desktop` passed both tests. One member's first/replacement votes changed 5 to 3 with count remaining 1 and the other member's vote still null. Eight concurrent requests (four per member, values 2 and 4) converged to exactly count 2/average 3, with each member seeing only its own value. Anonymous reads returned the aggregate without an individual vote. The existing real-browser test also passed using `pnpm test tests/recipes.functional.spec.js --grep 'members rate the same recipe' --project=desktop`: its HTMX rating fragment was `no-store`, replacements did not duplicate widgets/votes, and the two-member aggregate was exact.

The second focused test selected an allowed recipe/name/aggregate and denied `myRating` using aliases. The response remained HTTP 200 with complete public data, only `own: null`, exactly one error at `["publicRecipe","aggregate","own"]`, and extensions `code: authentication-required`, `status: 401`. A member with no vote received null without an error. This distinguishes absent votes from authorization denial without erasing independently allowed fields.

The existing GraphQL image/partial-response and denied-backend-side-effect tests passed individually; the non-broker test selection then passed 70 tests (`cargo test tests:: -- --skip bus_contract --skip bus_restart_recovery --skip bus_outage_preserves_mutation_results`). That selection also covers canonical backend error forwarding, stable auth codes, capability mapping and the existing mutation-origin guards. This is current-source local/component evidence, not a new Pi application release.

### Access matrix, transport, recovery and browser history (2026-11-06)

Current-source tests used the local amd64 testing Compose stack and its isolated owner/two-member token fixtures, not Pi Google sessions. The focused [access-model E2E suite](../e2e-test/tests/access-model.mobile-desktop.spec.js) creates/deletes its own sentinel recipes and disables traces and shared-data resets. The existing image-retry regression uses its normal local testing fixture/reset; it was run sequentially.

| Criterion | Executed evidence |
| --- | --- |
| Request-local transport and concurrent identity isolation | Browse's 32-goroutine transport regression passed under `go test -race`: independent bearer, allowlisted cookie and anonymous requests; no forged identity/ingress headers; exact renewal/clearing `Set-Cookie` relay. A combined E2E burst initialized three real HTTP MCP clients and simultaneously ran browser reloads/HTMX, direct GraphQL reads and MCP ratings. Members retained votes 2 and 4, anonymous MCP writes were denied, and all clients saw count 2/average 3 without another user's own vote. Browser identities in this local burst use token fixtures; Google-cookie lifecycle evidence is recorded separately above. |
| Client/role matrix and denied side effects | GraphQL and HTMX owner/member/anonymous checks, direct recipe/image editor denials and actual multipart denial checks passed, comparing recipe/rating/image state before and after rejected writes. All 14 MCP auth integration tests passed, including denied recipe/image writes, distinct votes, request-local credentials, malformed credentials, cookies and external redirects. Existing GraphQL capability/claim/backend-dispatch tests and the approved Google owner/member/unapproved record supply the remaining principal-source checks. |
| Invalid/expired/unapproved UX and explicit recovery | Both editors denied direct anonymous/member navigation with public recovery links. During a real recipe save and multipart image save, an invalid bearer produced explicit authentication feedback; public recovery retained unchanged recipe/image state, restored credentials did not replay either mutation, and dispatch counts remained exactly one. The image check exposed and fixed appended text preventing localization of authentication/forbidden error codes; crop preservation and explicit retry for ordinary upload failures remain intact. Controlled Google expiry, unmapped-account denial and re-login recovery reuse the approved operator results. No real unverified-Google-account experiment is claimed. |
| Public HTML, personal fragments and history | Owner, member one, anonymous and member two sequentially received byte-identical public recipe HTML and identical ETags, without own votes or edit controls. Rating/control fragments were `no-store` with the correct individual vote/permission. Real browser navigation and Back restored each caller's own fragment; HTMX's history cache contained no personal vote markup. Existing full-page Google login/logout results are reused, not replaced by token-fixture tests. |
| Browser-write protection | Cross-origin/missing-origin GraphQL ratings and recipe mutations, HTMX ratings and multipart writes were denied without data changes; same-origin browser and ordinary bearer writes succeeded. The actual GraphQL execution test also used a credential-free owner: missing/foreign Origin dispatched zero backend calls; same Origin dispatched exactly one. This exercises privileged credential-free mode, not merely an anonymous denial proxy. |

Validation:

- E2E access scenarios plus existing HTTP-200 image/crop retry regression: 8 desktop tests passed. The subsequently added combined browser/GraphQL/MCP scenario passed separately (1/1).
- `mise run --raw in-devcontainer mcp-test 'set -lx E2E_AUTH_TOKENS (cat ../e2e-test/.secrets/auth-tokens.json); pytest test_auth.py'`: 14 passed; no token values logged.
- `mise run --raw in-devcontainer browse 'go test -race ./... -run "TestConcurrentRequestTransports|TestRequestTransport|TestSameOriginRequest"'`: passed.
- `mise run --raw in-devcontainer graphql cargo test privileged_credential_free_writes_still_require_same_origin`: passed.
- Private reset tests passed for recipes, images, ratings, inspirations and tags. Strengthened tests cover root-collection trailing-slash variants in production/unset and backup, verify denied requests do not clear stored data, and retain testing-only success. Commands used the respective devcontainers: `ratings io tests/maintenance.io`, `recipes mix test test/router_test.exs`, `images 'nimble c -r --threads:off --out:/tmp/images-http-test tests/http_test.nim'`, the inspirations storage fixture and tags tests. Response contracts remain service-specific; resets are not GraphQL/MCP operations.
- Image-editor build and tests passed (70 geometry checks and bridge tests); the local image-editor container alone was rebuilt for the browser verification. No Pi deployment, Google-policy change or live-data reset was performed in this phase.

| Remaining criterion | Supported evidence and unresolved portion |
| --- | --- |
| Final failed-check resolution and integrated acceptance | The required technical evidence is recorded. Obtain this issue's separate operator acceptance, including its explicit evidence limits and accepted UX limitation. Approval of the Google record does not close this gate. |

### Integrated mock-OIDC lifecycle and dependency outages (2026-11-06)

`TEST_AUTH_LIFECYCLE=true mise run --raw test-scripts .scripts/tests/auth-lifecycle.bats` passed against real locally built GraphQL and browse images, real Traefik `3.7.16`, OAuth2 Proxy `7.15.5`, Redis `8.10.2` and an offline Node `24.22.1` issuer. The [regression](../.scripts/auth-lifecycle.bats) uses a uniquely named Compose project, an edge-only runner and a private application/auth network, no published ports, no connection to the existing application stack, and newly generated private secrets. It removes its own containers/networks/session volumes after success or failure. For the current command, see the [authentication guide](browser-authentication.md#session-lifecycle-and-verification-status).

The final recorded local application image IDs were GraphQL `sha256:72cb50c63c5d95e837d35f26bf3c1066e04f88f576791efa02f95b9140f1e705` and browse `sha256:d4dc3a43642139696e41488ed9bdad3b8b1ffc2e05e24b1ee81706b3b64ecc2b`. These are local image identities, not newly published or Pi-deployed release digests. Runtime ingress and claim-validation configuration is rendered from the actual project metadata/templates. Only the isolated generated provider endpoints/type and its GraphQL trusted issuer are changed to the mock issuer; production Google settings are untouched. PKCE S256, nonce, issuer and verified-email validation remain enabled.

| Check | Result |
| --- | --- |
| Real callback and effective roles | Signed owner/member sessions resolved owner/member in GraphQL and browse's `no-store` identity HTML. A verified but unmapped account resolved anonymous. The unverified-email callback failed without a session; presenting its remaining failed-login cookie context was explicitly denied, not silently downgraded. |
| Invalid credentials and cookie relay | Invalid bearer plus valid Google-style session did not fall back. Malformed sessions failed explicitly; clearing cookies reached both direct GraphQL and browse callers, then credential-free reads recovered. |
| Renewal and sliding lifetime | With a 60-second cookie, 20-second refresh and 30-second ID token, browse relayed a renewed cookie after 22 seconds. Repeated requests remained owner beyond the original 60-second lifetime; an idle session expired and was cleared. The test asserts the elapsed threshold, not merely a configured duration. |
| Revocation, logout and recovery | Revoked refresh failed closed after the current token expired. Logout cleared the cookie and deleted the session: replaying the pre-logout ticket failed. Explicit login restored owner access; no mutation was replayed. |
| Redis outage/restart | With only this fixture's Redis stopped, credential-free and bearer reads stayed available, session-cookie reads failed explicitly and browse did not retain owner identity. Restarting Redis with its own AOF volume restored the same session. |
| Auth-proxy outage/restart | Stopping only this fixture's proxy left anonymous and bearer reads available, cookie requests failed closed and browse did not leak owner identity. Restart restored the same session. |
| Redis session-data loss | Clearing only the isolated fixture's Redis invalidated its existing ticket; credential-free reads worked after clearing and explicit login restored owner access. No existing Redis or application data was touched. |
| Managed duration policy | All 8 Compose generation regressions passed with new exact assertions for `OAUTH2_PROXY_COOKIE_EXPIRE=168h` and `OAUTH2_PROXY_COOKIE_REFRESH=50m`. Accelerated fixture results establish sliding/refresh behavior, not a real seven-day observation. The recorded Pi policy remains separately approved deployment evidence. |

This replaces the inherited standalone-PoC evidence gap with actual application integration. Only identity/capability and browse identity requests are used here; data/event backends are deliberately absent, and CRUD/image/rating evidence belongs to the separate access-matrix runs above. The harness is opt-in because it requires already built local application images and takes over a minute; ordinary script checks do not claim to rerun it.

## Remaining acceptance and known limitations

1. **Real provider lifecycle is approved.** Initial missing-refresh-token failures were corrected with offline access and consent. Upstream revocation, session removal, explicit reauthorization and successful refresh of both existing sessions subsequently passed, as approved in [#68: Set up and verify real Google authentication before public go-live](https://github.com/dhhyi/recipe-db/issues/68). No observation is still pending.
2. **Configured policy is not elapsed-time evidence.** Cookie lifetime is seven days sliding, refresh interval fifty minutes. Exact managed policy and accelerated integrated callback/refresh/sliding/logout/outage behavior now pass; no real seven-day observation is claimed. Failed unverified-email refresh may preserve the previously validated identity until the current token expires; application-policy revocation after GraphQL restart is a separate verified mechanism.
3. **Real MCP client verification is complete for the recorded setup.** Actual VS Code/Copilot user-profile reads, authorized writes, denials and member ratings passed as recorded above. This does not verify environment interpolation, password prompts or a separate standalone client, and does not replace the full integrated permission matrix or operator acceptance.
4. **UX limitations are recorded, not hidden.** Expired-session first-load header fallback can be blank. An unapproved Google identity can still see the login button. Neither grants write permission. Browser recipe deletion is intentionally absent and is not an acceptance requirement.
5. **Final acceptance is manual.** Technical verification and provider evidence are recorded; obtain operator approval before closing the access-model issue. The separate public-launch task remains gated; this document neither enables exposure nor approves go-live.

## Operating and recovery instructions

Use the existing [browser authentication guide](browser-authentication.md) for policy format, local fixtures, portable MCP environment-variable setup, strict client configuration formats, origin protection and cookie/session behavior. Use [production Kubernetes operations](production-kubernetes.md) for private secret delivery, guarded deployment, configuration-triggered rollouts and private route boundaries. No new README setup path or alternate policy source is introduced.

### Verified Google setup and evidence method

- The operator registered an External Google application in Testing, with separate Web clients for `http://localhost:8080/oauth2/callback` and `https://rezept-db.freeddns.org/oauth2/callback`. Google basic `openid email` sign-in uses the documented test-user-list exception; no broader consent/production approval or indefinite refresh-token validity is claimed.
- Local client/cookie secrets were delivered through private files and complete Google generation inputs; Pi inputs used private values and the Kubernetes secret mechanism. No secrets, account email, cookie, OAuth state/code or raw identity values belong in this record.
- Effective login requests used Google issuer `https://accounts.google.com`, `openid email`, PKCE S256 and fixed offline access/consent. Issuer/nonce and verified-email checks remained enabled. Anonymous browsing and bearer-first routing were unchanged.
- Read-only redirect checks inspected only HTTP status and allowlisted parameters, including attempted weaker overrides. Home/identity returned 200; checked private auth/admin paths returned 404. Actual session-cookie attributes are recorded above.
- The guarded deployment command shape was `KUBECONFIG=<private-file> mise run production-k3d deploy <private-values-file> <immutable-release-reference>`. Its release identity is recorded above; newer configuration is not a new app-image deployment.
- Proxy evidence was retrieved with `docker logs --since <window> oauth2-proxy` and `kubectl --kubeconfig=<private-file> --context=recipe-db-pi -n recipe-db logs deployment/oauth2-proxy --since=<window>`. Raw output was captured privately and reduced to fixed marker counts/timestamps. Do not paste unrestricted logs: they may contain identity/session data. A refused Pi connection required restoring the private API tunnel, not changing public ingress.
- Final browser checks preserved existing sessions beyond initial token lifetime, without logout, cookie clearing or new consent. A refresh-attempt log alone was insufficient: browser permission continuity, no-refresh/error/save markers and pinned proxy control flow were checked together.

- Role changes, token removal and rotation require GraphQL restart/replica rollout; editing the policy file alone is insufficient. Preserve token IDs when rotating secrets to preserve votes. Empty token/Google maps are valid.
- Keep secrets in private files/client process environments as documented, never in issue evidence, committed configuration or tool arguments. Browser Google identity is not an MCP credential; omit Authorization entirely for public MCP reads rather than send an empty token.
- Redis loss or cookie-key rotation requires browser login again. Provider client-secret changes require proxy restart. Template-only provider changes now trigger workload replacement via the rendered-manifest checksum.
- On denied or expired operations, return to public browsing or explicitly sign in; never replay a mutation automatically. Check outcome before retrying an interrupted write.
- Run destructive integration/E2E suites only against an isolated testing stack through the specified devcontainer runners. Preserve active Google generation inputs when regenerating a Google-enabled Compose deployment. Any future refresh/revocation observation must preserve its sessions until that observation ends; the recorded observation above is complete.
