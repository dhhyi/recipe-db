import navigation from "@11ty/eleventy-navigation";
import { readFileSync } from "node:fs";

export default function (config) {
  config.setUseGitIgnore(false);
  config.addPlugin(navigation);
  config.addGlobalData(
    "banner",
    readFileSync(
      new URL("../design/src/assets/banner.svg", import.meta.url),
      "utf8",
    ),
  );
  return {
    dir: {
      input: ".generated",
      includes: "../src",
      output: "_site",
    },
    pathPrefix: "/documentation/",
  };
}
