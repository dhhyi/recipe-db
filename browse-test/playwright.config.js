import { defineConfig, devices } from "@playwright/test";
import { fileURLToPath } from "node:url";
import { playwrightProjects } from "./playwright-profiles.js";

export default defineConfig({
  testDir: "./tests",
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  workers: 1,
  fullyParallel: false,
  timeout: 45_000,
  expect: {
    timeout: 15_000,
    toHaveScreenshot: {
      animations: "disabled",
      stylePath: fileURLToPath(
        new URL("./tests/screenshot.css", import.meta.url),
      ),
    },
  },
  snapshotPathTemplate:
    "{testDir}/__screenshots__/{projectName}/{testFilePath}/{arg}{ext}",
  outputDir: "target/test-results",
  reporter: [
    ["dot"],
    ["html", { outputFolder: "target/playwright-report", open: "never" }],
    ["junit", { outputFile: "target/junit.xml" }],
  ],
  use: {
    baseURL: process.env.BASE_URL || "http://traefik",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: playwrightProjects(devices, { visuals: true }),
});
