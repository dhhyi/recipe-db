---
publish: true
eleventyNavigation:
  key: GraphQL errors and partial results
  parent: Guides
---

# GraphQL errors and partial results

Recipe DB's GraphQL API preserves useful results when a dependency fails and reports errors without pretending that failed or uncertain writes succeeded. Clients must inspect GraphQL errors as well as returned data.

## Contents

- [Partial read results](#partial-read-results)
- [Backend errors](#backend-errors)
- [Write outcomes](#write-outcomes)
- [Input error locations](#input-error-locations)
- [Related documents](#related-documents)

## Partial read results

Downstream connection or DNS failures, timeouts, and HTTP 502, 503 or 504 responses without complete backend Problem Details resolve nullable read fields to `null`. The GraphQL error identifies the failed field path and includes these extensions:

```json
{
  "code": "service-unavailable",
  "status": 503,
  "service": "<name>"
}
```

Nullable boundaries preserve unaffected parents, siblings, list entries and root results. Healthy empty and confirmed-not-found responses retain their normal meanings; an unavailable field is not evidence that its underlying data was deleted. Other application, authorization and malformed-response errors remain explicit.

## Backend errors

Backend [Problem Details](https://www.rfc-editor.org/rfc/rfc9457) retain their machine-readable `code` and HTTP `status` in GraphQL error extensions. Input error entries retain their details and locations.

For HTTP 502, 503 or 504, a complete backend envelope has `type: "about:blank"`, nonempty `title`, `detail` and `code`, and a `status` matching the HTTP response. Its code, status and location entries are forwarded rather than replaced with `service-unavailable`; `service` identifies the backend.

## Write outcomes

Unavailable writes are explicit errors, not success-shaped fallbacks. A timeout or disconnect after dispatch, or a gateway failure during a write, reports `extensions.outcome: "unknown"`. This does not confirm that the write failed, so blindly retrying can repeat an already-applied change.

A multi-service mutation can fail after earlier steps succeeded. Its error reports confirmed `completedSteps` and the known `recipeId`; `outcome` is `partial` unless a write's outcome is unknown. These fields do not make the operation atomic.

Writes are not automatically retried or rolled back. For notifications after confirmed writes, see the [message-bus event contract](message-bus.md#version-1-events).

## Input error locations

The `errors` array in GraphQL error extensions retains backend validation details and identifies the affected GraphQL argument with `argumentName`. Nested `pointer` values are [JSON Pointers](https://www.rfc-editor.org/rfc/rfc6901) relative to that argument.

Examples of client-visible locations:

| Backend location             | GraphQL argument | Relative pointer      |
| ---------------------------- | ---------------- | --------------------- |
| Recipe `/ingredients/0/name` | `value`          | `/ingredients/0/name` |
| Inspiration `/0`             | `value`          | `/inspirations/0`     |
| Query parameter `cropWidth`  | `crop`           | `/width`              |

Entries without a matching argument have `argumentName: null` and retain the original backend locator. Locationless errors remain actionable through the outer code and message. Location reporting preserves every error entry and other metadata, including partial-effect information.

## Related documents

- [`graphql` project](../../graphql/README.md)
- [Browser authentication and configured tokens](../browser-authentication.md)
- [Message bus](message-bus.md)
- [Project overview](../projects.md)
