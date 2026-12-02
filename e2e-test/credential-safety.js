import { promises as fs, writeSync } from "node:fs";
import { credentials, redact } from "./redact-credentials.js";

// Playwright protocol/debug logs can contain cookie and authorization values.
process.env.DEBUG = "";
process.env.NODE_DEBUG = "";
process.env.PWDEBUG = "0";
process.env.PLAYWRIGHT_NO_COPY_PROMPT = "1";

function protectStream(stream) {
  const write = stream.write.bind(stream);
  const replacement = Buffer.from("[REDACTED]");
  let pending = Buffer.alloc(0);
  stream.write = (chunk, encoding, callback) => {
    if (typeof encoding === "function") {
      callback = encoding;
      encoding = undefined;
    }
    pending = Buffer.concat([
      pending,
      typeof chunk === "string"
        ? Buffer.from(chunk, encoding)
        : Buffer.from(chunk),
    ]);
    const tokens = credentials().map((token) => Buffer.from(token));
    for (const token of tokens) {
      const parts = [];
      let start = 0;
      let index;
      while ((index = pending.indexOf(token, start)) !== -1) {
        parts.push(pending.subarray(start, index), replacement);
        start = index + token.length;
      }
      if (parts.length) {
        parts.push(pending.subarray(start));
        pending = Buffer.concat(parts);
      }
    }
    let end = pending.length;
    for (const token of tokens) {
      for (
        let length = Math.min(token.length - 1, pending.length);
        length > 0;
        length--
      ) {
        if (pending.subarray(-length).equals(token.subarray(0, length))) {
          end = Math.min(end, pending.length - length);
          break;
        }
      }
    }
    const safe = pending.subarray(0, end);
    pending = pending.subarray(end);
    if (safe.length) return write(safe, callback);
    if (callback) process.nextTick(callback);
    return true;
  };
  process.once("exit", () => {
    try {
      writeSync(stream.fd, pending);
    } catch {
      // The runner may have closed its output pipe already.
    }
  });
}

protectStream(process.stdout);
protectStream(process.stderr);

const writeFile = fs.writeFile.bind(fs);
fs.writeFile = (file, data, ...options) => {
  if (String(file).endsWith("/error-context.md")) {
    data = redact(data.toString());
  }
  return writeFile(file, data, ...options);
};

export default function verifyCredentialSafeArtifacts(config) {
  if (!config.reporter[0]?.[0].endsWith("/credential-reporter.js")) {
    throw new Error("E2E credential safety requires the credential reporter.");
  }
  for (const project of config.projects) {
    if (
      project.use.trace !== "off" ||
      project.use.screenshot !== "off" ||
      project.use.video !== "off"
    ) {
      throw new Error(
        "E2E credential safety requires traces, screenshots, and videos to be off.",
      );
    }
  }
}
