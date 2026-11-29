import assert from "node:assert/strict";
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

async function post(path, body) {
  return fetch(`${origin}${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

test("matches schema-valid operations and clears consumed expectations", async () => {
  await post("/__mock/reset", {});
  const registered = await post("/__mock/expectations", {
    expectations: [
      {
        operationName: "Probe",
        variables: {},
        response: { data: { __typename: "QueryRoot", maintenance: false } },
      },
    ],
  });
  assert.equal(registered.status, 201);

  const result = await post("/graphql", {
    operationName: "Probe",
    query: "query Probe { __typename maintenance }",
    variables: {},
  });
  const body = await result.json();
  assert.equal(result.status, 200, JSON.stringify(body));
  assert.deepEqual(body, {
    data: { __typename: "QueryRoot", maintenance: false },
  });
  assert.equal((await post("/__mock/verify", {})).status, 200);
});

test("schema-invalid responses and unexpected operations fail verification", async () => {
  await post("/__mock/reset", {});
  await post("/__mock/expectations", {
    expectations: [
      {
        operationName: "Probe",
        variables: {},
        response: { data: { __typename: "not-a-schema-type" } },
      },
    ],
  });

  const result = await post("/graphql", {
    operationName: "Probe",
    query: "query Probe { __typename }",
    variables: {},
  });
  assert.equal(result.status, 502);
  const verification = await post("/__mock/verify", {});
  assert.equal(verification.status, 409);
  assert.deepEqual(await verification.json(), {
    unexpected: [
      {
        message:
          'response data does not match the operation: expected {"__typename":"QueryRoot"}',
        path: "/graphql",
      },
    ],
    unconsumed: [{ operationName: "Probe", variables: {} }],
  });
  assert.equal((await post("/__mock/verify", {})).status, 200);
});

test("unmatched operations fail closed and remain visible to verification", async () => {
  await post("/__mock/reset", {});
  const result = await post("/graphql", {
    operationName: "Probe",
    query: "query Probe { __typename }",
    variables: {},
  });
  assert.equal(result.status, 502);
  const verification = await post("/__mock/verify", {});
  assert.equal(verification.status, 409);
  assert.equal((await verification.json()).unexpected.length, 1);
});
