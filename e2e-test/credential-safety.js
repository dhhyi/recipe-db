import { promises as fs, writeSync } from "node:fs";
import { StringDecoder } from "node:string_decoder";
import { credentials, redact } from "./redact-credentials.js";

// Playwright protocol/debug logs can contain cookie and authorization values.
process.env.DEBUG = "";
process.env.NODE_DEBUG = "";
process.env.PWDEBUG = "0";
process.env.PLAYWRIGHT_NO_COPY_PROMPT = "1";

function protectStream(stream) {
  const write = stream.write.bind(stream);
  const decoder = new StringDecoder("utf8");
  let pending = "";
  stream.write = (chunk, encoding, callback) => {
    if (typeof encoding === "function") {
      callback = encoding;
      encoding = undefined;
    }
    pending +=
      typeof chunk === "string"
        ? chunk
        : decoder.write(Buffer.from(chunk));
    const tokens = credentials();
    const longest = Math.max(1, ...tokens.map((token) => token.length));
    let end = pending.lastIndexOf("\n") + 1;
    if (!end && pending.length > 65536) {
      end = Math.max(0, pending.length - longest + 1);
    }
    let previous;
    do {
      previous = end;
      for (const token of tokens) {
        let index = pending.indexOf(token);
        while (index !== -1 && index < end) {
          end = Math.max(end, index + token.length);
          index = pending.indexOf(token, index + 1);
        }
      }
    } while (end !== previous);
    const safe = redact(pending.slice(0, end));
    pending = pending.slice(end);
    if (safe) return write(safe, encoding, callback);
    if (callback) process.nextTick(callback);
    return true;
  };
  process.once("exit", () => {
    try {
      writeSync(stream.fd, redact(pending + decoder.end()));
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
