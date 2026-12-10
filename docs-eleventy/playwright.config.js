import { defineConfig, devices } from "@playwright/test";
import { playwrightProjects } from "./playwright-profiles.js";

export default defineConfig({
  testDir: "./test/browser",
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  reporter: "dot",
  outputDir: ".cache/browser-results",
  use: {
    baseURL: "http://127.0.0.1:41763",
    browserName: "chromium",
    trace: "retain-on-failure",
  },
  projects: playwrightProjects(devices),
  webServer: {
    command: "node test/browser-server.mjs",
    url: "http://127.0.0.1:41763/",
    reuseExistingServer: false,
    timeout: 120_000,
  },
});
