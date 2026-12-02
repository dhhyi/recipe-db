// Playwright protocol/debug logs can contain cookie and authorization values.
process.env.DEBUG = "";
process.env.NODE_DEBUG = "";
process.env.PWDEBUG = "0";
process.env.PLAYWRIGHT_NO_COPY_PROMPT = "1";

export default function verifyCredentialSafeArtifacts(config) {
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
