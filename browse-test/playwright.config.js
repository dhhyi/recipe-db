import { defineConfig, devices } from "@playwright/test";
import { fileURLToPath } from "node:url";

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
    ...devices["Desktop Chrome"],
    baseURL: process.env.BASE_URL || "http://traefik",
    locale: "de-DE",
    timezoneId: "Europe/Berlin",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: [
    {
      name: "functional",
      testIgnore: [
        "**/*.visual.spec.js",
        "**/*.desktop.spec.js",
        "**/*.mobile.spec.js",
        "**/*.mobile-desktop.spec.js",
      ],
    },
    {
      name: "mobile",
      testMatch: [
        "**/*.visual.spec.js",
        "**/*.mobile.spec.js",
        "**/*.mobile-desktop.spec.js",
      ],
      use: { ...devices["Pixel 7"], viewport: { width: 390, height: 844 } },
    },
    {
      name: "mobile-landscape",
      testMatch: "**/*.visual.spec.js",
      use: {
        ...devices["Pixel 7 landscape"],
        viewport: { width: 844, height: 390 },
      },
    },
    {
      name: "tablet",
      testMatch: "**/*.visual.spec.js",
      use: {
        ...devices["Desktop Chrome"],
        viewport: { width: 768, height: 1024 },
        hasTouch: true,
        colorScheme: "dark",
      },
    },
    {
      name: "desktop",
      testMatch: [
        "**/*.visual.spec.js",
        "**/*.desktop.spec.js",
        "**/*.mobile-desktop.spec.js",
      ],
      use: {
        ...devices["Desktop Chrome"],
        viewport: { width: 1280, height: 900 },
      },
    },
  ],
});
