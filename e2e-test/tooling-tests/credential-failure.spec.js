import { execFile, spawn } from "node:child_process";
import { readFile, readdir } from "node:fs/promises";
import { promisify } from "node:util";
import { inflateRawSync } from "node:zlib";
import { test, expect } from "@playwright/test";

const execFileAsync = promisify(execFile);

test("stream redaction releases safe progress and handles overlapping tokens", async () => {
  const child = spawn(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      `
        import "./credential-safety.js";
        process.stdout.write(".");
        process.stdin.once("data", () => {
          process.stdout.write("ab", () => {
            process.stdout.write("cx");
            process.stdout.write("y stdout done\\n");
            process.stderr.write("ab", () => {
              process.stderr.write("cd stderr done\\n");
            });
          });
        });
      `,
    ],
    {
      env: {
        ...process.env,
        E2E_AUTH_TOKENS: JSON.stringify({
          owner: "abc",
          memberOne: "bcxy",
          memberTwo: "abcd",
        }),
      },
      stdio: ["pipe", "pipe", "pipe"],
    },
  );
  let stdout = "";
  let stderr = "";
  let receivedLive = false;
  child.stdout.on("data", (chunk) => {
    if (!receivedLive && chunk.toString().includes(".")) {
      receivedLive = true;
      child.stdin.end("continue\n");
    }
    stdout += chunk;
  });
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
  });
  const code = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      child.kill();
      reject(new Error("Safe progress was not emitted promptly"));
    }, 5000);
    child.once("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once("close", (status) => {
      clearTimeout(timer);
      resolve(status);
    });
  });
  expect(code).toBe(0);
  expect(receivedLive).toBe(true);
  expect(stdout).toContain(".");
  expect(stdout).toContain("[REDACTED]");
  expect(stdout).toContain("stdout done");
  expect(stderr).toContain("[REDACTED]");
  expect(stderr).toContain("stderr done");
  for (const token of ["abc", "bcxy", "abcd"]) {
    expect(stdout.includes(token)).toBe(false);
    expect(stderr.includes(token)).toBe(false);
  }
});

test("repeated overlapping token prefixes cannot stall output", async () => {
  const child = spawn(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      `
        import "./credential-safety.js";
        process.stdout.write("a".repeat(300));
        process.stdin.once("data", () => process.stdout.write(" done\\n"));
      `,
    ],
    {
      env: {
        ...process.env,
        E2E_AUTH_TOKENS: JSON.stringify({
          owner: "aaa",
          memberOne: "aab",
          memberTwo: "aaab",
        }),
      },
      stdio: ["pipe", "pipe", "pipe"],
    },
  );
  let stdout = "";
  let receivedLive = false;
  child.stdout.on("data", (chunk) => {
    stdout += chunk;
    if (!receivedLive) {
      receivedLive = true;
      child.stdin.end("continue\n");
    }
  });
  const code = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      child.kill();
      reject(new Error("Overlapping tokens stalled output"));
    }, 5000);
    child.once("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once("close", (status) => {
      clearTimeout(timer);
      resolve(status);
    });
  });
  expect(code).toBe(0);
  expect(receivedLive).toBe(true);
  expect(stdout).toContain("[REDACTED]");
  expect(stdout).toContain(" done");
  for (const token of ["aaa", "aab", "aaab"]) {
    expect(stdout.includes(token)).toBe(false);
  }
});

test("stream redaction preserves encoded bytes and write callbacks", async () => {
  const child = spawn(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      `
        import "./credential-safety.js";
        process.stdout.write("ff0061", "hex", () => {
          process.stdout.write("6263", "hex", () => process.stdout.write("!"));
        });
        process.stderr.write("OK", "utf16le", () => {
          process.stderr.write("YQ==", "base64", () => {
            process.stderr.write("YmM=", "base64", () => process.stderr.write("!"));
          });
        });
      `,
    ],
    {
      env: {
        ...process.env,
        E2E_AUTH_TOKENS: JSON.stringify({ owner: "abc" }),
      },
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  const stdout = [];
  const stderr = [];
  child.stdout.on("data", (chunk) => stdout.push(chunk));
  child.stderr.on("data", (chunk) => stderr.push(chunk));
  const code = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      child.kill();
      reject(new Error("Encoded write callback did not run"));
    }, 5000);
    child.once("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once("close", (status) => {
      clearTimeout(timer);
      resolve(status);
    });
  });
  expect(code).toBe(0);
  expect(Buffer.concat(stdout)).toEqual(
    Buffer.concat([Buffer.from([0xff, 0x00]), Buffer.from("[REDACTED]!")]),
  );
  expect(Buffer.concat(stderr)).toEqual(
    Buffer.concat([Buffer.from("OK", "utf16le"), Buffer.from("[REDACTED]!")]),
  );
});

