---
publish: true
eleventyNavigation:
  key: API errors
  parent: "Guides: Architecture & APIs"
  order: 1
---

# API errors

Recipe DB's REST backends report structured errors using Problem Details. GraphQL forwards those errors while preserving useful results and distinguishing failed, partial and uncertain writes. This guide owns both contracts.

## Contents

- [REST API errors](#rest-api-errors)
  - [Response format](#response-format)
  - [Validation locations](#validation-locations)
- [GraphQL error forwarding](#graphql-error-forwarding)
  - [Backend errors](#backend-errors)
  - [Partial read results](#partial-read-results)
  - [Write outcomes](#write-outcomes)
  - [Input error locations](#input-error-locations)
- [Related documents](#related-documents)

## REST API errors

Every REST backend reports errors as [RFC 9457 Problem Details](https://www.rfc-editor.org/rfc/rfc9457), with `Content-Type: application/problem+json`.

### Response format

The JSON response contains:

| Field    | Meaning                                        |
| -------- | ---------------------------------------------- |
| `type`   | `about:blank`                                  |
| `title`  | Human-readable error title                     |
| `status` | HTTP response status                           |
| `detail` | Human-readable explanation of the failure      |
| `code`   | Stable, dash-cased machine-readable identifier |
| `errors` | Optional array of individual input failures    |

Locationless errors remain actionable through their top-level `code` and `detail`.

### Validation locations

For input errors with identifiable locations, `errors` includes every failure with a human-readable `detail` and a locator:

- `pointer`: an [RFC 6901 JSON Pointer](https://www.rfc-editor.org/rfc/rfc6901), including `""` for the document root.
- `queryParameter`: the name of a query parameter.
- `formParameter`: the name of a form field.

Missing-property pointers identify the expected property. PATCH validation pointers address the merged candidate document, not just the submitted patch.

## GraphQL error forwarding

Clients must inspect GraphQL errors as well as returned data. Backend errors retain their public contract; GraphQL adds field paths and argument-relative input locations.

### Backend errors

Backend Problem Details retain their machine-readable `code` and HTTP `status` in GraphQL error extensions. Input error entries retain their details and locations.

For HTTP 502, 503 or 504, a complete backend envelope has `type: "about:blank"`, nonempty `title`, `detail` and `code`, and a `status` matching the HTTP response. Its code, status and location entries are forwarded rather than replaced with `service-unavailable`; `service` identifies the backend.

### Partial read results

Downstream connection or DNS failures, timeouts, and HTTP 502, 503 or 504 responses without complete backend Problem Details resolve nullable read fields to `null`. The GraphQL error identifies the failed field path and includes these extensions:

```json
{
  "code": "service-unavailable",
  "status": 503,
  "service": "<name>"
}
```

Nullable boundaries preserve unaffected parents, siblings, list entries and root results. Healthy empty and confirmed-not-found responses retain their normal meanings; an unavailable field is not evidence that its underlying data was deleted. Other application, authorization and malformed-response errors remain explicit.

### Write outcomes

Unavailable writes are explicit errors, not success-shaped fallbacks. A timeout or disconnect after dispatch, or a gateway failure during a write, reports `extensions.outcome: "unknown"`. This does not confirm that the write failed, so blindly retrying can repeat an already-applied change.

A multi-service mutation can fail after earlier steps succeeded. Its error reports confirmed `completedSteps` and the known `recipeId`; `outcome` is `partial` unless a write's outcome is unknown. These fields do not make the operation atomic.

Writes are not automatically retried or rolled back. For notifications after confirmed writes, see the [message-bus event contract](message-bus.md#version-1-events).

### Input error locations

The `errors` array in GraphQL error extensions retains backend validation details and identifies mapped GraphQL arguments with `argumentName`. For mapped locations, nested `pointer` values are JSON Pointers relative to that argument.

Examples of client-visible locations:

| Backend location             | GraphQL argument | Relative pointer      |
| ---------------------------- | ---------------- | --------------------- |
| Recipe `/ingredients/0/name` | `value`          | `/ingredients/0/name` |
| Inspiration `/0`             | `value`          | `/inspirations/0`     |
| Query parameter `cropWidth`  | `crop`           | `/width`              |

Entries without a matching argument have `argumentName: null` and retain the original backend locator. Locationless errors remain actionable through the outer code and message. Location reporting preserves every error entry and other metadata, including partial-effect information.

## Related documents

- [`graphql` project](../../graphql/README.md)
- [Authentication and authorization](authentication-and-authorization.md)
- [Message bus](message-bus.md)
- [Project overview](../projects.md)
