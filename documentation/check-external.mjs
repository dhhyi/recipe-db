import { readFile } from "node:fs/promises";

let urls;
try {
  urls = JSON.parse(await readFile(".generated/external.json", "utf8"));
} catch {
  throw new Error("Run pnpm build before checking external links");
}
let failures = 0;
for (const url of urls) {
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(10000) });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    console.log(`OK ${url}`);
  } catch (error) {
    failures++;
    console.error(`FAIL ${url}: ${error.message}`);
  }
}
if (failures) process.exitCode = 1;
