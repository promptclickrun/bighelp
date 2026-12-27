import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { copySkills, copyCredentials, visiblePrefix } from "../agent-copy.mjs";

test("checkpoint ends inclusively, preserves user text, excludes hidden state and later turns", () => {
  const rows = [
    { entryId: "one", message: { role: "assistant", content: [{ type: "thinking" }, { type: "text", text: "OK" }] } },
    { entryId: "two", message: { role: "user", content: "Hello", idempotencyKey: "original" } },
    { entryId: "three", message: { role: "assistant", content: "Next" } },
  ];
  const copy = visiblePrefix(rows, "two");
  assert.equal(copy.length, 2);
  assert.equal(copy[0].message.content.length, 1);
  assert.equal(copy[1].message.content, "Hello");
  assert.equal(copy[1].message.idempotencyKey, undefined);
  assert.throws(() => visiblePrefix(rows, "missing"));
});

test("workspace skills refuse links and provider stores copy only under the SDK lock", async t => {
  const root = await mkdtemp(join(tmpdir(), "bighelp-copy-"));
  t.after(() => rm(root, { force: true, recursive: true }));
  const src = join(root, "src"), dest = join(root, "dest");
  await mkdir(join(src, "skills"), { recursive: true });
  await mkdir(dest);
  await writeFile(join(src, "skills", "SKILL.md"), "Sample");
  await symlink(root, join(src, "skills", "link"));
  await assert.rejects(copySkills(src, dest, () => {}));
  await rm(join(src, "skills", "link"));
  await copySkills(src, dest, () => {});
  assert.equal(await readFile(join(dest, "skills", "SKILL.md"), "utf8"), "Sample");
  const source = { profiles: { example: { provider: "fixture" } } }, target = { profiles: {} };
  const sdk = { resolveAgentDir: (_, id) => join(root, id),
    ensureAuthProfileStoreForLocalUpdateAsync: async path => path === src ? source : target,
    updateAuthProfileStoreWithLock: async ({ agentDir, updater }) => {
      assert.equal(agentDir, dest);
      return updater(target);
    } };
  await copyCredentials(sdk, {}, "src", "dest", () => {});
  assert.deepEqual(target, source);
  target.profiles.example.provider = "other";
  await assert.rejects(copyCredentials(sdk, {}, "src", "dest", () => {}));
});
