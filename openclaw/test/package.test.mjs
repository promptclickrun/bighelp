import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const json = async path => JSON.parse(await readFile(new URL(path, import.meta.url), "utf8"));

test("the repository root is the same OpenClaw plugin as the manual subdirectory", async () => {
  const root = await json("../../openclaw.plugin.json");
  const sub = await json("../openclaw.plugin.json");
  assert.deepEqual(root, { ...sub, skills: sub.skills.map(path => "openclaw/" + path) });
  const client = await readFile(new URL("../../Bighelp/DirectHermes/OpenClawPlugins.swift", import.meta.url), "utf8");
  const reviewed = /static let reviewedTools: Set<String> = \[([\s\S]*?)\]/.exec(client);
  assert.ok(reviewed);
  assert.deepEqual([...reviewed[1].matchAll(/"([^"]+)"/g)].map(match => match[1]).sort(), root.contracts.tools.toSorted());
  const pkg = await json("../../package.json");
  assert.equal(pkg.version, (await json("../package.json")).version);
  assert.equal(pkg.name, "@bighelp/openclaw");
  assert.deepEqual(pkg.openclaw.extensions, ["./openclaw/index.mjs"]);
});
