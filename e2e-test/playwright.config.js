import { defineConfig, devices } from "@playwright/test";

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
  reporter: [
    ["dot"],
    ["html", { outputFolder: "target/playwright-report", open: "never" }],
    ["junit", { outputFile: "target/junit.xml" }],
  ],
  use: {
    baseURL: process.env.BASE_URL || "http://traefik",
    locale: "de-DE",
    timezoneId: "Europe/Berlin",
    colorScheme: "light",
    reducedMotion: "reduce",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: [
    {
      name: "mobile",
      use: {
        ...devices["Pixel 7"],
        viewport: { width: 390, height: 844 },
      },
      testMatch: "**/*.mobile-desktop.spec.js",
    },
    {
      name: "desktop",
      testMatch: ["**/*.mobile-desktop.spec.js", "**/*.desktop.spec.js"],
      use: {
        ...devices["Desktop Chrome"],
        viewport: { width: 1280, height: 900 },
      },
    },
  ],
});
