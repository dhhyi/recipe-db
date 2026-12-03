import assert from "node:assert/strict";
import { test } from "node:test";
import { withMockContext, withMockSession } from "./tests/graphql-mocks.js";

function response(status, body = "") {
  return { status: () => status, text: async () => body };
}

function mockRequest({ verify = 200, deletion = 204 } = {}) {
  const events = [];
  return {
    events,
    post: async (url) => {
      if (url.endsWith("/__mock/sessions")) {
        events.push("create");
        return response(201, JSON.stringify({ id: "session" }));
      }
      if (url.endsWith("/expectations")) {
        events.push("add");
        return response(201);
      }
      assert.match(url, /\/session\/verify$/);
      events.push("verify");
      return response(verify, "verification failed");
    },
    delete: async (url) => {
      assert.match(url, /\/session$/);
      events.push("delete");
      return response(deletion, "deletion failed");
    },
  };
}

test("creates before use, then verifies and deletes after browser activity stops", async () => {
  const request = mockRequest();
  await withMockSession(request, async (session) => {
    const context = {
      addCookies: async () => request.events.push("install cookie"),
      setExtraHTTPHeaders: async () => request.events.push("install headers"),
      close: async () => request.events.push("stop browser"),
    };
    await withMockContext(
      context,
      session,
      "http://example.test",
      {},
      async () => {
        await session.add([]);
        request.events.push("browser activity");
      },
    );
  });
  assert.deepEqual(request.events, [
    "create",
    "install cookie",
    "install headers",
    "add",
    "browser activity",
    "stop browser",
    "verify",
    "delete",
  ]);
});

test("always deletes and surfaces test, verification, and deletion errors", async () => {
  const request = mockRequest({ verify: 409, deletion: 500 });
  await assert.rejects(
    withMockSession(request, async () => {
      throw new Error("test failed");
    }),
    (error) => {
      assert.equal(error.errors.length, 3);
      assert.match(error.errors[0].message, /test failed/);
      assert.match(error.errors[1].message, /verification failed/);
      assert.match(error.errors[2].message, /deletion failed/);
      return true;
    },
  );
  assert.deepEqual(request.events, ["create", "verify", "delete"]);
});

test("closes a failed context before verification and deletion", async () => {
  const request = mockRequest();
  await assert.rejects(
    withMockSession(request, async (session) => {
      await withMockContext(
        {
          addCookies: async () => request.events.push("install cookie"),
          setExtraHTTPHeaders: async () => {
            throw new Error("header setup failed");
          },
          close: async () => request.events.push("stop browser"),
        },
        session,
        "http://example.test",
        {},
        async () => assert.fail("must not use a failed context"),
      );
    }),
  );
  assert.deepEqual(request.events, [
    "create",
    "install cookie",
    "stop browser",
    "verify",
    "delete",
  ]);
});

test("each attempt creates and deletes a fresh session", async () => {
  const request = mockRequest();
  const post = request.post;
  let next = 0;
  request.post = async (url, options) => {
    if (url.endsWith("/__mock/sessions")) {
      request.events.push("create");
      return response(201, JSON.stringify({ id: `session-${++next}` }));
    }
    return post(url.replace(/session-\d+/, "session"), options);
  };
  const remove = request.delete;
  request.delete = async (url) =>
    remove(url.replace(/session-\d+$/, "session"));
  const ids = [];
  for (let attempt = 0; attempt < 2; attempt++) {
    await withMockSession(request, async ({ id }) => ids.push(id));
  }
  assert.deepEqual(ids, ["session-1", "session-2"]);
  assert.deepEqual(request.events, [
    "create",
    "verify",
    "delete",
    "create",
    "verify",
    "delete",
  ]);
});