test("failed authenticated requests do not expose credentials in reports", async () => {
  const tokens = {
    owner: "synthetic-owner-credential",
    memberOne: "synthetic-member-one-credential",
    memberTwo: "synthetic-member-two-credential",
  };
  let output;
  try {
    await execFileAsync(
      process.execPath,
      [
        "node_modules/@playwright/test/cli.js",
        "test",
        "--config",
        "playwright.credential.config.js",
        "--project",
        "desktop",
      ],
      {
        env: {
          ...process.env,
          DEBUG: "pw:api,pw:protocol",
          NODE_DEBUG: "",
          PWDEBUG: "0",
          E2E_AUTH_TOKENS: JSON.stringify(tokens),
        },
        maxBuffer: 5 * 1024 * 1024,
      },
    );
    throw new Error("Synthetic failures unexpectedly passed");
  } catch (error) {
    expect(error.code).toBe(1);
    output = `${error.stdout ?? ""}\n${error.stderr ?? ""}`;
  }
  expect(output).toContain("5 failed");
  expect(output).toContain("Private API request failed");
  expect(output).toContain("[REDACTED]");
  expect(output).toContain("API_CREDENTIAL_REACHED_SERVER");
  expect(output).toContain("BROWSER_CREDENTIAL_REACHED_SERVER");
  expect(output).toContain("stdout echo");
  expect(output).toContain("stderr echo");
  expect(output).toContain("stdout callback complete");
  expect(output).toContain("stderr callback complete");
  for (const token of Object.values(tokens)) {
    expect(output.includes(token)).toBe(false);
  }

  const checkBytes = (content) => {
    for (const token of Object.values(tokens)) {
      expect(content.includes(Buffer.from(token))).toBe(false);
    }
  };
  const checkZip = (zip) => {
    const end = zip.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
    expect(end).toBeGreaterThanOrEqual(0);
    const entries = zip.readUInt16LE(end + 10);
    let position = zip.readUInt32LE(end + 16);
    for (let index = 0; index < entries; index++) {
      expect(zip.readUInt32LE(position)).toBe(0x02014b50);
      const method = zip.readUInt16LE(position + 10);
      const size = zip.readUInt32LE(position + 20);
      const local = zip.readUInt32LE(position + 42);
      const start =
        local +
        30 +
        zip.readUInt16LE(local + 26) +
        zip.readUInt16LE(local + 28);
      const compressed = zip.subarray(start, start + size);
      expect([0, 8]).toContain(method);
      checkBytes(method === 8 ? inflateRawSync(compressed) : compressed);
      position +=
        46 +
        zip.readUInt16LE(position + 28) +
        zip.readUInt16LE(position + 30) +
        zip.readUInt16LE(position + 32);
    }
  };
  let embeddedReports = 0;
  async function checkFiles(directory) {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const path = `${directory}/${entry.name}`;
      if (entry.isDirectory()) await checkFiles(path);
      else {
        const content = await readFile(path);
        checkBytes(content);
        if (path.endsWith(".zip")) checkZip(content);
        if (path.endsWith(".html")) {
          for (const match of content
            .toString("utf8")
            .matchAll(/data:application\/zip;base64,([A-Za-z0-9+/=]+)/g)) {
            embeddedReports++;
            checkZip(Buffer.from(match[1], "base64"));
          }
        }
      }
    }
  }
  await checkFiles("target/credential-check");
  expect(embeddedReports).toBeGreaterThan(0);
});
