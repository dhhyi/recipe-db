import "./credential-safety.js";
import { defineConfig, devices } from "@playwright/test";
import { playwrightProfiles } from "./playwright-profiles.js";

const profiles = playwrightProfiles(devices);

// These tokens exercise the fixture against local HTTP servers, not the app.
process.env.E2E_AUTH_TOKENS = JSON.stringify({
  owner: "fixture-owner",
  memberOne: "fixture-member-one",
  memberTwo: "fixture-member-two",
});

export default defineConfig({
  testDir: "./tooling-tests",
  workers: 1,
  forbidOnly: !!process.env.CI,
  timeout: 30_000,
  outputDir: "target/tooling/test-results",
  globalSetup: "./credential-safety.js",
  reporter: [
    ["./credential-reporter.js"],
    ["dot"],
    ["junit", { outputFile: "target/tooling/junit.xml" }],
  ],
  use: {
    reducedMotion: "reduce",
    trace: "off",
    screenshot: "off",
    video: "off",
  },
  projects: [
    {
      name: "mobile",
      use: profiles.mobile,
      testIgnore: "**/credential-failure.spec.js",
    },
    {
      name: "desktop",
      use: {
        ...profiles.desktop,
        colorScheme: "dark",
      },
    },
  ],
});
