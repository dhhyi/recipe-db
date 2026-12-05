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
import { randomUUID } from "node:crypto";

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function sendJson(response, status, body) {
  const bytes = Buffer.from(JSON.stringify(body));
  response.writeHead(status, {
    "Content-Type": "application/json",
    "Content-Length": bytes.length,
  });
  response.end(bytes);
}

async function readJson(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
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

function verificationResult(session) {
  const unexpected = session.unexpected.splice(0);
  if (session.inFlight > 0) {
    unexpected.push({
      message: `${session.inFlight} GraphQL request(s) still in flight`,
      path: "/graphql",
    });
  }
  const unconsumed = session.expectations
    .filter((expectation) => !expectation.consumed)
    .map(({ operationName, variables }) => ({ operationName, variables }));
  session.expectations.length = 0;
  return { unexpected, unconsumed };
}

function isClean(result) {
  return result.unexpected.length === 0 && result.unconsumed.length === 0;
}

function createServer(schema) {
  const sessions = new Map();

  const server = createHttpServer(async (request, response) => {
    const path = new URL(request.url, "http://localhost").pathname;
    if (request.method === "GET" && path === "/health") {
      sendJson(response, 200, { status: "ok" });
      return;
    }

    if (request.method === "POST" && path === "/__mock/sessions") {
      const id = randomUUID();
      sessions.set(id, { expectations: [], unexpected: [], inFlight: 0 });
      sendJson(response, 201, { id });
      return;
    }

    const sessionRoute = path.match(
      /^\/__mock\/sessions\/([^/]+)(?:\/(expectations|verify))?$/,
    );
    if (sessionRoute) {
      const [, id, action] = sessionRoute;
      const session = sessions.get(id);
      if (!session) {
        sendJson(response, 404, { error: "Unknown session" });
        return;
      }
      if (request.method === "DELETE" && !action) {
        const result = verificationResult(session);
        sessions.delete(id);
        if (isClean(result)) {
          response.writeHead(204).end();
        } else {
          sendJson(response, 409, result);
        }
        return;
      }
      if (request.method === "POST" && action === "expectations") {
        try {
          const body = await readJson(request);
          if (sessions.get(id) !== session) {
            sendJson(response, 404, { error: "Unknown session" });
            return;
          }
          if (!isRecord(body) || !Array.isArray(body.expectations)) {
            throw new Error("expectations must be an array");
          }
          const additions = body.expectations.map(normalizeExpectation);
          session.expectations.push(...additions);
          sendJson(response, 201, { added: additions.length });
        } catch (error) {
          if (sessions.get(id) !== session) {
            sendJson(response, 404, { error: "Unknown session" });
            return;
          }
          sendJson(response, 400, { error: error.message });
        }
        return;
      }

      if (request.method === "POST" && action === "verify") {
        const result = verificationResult(session);
        sendJson(response, isClean(result) ? 200 : 409, result);
        return;
      }
    }

    if (path.startsWith("/graphql")) {
      const cookies = (request.headers.cookie ?? "")
        .split(";")
        .map((cookie) => cookie.trim())
        .filter((cookie) => cookie.startsWith("recipe_db_mock_session="));
      const id =
        cookies.length === 1
          ? cookies[0].slice("recipe_db_mock_session=".length)
          : undefined;
      const session = sessions.get(id);
      if (!session) {
        sendJson(response, 401, {
          errors: [{ message: "Missing or unknown mock session" }],
        });
        return;
      }
      if (request.method !== "POST" || path !== "/graphql") {
        const message = "GraphQL mock only accepts POST /graphql";
        session.unexpected.push({ message, method: request.method, path });
        sendJson(response, 405, { errors: [{ message }] });
        return;
      }
      session.inFlight++;
      try {
        const body = await readJson(request);
        if (sessions.get(id) !== session) {
          sendJson(response, 401, {
            errors: [{ message: "Missing or unknown mock session" }],
          });
          return;
        }
        const operation = validateOperation(schema, body);
        const expectation = session.expectations.find(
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
        if (sessions.get(id) !== session) {
          sendJson(response, 401, {
            errors: [{ message: "Missing or unknown mock session" }],
          });
          return;
        }
        session.unexpected.push({
          message: error.message,
          path,
        });
        sendJson(response, 502, { errors: [{ message: error.message }] });
      } finally {
        session.inFlight--;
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
