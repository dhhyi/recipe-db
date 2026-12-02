import { isDeepStrictEqual } from "node:util";
import {
  buildSchema,
  execute,
  getOperationAST,
  getVariableValues,
  parse,
  validate,
} from "graphql";
import { createServer as createHttpServer } from "node:http";
import { readFileSync } from "node:fs";

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function sendJson(response, status, body) {
  response.writeHead(status, { "Content-Type": "application/json" });
  response.end(JSON.stringify(body));
}

async function readJson(request) {
  let body = "";
  for await (const chunk of request) body += chunk;
  return JSON.parse(body);
}

function validateOperation(schema, body) {
  if (!isRecord(body) || typeof body.query !== "string") {
    throw new Error("request query must be a string");
  }
  if (body.variables !== undefined && !isRecord(body.variables)) {
    throw new Error("request variables must be an object");
  }

  const document = parse(body.query);
  const errors = validate(schema, document);
  if (errors.length > 0) throw new Error(errors[0].message);

  const operation = getOperationAST(document, body.operationName ?? undefined);
  if (!operation?.name) {
    throw new Error("request must identify a named operation");
  }
  const variableResult = getVariableValues(
    schema,
    operation.variableDefinitions ?? [],
    body.variables ?? {},
  );
  if (variableResult.errors?.length) {
    throw new Error(variableResult.errors[0].message);
  }
  return {
    document,
    operationName: operation.name.value,
    variables: variableResult.coerced,
  };
}

function validateResponse(schema, operation, variables, response) {
  if (!isRecord(response)) throw new Error("response must be an object");
  for (const key of Object.keys(response)) {
    if (!["data", "errors", "extensions"].includes(key)) {
      throw new Error(`response.${key} is not a GraphQL response property`);
    }
  }
  if (
    response.errors !== undefined &&
    (!Array.isArray(response.errors) ||
      response.errors.length === 0 ||
      response.errors.some(
        (error) => !isRecord(error) || typeof error.message !== "string",
      ))
  ) {
    throw new Error("response errors must be a non-empty array of messages");
  }
  if (!Object.hasOwn(response, "data")) {
    if (response.errors?.length) return;
    throw new Error("response must include data or errors");
  }
  if (response.data === null) {
    if (response.errors?.length) return;
    throw new Error("response data cannot be null without errors");
  }
  if (!isRecord(response.data))
    throw new Error("response data must be an object");

  const result = execute({
    schema,
    document: operation.document,
    operationName: operation.operationName,
    variableValues: variables,
    rootValue: response.data,
    fieldResolver(source, _args, _context, info) {
      const key = info.path.key;
      if (!isRecord(source) || !Object.hasOwn(source, key)) {
        throw new Error(`response data is missing ${String(key)}`);
      }
      return source[key];
    },
  });
  if (result.errors?.length) {
    const unmatched = result.errors.find(
      (error) =>
        !response.errors?.some(
          (expected) =>
            expected.message === error.message &&
            isDeepStrictEqual(expected.path, error.path),
        ),
    );
    if (unmatched) throw new Error(unmatched.message);
  }
  const executedData = JSON.parse(JSON.stringify(result.data));
  if (!isDeepStrictEqual(response.data, executedData)) {
    throw new Error(
      `response data does not match the operation: expected ${JSON.stringify(result.data)}`,
    );
  }
}

function normalizeExpectation(expectation) {
  if (
    !isRecord(expectation) ||
    typeof expectation.operationName !== "string" ||
    !expectation.operationName ||
    !isRecord(expectation.variables) ||
    !isRecord(expectation.response)
  ) {
    throw new Error(
      "each expectation requires operationName, variables, and response",
    );
  }
  return { ...expectation, consumed: false };
}

function createServer(schema) {
  const expectations = [];
  const unexpected = [];

  const server = createHttpServer(async (request, response) => {
    const path = new URL(request.url, "http://localhost").pathname;
    if (request.method === "GET" && path === "/health") {
      sendJson(response, 200, { status: "ok" });
      return;
    }

    if (request.method === "POST" && path === "/__mock/reset") {
      expectations.length = 0;
      unexpected.length = 0;
      response.writeHead(204).end();
      return;
    }

    if (request.method === "POST" && path === "/__mock/expectations") {
      try {
        const body = await readJson(request);
        if (!isRecord(body) || !Array.isArray(body.expectations)) {
          throw new Error("expectations must be an array");
        }
        const additions = body.expectations.map(normalizeExpectation);
        expectations.push(...additions);
        sendJson(response, 201, { added: additions.length });
      } catch (error) {
        sendJson(response, 400, { error: error.message });
      }
      return;
    }

    if (request.method === "POST" && path === "/__mock/verify") {
      const unconsumed = expectations
        .filter((expectation) => !expectation.consumed)
        .map(({ operationName, variables }) => ({ operationName, variables }));
      const result = {
        unexpected: unexpected.splice(0),
        unconsumed,
      };
      expectations.length = 0;
      sendJson(
        response,
        result.unexpected.length === 0 && result.unconsumed.length === 0
          ? 200
          : 409,
        result,
      );
      return;
    }

    if (path.startsWith("/graphql")) {
      if (request.method !== "POST" || path !== "/graphql") {
        const message = "GraphQL mock only accepts POST /graphql";
        unexpected.push({ message, method: request.method, path });
        sendJson(response, 405, { errors: [{ message }] });
        return;
      }
      try {
        const body = await readJson(request);
        const operation = validateOperation(schema, body);
        const expectation = expectations.find(
          (item) =>
            !item.consumed &&
            item.operationName === operation.operationName &&
            isDeepStrictEqual(item.variables, operation.variables),
        );
        if (!expectation) {
          throw new Error(
            `no expectation for ${operation.operationName} with variables ${JSON.stringify(operation.variables)}`,
          );
        }
        validateResponse(
          schema,
          operation,
          operation.variables,
          expectation.response,
        );
        expectation.consumed = true;
        sendJson(response, 200, expectation.response);
      } catch (error) {
        unexpected.push({
          message: error.message,
          path,
        });
        sendJson(response, 502, { errors: [{ message: error.message }] });
      }
      return;
    }

    sendJson(response, 404, { error: "Not found" });
  });

  // Keep idle sockets alive longer than Go's default 90-second pool timeout.
  server.keepAliveTimeout = 120_000;
  server.headersTimeout = 121_000;
  return server;
}

function loadSchema() {
  return buildSchema(
    readFileSync(new URL("./recipe-db.graphqls", import.meta.url), "utf8"),
  );
}

if (process.argv[1] === new URL(import.meta.url).pathname) {
  const server = createServer(loadSchema());
  server.listen(Number(process.env.PORT ?? 4100), "0.0.0.0");
  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.on(signal, () => {
      server.close((error) => {
        if (error) {
          console.error(error);
          process.exit(1);
        }
        process.exit(0);
      });
    });
  }
}

export { createServer, loadSchema };
