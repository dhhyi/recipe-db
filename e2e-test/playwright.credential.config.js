import { defineConfig } from "@playwright/test";
import production from "./playwright.config.js";

export default defineConfig({
  ...production,
  testDir: "./tooling-fixtures",
  workers: 1,
  retries: 0,
  outputDir: "target/credential-check/results",
  reporter: production.reporter.map(([name, options]) => {
    if (name === "html") {
      return [
        name,
        { ...options, outputFolder: "target/credential-check/html" },
      ];
    }
    if (name === "junit") {
      return [
        name,
        { ...options, outputFile: "target/credential-check/junit.xml" },
      ];
    }
    return [name, options];
  }),
  projects: production.projects.map((project) => ({
    ...project,
    testMatch: "**/credential-failure.spec.js",
  })),
});
