---
publish: true
eleventyNavigation:
  key: Authentication and authorization
  parent: "Guides: Architecture & APIs"
  order: 2
---

# Authentication and authorization

Authentication establishes a caller's identity; authorization determines what that caller may do. GraphQL applies the same role policy to browser, MCP and API requests.

## Contents

- [Identity and request handling](#identity-and-request-handling)
- [Roles and capabilities](#roles-and-capabilities)
- [Browser sessions](#browser-sessions)
- [Browser write protections](#browser-write-protections)
- [MCP access](#mcp-access)
- [Development identities](#development-identities)
- [Policy ownership](#policy-ownership)
- [Related documents](#related-documents)

## Identity and request handling

Recipe DB supports Google browser sessions, configured bearer tokens and credential-free requests. GraphQL resolves each request to one principal and applies that principal's configured role.

- **Google browser session:** When Google sign-in is configured, the authentication proxy verifies the Google identity. GraphQL grants a configured Google role only for a verified email in its accounts policy. The principal identity is based on the issuer and subject, not the email address.
- **Bearer token:** A caller presents a configured token with `Authorization: Bearer ...`. The token's configured ID identifies the principal; the secret authenticates it. Invalid, empty, malformed or duplicate credentials are rejected.
- **Credential-free request:** Requests with no selected identity use the role configured for `anonymous`. All credential-free callers share one principal.

An `Authorization` header takes precedence over a browser session. If a bearer credential is presented but invalid, authentication fails; GraphQL does not fall back to a cookie or credential-free access. A request cannot combine a bearer token with trusted Google identity headers.

In production, clients reach GraphQL through trusted ingress. The ingress establishes trusted browser identity, while backend REST and maintenance APIs remain private. Development networking is not a production security boundary.

## Roles and capabilities

The role in GraphQL's accounts policy controls access consistently across identity sources.

| Capability | Anonymous | Member | Owner |
| --- | --- | --- | --- |
| Read public recipes, metadata, search results and aggregate ratings | Allow | Allow | Allow |
| Read or change an individual rating | Deny | Own rating only | Own rating only |
| Manage recipes, tags, inspirations and images | Deny | Deny | Allow |

Clients cannot choose the identity or author used for a rating. Members and owners can access only their own individual rating; aggregate ratings are public.

## Browser sessions

Google sign-in is optional. When configured, a browser session is used if no `Authorization` header is presented. A rejected or expired session is not downgraded to credential-free access. Requests without a bearer credential or browser session use the configured credential-free role.

Google authentication alone does not grant application privileges. Only a configured, verified Google email receives its assigned role. An unconfigured or unverified Google account receives the fixed `anonymous` role, regardless of the role configured for credential-free requests.

For OAuth settings, private credentials and deployment behavior, see [production configuration and recovery](../production-configuration.md) and [production Kubernetes operations](../production-kubernetes.md).

## Browser write protections

Browser writes require one same-origin `Origin` header. GraphQL rejects mutations sent over GET and applies the same-origin check to mutations, including multipart uploads. Bearer API clients may omit `Origin`; if they send one, it must also be same-origin. These checks do not replace role-based authorization.

## MCP access

MCP callers may use configured bearer tokens, which are forwarded to GraphQL. Without a token, requests use credential-free access. MCP has no separate role policy: GraphQL applies the same account configuration and capability checks as for other clients. MCP does not forward browser cookies or caller-supplied identity headers.

See the [`mcp` project](../../mcp/README.md) for client setup.

## Development identities

The local accounts fixture is `.secrets/auth-accounts.json`. Its `anonymous.role` may be `anonymous`, `member` or `owner`; changing it changes the permissions of every credential-free local caller. Restart GraphQL after changing the fixture. Do not use this development option to weaken production access defaults.

Use distinct configured token IDs when tests need separate identities; credential-free requests all share one principal. Run `mise run create-auth-test-fixture` to prepare local owner and member tokens. It writes the accounts policy to `.secrets/auth-accounts.json` and client-side token values to `e2e-test/.secrets/auth-tokens.json`; keep both files private. Restart GraphQL to load the generated policy.

See the [MCP test project](../../mcp-test/README.md) for an example test setup and the [local demo-data cookbook](../cookbooks/seed-local-demo-data.md) for its owner-token prerequisite.

## Policy ownership

GraphQL's accounts policy is the source of application roles for Google accounts, bearer tokens and credential-free requests. The policy is loaded at startup, so changes take effect after GraphQL is restarted or redeployed; in a multi-replica deployment, all serving replicas must use the updated policy.

For operator-held production policy files and their lifecycle, see [production configuration and recovery](../production-configuration.md). For deployment and private-route boundaries, see [production Kubernetes operations](../production-kubernetes.md).

## Related documents

- [`graphql` project](../../graphql/README.md)
- [`mcp` project](../../mcp/README.md)
- [`mcp-test` project](../../mcp-test/README.md)
- [Testing guide](testing.md)
- [Production configuration and recovery](../production-configuration.md)
- [Production Kubernetes operations](../production-kubernetes.md)
