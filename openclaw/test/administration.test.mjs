import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createHmac } from "node:crypto";
import { Readable } from "node:stream";
import { archives, registerAdministration } from "../administration.mjs";

async function harness(t) {
  const root = await mkdtemp(join(tmpdir(), "bighelp-admin-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const methods = new Map();
  const deliveries = [];
  let route;
  const auth = { scopes: ["operator.admin"], attributionProfileId: "gateway-owner", revalidate() {}, assertCurrent() {} };
  const api = {
    config: { gateway: { auth: { mode: "token" } }, agents: { entries: { writer: {} } } },
    runtime: { state: { resolveStateDir: () => root }, agent: { resolveAgentWorkspaceDir: () => join(root, "writer") },
      channel: { outbound: { loadAdapter: async channel => ({
        sendText: async ({ to, text }) => { deliveries.push({ channel, to, text }); return { messageId: "test" }; },
      }) } } },
    registerGatewayMethod: (method, handler) => methods.set(method, handler),
    registerHttpRoute: value => { route = value; },
  };
  const sdk = {
    authority: () => auth,
    dispatch: async method => {
      assert.equal(method, "agents.list");
      return { ok: true, payload: { agents: [{ id: "writer" }] } };
    },
  };
  registerAdministration(api, sdk);
  const client = { connId: "socket", connect: { role: "operator" } };
  const rpc = params => methods.get("bighelp.subscriptions")({
    client, params: { agentId: "writer", ...params }, respond: (ok, value) => ({ ok, value }),
  });
  const post = async (id, secret, body) => {
    const bytes = Buffer.from(JSON.stringify(body));
    const req = Object.assign(Readable.from([bytes]), {
      method: "POST", url: route.path + id,
      headers: { "content-type": "application/json", "x-hub-signature-256":
        "sha256=" + createHmac("sha256", secret).update(bytes).digest("hex") },
    });
    const response = { end() {} };
    await route.handler(req, response);
    return response.statusCode;
  };
  return { root, rpc, post, auth, deliveries };
}

test("route changes require owner and latest revision; events cannot redirect, replay, or run disabled subscriptions", async t => {
  const { rpc, post, auth, deliveries } = await harness(t);
  const create = { action: "create", name: "notify", delivery: "slack", target: "fixed", deliverOnly: true,
    prompt: "", description: "Fixture", events: ["update"], skills: [] };
  auth.scopes = ["operator.read"];
  assert.equal((await rpc(create)).ok, false);
  auth.scopes = ["operator.admin"];
  assert.equal((await rpc({ ...create, agentId: "missing" })).ok, false);
  const { id, secret, revision } = (await rpc(create)).value;
  assert.equal((await rpc(create)).ok, false);
  assert.equal(JSON.stringify(await rpc({ action: "list" })).includes(secret), false);
  const event = { event: "update", text: "test", target: "wrong", channel: "telegram" };
  assert.equal(await post(id, "wrong", event), 403);
  assert.equal(await post(id, secret, { ...event, event: "filtered" }), 204);
  assert.equal(await post(id, secret, event), 204);
  assert.equal(await post(id, secret, event), 204);
  assert.deepEqual(deliveries, [{ channel: "slack", to: "fixed", text: "test" }]);
  const stopped = await rpc({ action: "enabled", id, revision, enabled: false });
  assert.equal(await post(id, secret, { ...event, text: "paused" }), 403);
  assert.equal((await rpc({ action: "remove", id, revision })).ok, false);
  assert.equal((await rpc({ action: "remove", id, revision: stopped.value.revision })).ok, true);
  assert.equal((await rpc({ action: "list" })).value.subscriptions.length, 0);
});

test("archived logs use an opaque whitelist, redact numbered log records, reject symlinks and page complete lines", async t => {
  const { root } = await harness(t);
  const activePath = join(root, "openclaw-2026-12-27.log");
  const options = { activePath, current() {}, redact: s => s.replace("secret", "masked") };
  const line = JSON.stringify({ time: "2026-12-27T10:00:00.000Z", _meta: { name: "gateway", logLevelName: "info" },
    1: "secret", body: "private" }) + "\n";
  await writeFile(activePath, line.repeat(501));
  await symlink(activePath, join(root, "openclaw-2026-12-26.log"));
  const { files } = await archives({ action: "list" }, options);
  assert.equal(files.length, 1);
  const id = files[0].id;
  const result = await archives({ action: "read", id, offset: 0 }, options);
  assert.equal(result.lines.length, 500);
  assert.doesNotMatch(JSON.stringify(result), /private|secret/);
  assert.match(result.lines[0], /masked/);
  const last = await archives({ action: "read", id, offset: result.next }, options);
  assert.equal(last.lines.length, 1);
  assert.equal(last.end, true);
  await assert.rejects(archives({ action: "read", id: "../other", offset: 0 }, options));
  await assert.rejects(archives({ action: "read", id, offset: 1 }, options));
});
