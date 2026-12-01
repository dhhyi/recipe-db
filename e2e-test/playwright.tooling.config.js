import { defineConfig, devices } from "@playwright/test";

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
  reporter: [["dot"], ["junit", { outputFile: "target/tooling/junit.xml" }]],
  use: {
    locale: "de-DE",
    timezoneId: "Europe/Berlin",
    reducedMotion: "reduce",
    trace: "off",
  },
  projects: [
    {
      name: "mobile",
      use: {
        ...devices["Pixel 7"],
        viewport: { width: 390, height: 844 },
        colorScheme: "light",
      },
    },
    {
      name: "desktop",
      use: {
        ...devices["Desktop Chrome"],
        viewport: { width: 1280, height: 900 },
        colorScheme: "dark",
      },
    },
  ],
});
