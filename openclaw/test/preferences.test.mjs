import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { preferences, registerPreferences } from "../preferences.mjs";

test("preferences survive reconnect, fence stale writes and isolate agent and field", t => {
  const root = mkdtempSync(join(tmpdir(), "bighelp-prefs-"));
  t.after(() => rmSync(root, { recursive: true }));
  const read = input => preferences(root, { agent: "main", item: "display", ...input });
  assert.deepEqual(read(), { value: null, revision: 0 });
  const value = { description: "Example" };
  assert.deepEqual(read({ revision: 0, value }), { revision: 1 });
  assert.deepEqual(read({ revision: 0, value: {} }), { conflict: true });
  assert.deepEqual(read({ agent: "other" }), { value: null, revision: 0 });
  read({ item: "avatar", revision: 0, value: { found: true } });
  assert.deepEqual(read(), { revision: 1, value, hasAvatar: true });
  assert.throws(() => read({ item: "../settings" }));
  assert.throws(() => read({ item: "voice", revision: 0, value: { text: "a".repeat(9000) } }));
  symlinkSync(root, join(root, "alias"));
  assert.throws(() => preferences(join(root, "alias"), { agent: "main", item: "display" }));
});

test("a synthetic client cannot use an owner or plugin grant to read preferences", async () => {
  let handler;
  registerPreferences({ registerGatewayMethod: (_, fn) => { handler = fn; } }, { authority: () => ({ scopes: ["operator.admin"] }) });
  let ok;
  await handler({ client: { connId: "fixture", internal: { syntheticClient: true } }, respond: result => { ok = result; } });
  assert.equal(ok, false);
});
