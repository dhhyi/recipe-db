import { defineConfig, devices } from "@playwright/test";
import { fileURLToPath } from "node:url";
import { playwrightProjects } from "./playwright-profiles.js";

export default defineConfig({
  testDir: "./tests",
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  timeout: 45_000,
  expect: {
    timeout: 15_000,
    toHaveScreenshot: {
      animations: "disabled",
      stylePath: fileURLToPath(
        new URL("./tests/visual/screenshot.css", import.meta.url),
      ),
    },
  },
  outputDir: "target/test-results",
  reporter: [
    ["dot"],
    ["html", { outputFolder: "target/playwright-report", open: "never" }],
    ["junit", { outputFile: "target/junit.xml" }],
  ],
  snapshotPathTemplate:
    "{testDir}/__screenshots__/{projectName}/{testFilePath}/{arg}{ext}",
  use: {
    baseURL: process.env.BASE_URL || "http://traefik",
    reducedMotion: "reduce",
    serviceWorkers: "block",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: playwrightProjects(devices, { visuals: true }),
});
