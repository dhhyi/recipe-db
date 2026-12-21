---
publish: true
eleventyNavigation:
  key: mcp-test
  parent: "Projects: Testing"
---

# `mcp-test`

Integration tests for the `mcp` server, implemented in [Python](https://www.python.org/) with [pytest](https://docs.pytest.org/) and the official [MCP SDK](https://github.com/modelcontextprotocol/python-sdk) client over Streamable HTTP.

Prepare test tokens with `mise run create-auth-test-fixture` before starting the development stack, then run `mise run integration-tests -- --development mcp-test`. See [development identities](../docs/guides/authentication-and-authorization.md#development-identities) for the shared-role behavior.

## Related documents

- [Tested project: `mcp`](../mcp/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
