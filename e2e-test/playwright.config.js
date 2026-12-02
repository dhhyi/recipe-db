import "./credential-safety.js";
import { defineConfig, devices } from "@playwright/test";
import { playwrightProjects } from "./playwright-profiles.js";

console.warn(
  "WARNING: E2E tests reset shared test data and must run sequentially. Do not run another suite or use the same stack concurrently; unexpected behaviour is expected otherwise.",
);

export default defineConfig({
  testDir: "./tests",
  fullyParallel: false,
  workers: 1,
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  timeout: 45_000,
  expect: {
    timeout: 15_000,
  },
  outputDir: "target/test-results",
  globalSetup: "./credential-safety.js",
  reporter: [
    ["./credential-reporter.js"],
    ["dot"],
    ["html", { outputFolder: "target/playwright-report", open: "never" }],
    ["junit", { outputFile: "target/junit.xml" }],
  ],
  use: {
    baseURL: process.env.BASE_URL || "http://traefik",
    reducedMotion: "reduce",
    trace: "off",
    screenshot: "off",
    video: "off",
  },
  projects: playwrightProjects(devices),
});
