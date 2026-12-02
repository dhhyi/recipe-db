import { promises as fs } from "node:fs";
import { redact } from "./redact-credentials.js";

// Playwright protocol/debug logs can contain cookie and authorization values.
process.env.DEBUG = "";
process.env.NODE_DEBUG = "";
process.env.PWDEBUG = "0";
process.env.PLAYWRIGHT_NO_COPY_PROMPT = "1";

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
