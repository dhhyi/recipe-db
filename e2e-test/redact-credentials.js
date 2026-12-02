import { readFileSync } from "node:fs";

export function credentials() {
  try {
    const source =
      process.env.E2E_AUTH_TOKENS ??
      readFileSync(
        new URL("./.secrets/auth-tokens.json", import.meta.url),
        "utf8",
      );
    const tokens = JSON.parse(source);
    return ["owner", "memberOne", "memberTwo"]
      .map((identity) => tokens[identity])
      .filter((token) => typeof token === "string" && token.length > 0)
      .sort((left, right) => right.length - left.length);
  } catch {
    return [];
  }
}

export function redact(value) {
  if (typeof value !== "string") return value;
  for (const token of credentials()) {
    value = value.replaceAll(token, "[REDACTED]");
  }
  return value;
}

export function redactObject(value, seen = new WeakSet()) {
  if (!value || typeof value !== "object" || seen.has(value)) return;
  seen.add(value);
  for (const key of Object.keys(value)) {
    if (typeof value[key] === "string") value[key] = redact(value[key]);
    else redactObject(value[key], seen);
  }
}
