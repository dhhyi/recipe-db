import assert from "node:assert/strict";
import { request as httpRequest } from "node:http";
import { after, before, test } from "node:test";
import { createServer, loadSchema } from "./server.js";

const server = createServer(loadSchema());
let origin;

before(async () => {
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  origin = `http://127.0.0.1:${server.address().port}`;
});

after(async () => {
  await new Promise((resolve, reject) =>
    server.close((error) => (error ? reject(error) : resolve())),
  );
});

async function post(path, body = {}, id) {
  return fetch(`${origin}${path}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      ...(id ? { Cookie: `recipe_db_mock_session=${id}` } : {}),
    },
    body: JSON.stringify(body),
  });
}

async function createSession() {
  const response = await post("/__mock/sessions");
  assert.equal(response.status, 201);
  const { id } = await response.json();
  assert.match(id, /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/);
  return id;
}

function route(id, action = "") {
  return `/__mock/sessions/${id}${action ? `/${action}` : ""}`;
}

async function removeSession(id) {
  return fetch(`${origin}${route(id)}`, { method: "DELETE" });
}

const operation = {
  operationName: "Probe",
  query: "query Probe { __typename maintenance }",
  variables: {},
};

function expectation(maintenance) {
  return {
    operationName: "Probe",
    variables: {},
    response: { data: { __typename: "QueryRoot", maintenance } },
  };
}

test("fragmented UTF-8 requests and large responses preserve exact JSON bytes", async () => {
  const id = await createSession();
  const responseBody = { data: { myEmail: "Küche ".repeat(16000) } };
  const body = Buffer.from(
    JSON.stringify({
      expectations: [
        {
          operationName: "Email",
          variables: {},
          response: responseBody,
        },
      ],
    }),
  );
  const split = body.indexOf(Buffer.from("ü")) + 1;
  try {
    const received = new Promise((resolve) => {
      server.once("request", (incoming) => incoming.once("data", resolve));
    });
    const registered = new Promise((resolve, reject) => {
      const request = httpRequest(
        `${origin}${route(id, "expectations")}`,
        { method: "POST", headers: { "Content-Type": "application/json" } },
        (response) => {
          response.resume();
          response.on("end", () => resolve(response.statusCode));
        },
      );
      request.on("error", reject);
      request.write(body.subarray(0, split));
      received.then(() => request.end(body.subarray(split)));
    });
    assert.equal(await registered, 201);

    const response = await post(
      "/graphql",
      {
        operationName: "Email",
        query: "query Email { myEmail }",
        variables: {},
      },
      id,
    );
    const expected = Buffer.from(JSON.stringify(responseBody));
    assert.equal(response.status, 200);
    assert.equal(
      response.headers.get("content-length"),
      String(expected.length),
    );
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), expected);
    assert.equal((await post(route(id, "verify"))).status, 200);
  } finally {
    await removeSession(id);
  }
});

test("concurrent sessions isolate matching, failures, verification, and cleanup", async () => {
  const [a, b] = await Promise.all([createSession(), createSession()]);
  assert.notEqual(a, b);
  try {
    const registrations = await Promise.all(
      [a, b].map((id, index) =>
        post(route(id, "expectations"), {
          expectations: [expectation(index === 1)],
        }),
      ),
    );
    assert.deepEqual(
      registrations.map((response) => response.status),
      [201, 201],
    );

    const results = await Promise.all(
      [a, b].map((id) => post("/graphql", operation, id)),
    );
    assert.deepEqual(
      results.map((response) => response.status),
      [200, 200],
    );
    assert.deepEqual(
      await Promise.all(results.map((response) => response.json())),
      [expectation(false).response, expectation(true).response],
    );

    await post(route(a, "expectations"), {
      expectations: [expectation(false)],
    });
    assert.equal(
      (
        await post(
          "/graphql",
          {
            ...operation,
            operationName: "Other",
            query: "query Other { maintenance }",
          },
          a,
        )
      ).status,
      502,
    );
    const [verifyA, verifyB] = await Promise.all(
      [a, b].map((id) => post(route(id, "verify"))),
    );
    assert.equal(verifyA.status, 409);
    const failure = await verifyA.json();
    assert.equal(failure.unexpected.length, 1);
    assert.match(failure.unexpected[0].message, /no expectation for Other/);
    assert.deepEqual(failure.unconsumed, [
      { operationName: "Probe", variables: {} },
    ]);
    assert.equal(verifyB.status, 200);
    assert.deepEqual(await verifyB.json(), { unexpected: [], unconsumed: [] });
    assert.equal((await post(route(a, "verify"))).status, 200);

    assert.equal((await removeSession(a)).status, 204);
    assert.equal((await post("/graphql", operation, a)).status, 401);
    assert.equal((await post(route(b, "verify"))).status, 200);
  } finally {
    await Promise.all([removeSession(a), removeSession(b)]);
  }
});

test("verifying and deleting one session preserves another session's pending expectations", async () => {
  const [a, b] = await Promise.all([createSession(), createSession()]);
  try {
    await post(route(a, "expectations"), {
      expectations: [expectation(false)],
    });
    await post(route(b, "expectations"), { expectations: [expectation(true)] });
    assert.equal((await post(route(a, "verify"))).status, 409);
    assert.equal((await removeSession(a)).status, 204);
    const result = await post("/graphql", operation, b);
    assert.equal(result.status, 200);
    assert.deepEqual(await result.json(), expectation(true).response);
    assert.equal((await post(route(b, "verify"))).status, 200);
  } finally {
    await Promise.all([removeSession(a), removeSession(b)]);
  }
});

test("deletion reports changes after verification and still removes only that session", async () => {
  const [a, b] = await Promise.all([createSession(), createSession()]);
  try {
    await post(route(b, "expectations"), { expectations: [expectation(true)] });
    assert.equal((await post(route(a, "verify"))).status, 200);
    assert.equal((await post("/graphql", operation, a)).status, 502);
    await post(route(a, "expectations"), {
      expectations: [expectation(false)],
    });

    const deleted = await removeSession(a);
    assert.equal(deleted.status, 409);
    const failure = await deleted.json();
    assert.match(failure.unexpected[0].message, /no expectation for Probe/);
    assert.deepEqual(failure.unconsumed, [
      { operationName: "Probe", variables: {} },
    ]);
    assert.equal((await post("/graphql", operation, a)).status, 401);
    assert.equal((await post(route(a, "verify"))).status, 404);
    assert.equal((await removeSession(a)).status, 404);

    const result = await post("/graphql", operation, b);
    assert.equal(result.status, 200);
    assert.deepEqual(await result.json(), expectation(true).response);
    assert.equal((await post(route(b, "verify"))).status, 200);
    assert.equal((await removeSession(b)).status, 204);
  } finally {
    await Promise.all([removeSession(a), removeSession(b)]);
  }
});

test("verification reports a GraphQL request still reading its body", async () => {
  const [a, b] = await Promise.all([createSession(), createSession()]);
  const received = new Promise((resolve) => {
    server.once("request", (incoming) => incoming.once("data", resolve));
  });
  let request;
  const result = new Promise((resolve, reject) => {
    request = httpRequest(
      `${origin}/graphql`,
      {
        method: "POST",
        headers: { Cookie: `recipe_db_mock_session=${a}` },
      },
      (response) => {
        response.resume();
        response.on("end", () => resolve(response.statusCode));
      },
    );
    request.on("error", reject);
    request.write("{");
  });
  try {
    await received;
    const verification = await post(route(a, "verify"));
    assert.equal(verification.status, 409);
    assert.deepEqual(await verification.json(), {
      unexpected: [
        { message: "1 GraphQL request(s) still in flight", path: "/graphql" },
      ],
      unconsumed: [],
    });
    assert.equal((await post(route(b, "verify"))).status, 200);
    request.end(JSON.stringify(operation).slice(1));
    assert.equal(await result, 502);
    const completed = await post(route(a, "verify"));
    assert.equal(completed.status, 409);
    assert.match(
      (await completed.json()).unexpected[0].message,
      /no expectation/,
    );
    assert.equal((await post(route(a, "verify"))).status, 200);
  } finally {
    request.destroy();
    await Promise.all([removeSession(a), removeSession(b)]);
  }
});

test("schema-invalid responses and requests fail verification", async () => {
  const id = await createSession();
  try {
    await post(route(id, "expectations"), {
      expectations: [
        {
          operationName: "Probe",
          variables: {},
          response: { data: { __typename: "not-a-schema-type" } },
        },
      ],
    });

    assert.equal(
      (
        await post(
          "/graphql",
          {
            operationName: "Probe",
            query: "query Probe { __typename }",
            variables: {},
          },
          id,
        )
      ).status,
      502,
    );
    assert.equal(
      (
        await post(
          "/graphql",
          {
            operationName: "Probe",
            query: "query Probe { nonexistent }",
            variables: {},
          },
          id,
        )
      ).status,
      502,
    );
    const verification = await post(route(id, "verify"));
    assert.equal(verification.status, 409);
    const body = await verification.json();
    assert.equal(body.unexpected.length, 2);
    assert.match(body.unexpected[0].message, /response data does not match/);
    assert.match(body.unexpected[1].message, /nonexistent/);
    assert.deepEqual(body.unconsumed, [
      { operationName: "Probe", variables: {} },
    ]);
    assert.equal((await post(route(id, "verify"))).status, 200);
  } finally {
    assert.equal((await removeSession(id)).status, 204);
  }
});

test("missing, unknown, ambiguous, and deleted sessions fail closed", async () => {
  const id = await createSession();
  try {
    assert.equal((await post("/graphql", operation)).status, 401);
    assert.equal((await post("/graphql", operation, "unknown")).status, 401);
    const ambiguous = await fetch(`${origin}/graphql`, {
      method: "POST",
      headers: {
        Cookie: `recipe_db_mock_session=${id}; recipe_db_mock_session=unknown`,
      },
      body: JSON.stringify(operation),
    });
    assert.equal(ambiguous.status, 401);
    for (const action of ["expectations", "verify"]) {
      assert.equal((await post(route("unknown", action))).status, 404);
    }
    assert.equal((await removeSession("unknown")).status, 404);
    assert.equal((await post(route(id, "verify"))).status, 200);
    assert.equal((await removeSession(id)).status, 204);
    assert.equal((await post("/graphql", operation, id)).status, 401);
    assert.equal((await post(route(id, "expectations"))).status, 404);
    assert.equal((await post(route(id, "verify"))).status, 404);
    assert.equal((await removeSession(id)).status, 404);
    assert.equal((await post("/__mock/reset")).status, 404);
    assert.equal((await post("/__mock/expectations")).status, 404);
    assert.equal((await post("/__mock/verify")).status, 404);
  } finally {
    await removeSession(id);
  }
});

test("deletion during asynchronous body reads rejects stale requests", async () => {
  for (const kind of ["graphql", "expectations"]) {
    const id = await createSession();
    const path = kind === "graphql" ? "/graphql" : route(id, "expectations");
    const body =
      kind === "graphql" ? operation : { expectations: [expectation(false)] };
    const received = new Promise((resolve) => {
      server.once("request", (incoming) => incoming.once("data", resolve));
    });
    const result = new Promise((resolve, reject) => {
      const request = httpRequest(
        `${origin}${path}`,
        {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Cookie: `recipe_db_mock_session=${id}`,
          },
        },
        (response) => {
          response.resume();
          response.on("end", () => resolve(response.statusCode));
        },
      );
      request.on("error", reject);
      request.write("{");
      received.then(async () => {
        try {
          const deletion = await removeSession(id);
          assert.equal(deletion.status, kind === "graphql" ? 409 : 204);
          if (kind === "graphql") {
            assert.deepEqual(await deletion.json(), {
              unexpected: [
                {
                  message: "1 GraphQL request(s) still in flight",
                  path: "/graphql",
                },
              ],
              unconsumed: [],
            });
          }
          request.end(JSON.stringify(body).slice(1));
        } catch (error) {
          request.destroy();
          reject(error);
        }
      });
    });
    assert.equal(await result, kind === "graphql" ? 401 : 404);
  }
});
