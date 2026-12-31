import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createHash } from "node:crypto";

test("the app's fresh-install consent fixture matches the stock Git declaration", async () => {
  const read = path => readFile(new URL(path, import.meta.url), "utf8");
  const root = JSON.parse(await read("../../openclaw.plugin.json"));
  const fixture = await read("../../BighelpTests/OpenClawPluginsTests.swift");
  // OpenClaw 2026.12.24 computeDeclaredSurfaceHash. Keep the group order.
  const declared = {
    channels: [], providers: [], tools: root.contracts.tools.toSorted(),
    contracts: Object.entries(root.contracts).flatMap(([key, values]) =>
      values.map(value => key + ": " + value)).sort(),
    hooks: [], mcpServers: [], cliCommands: [], cliBackends: [],
    skills: root.skills.toSorted(), dangerousConfigFlags: [],
  };
  const digest = createHash("sha256").update(JSON.stringify(declared)).digest("hex");
  assert.equal(/let digest = "([0-9a-f]{64})"/.exec(fixture)?.[1], digest);
});
