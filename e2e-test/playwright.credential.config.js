import "./credential-safety.js";
import { defineConfig } from "@playwright/test";

export default defineConfig({
  testDir: "./tooling-fixtures",
  workers: 1,
  retries: 0,
  outputDir: "target/credential-check/results",
  globalSetup: "./credential-safety.js",
  reporter: [
    ["dot"],
    ["html", { outputFolder: "target/credential-check/html", open: "never" }],
    ["junit", { outputFile: "target/credential-check/junit.xml" }],
  ],
  use: { trace: "off", screenshot: "off", video: "off" },
});
