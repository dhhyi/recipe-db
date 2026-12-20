# `tags-test`

## Test authoring

- Use Spock for test structure and assertions, and REST Assured only for HTTP requests and response access.
- Use `given:`, `when:`, and `then:` blocks for setup, actions, and expectations; use `expect:` for simple action-and-result checks.
- Send requests through the existing `http` helper in `TagsApiSpec`. Keep transport details in the helper and assertions visible in the feature test.
- Write native Spock conditions for status codes, headers, and JSON values. Avoid REST Assured's `given().then()` validation chains and Hamcrest matchers.
- Use explicit `assert` in setup, cleanup, helper methods, nested closures, and control flow; do not rely on Spock's implicit top-level conditions there.
- Use `where:` tables and `@Unroll` for related input cases.
- Keep Spock parallel execution disabled and retain Gradle's single-test-worker default: the specs reset shared development data before each test. Exercise concurrency within a single test.
