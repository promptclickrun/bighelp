import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { RoomDriver } from "../rooms-driver.mjs";
import { RoomStore } from "../rooms-store.mjs";
import { registerRooms } from "../rooms.mjs";

const room_id = "discussion";
const members = ["default", "second"].map(profile => ({
  profile, member_id: "id-" + profile, handle: profile, target: { kind: "local", profile },
}));
const create = { name: "Discussion", members };
const send = (text, event_id = randomUUID()) => ({ event_id, payload: { thread_id: "thread", text } });
const owner = { createdVia: "operator", createdActor: { type: "human", id: "gateway-owner" } };

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "bighelp-group-"));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  const profiles = new Map([["default", "main"], ["second", "second"]]);
  const sessions = new Map();
  const runs = new Map();
  const approved = [];
  const calls = [];
  const native = {
    approvals: [],
    async dispatch(method, input) {
      calls.push({ method, input });
      switch (method) {
        case "sessions.create": {
          const { key, agentId } = input;
          assert.match(key, new RegExp("^agent:" + agentId + ":bighelp-room:[0-9a-f-]{36}$"));
          const session = { key, sessionId: randomUUID(), activeRunIds: [], ...owner };
          sessions.set(key, session);
          return { key, sessionId: session.sessionId, entry: session };
        }
        case "chat.send": {
          const session = sessions.get(input.sessionKey);
          assert.equal(session.sessionId, input.expectedSessionId);
          const runId = input.idempotencyKey;
          assert.equal(runs.has(runId), false);
          runs.set(runId, { runId, status: "timeout" });
          session.activeRunIds.push(runId);
          return { runId };
        }
        case "agent.wait": return runs.get(input.runId);
        case "exec.approval.list": return native.approvals;
        case "exec.approval.resolve":
          approved.push(input);
          native.approvals = [];
          return { ok: true };
        case "sessions.describe": return { session: sessions.get(input.key) };
        case "chat.abort": {
          const session = sessions.get(input.sessionKey);
          assert.equal(input.sessionId, session.sessionId);
          assert.deepEqual(session.activeRunIds, [input.runId]);
          session.activeRunIds = [];
          return { aborted: true };
        }
        case "chat.history": {
          const session = sessions.get(input.sessionKey);
          return { sessionKey: session.key, sessionId: session.sessionId, messages: session.messages ?? [] };
        }
        default: throw new Error("Unexpected native dispatch " + method);
      }
    },
  };
  // Re-open every time, as when the plugin/Gateway process has restarted.
  async function rpc(method, input = {}, allowsApprovals = true) {
    const store = new RoomStore(dir, () => {});
    try {
      const driver = new RoomDriver(store, profiles, native.dispatch, allowsApprovals, native.route);
      return await driver.perform("groups." + method, { room_id, ...input });
    } finally { store.close(); }
  }
  return { dir, rpc, profiles, sessions, runs, calls, native, approved };
}

test("local agent roster, stable authority, event replay and a separate native run per member", async t => {
  const { rpc, runs, sessions, calls } = fixture(t);
  const cap = await rpc("capabilities");
  assert.equal(cap.room_link.enabled, false);
  assert.deepEqual(cap.seatable_profiles, ["default", "second"]);
  await assert.rejects(rpc("create", { ...create, members: [members[0], members[0]] }));
  await assert.rejects(rpc("create", { ...create, members: [members[0], { ...members[1], target: { kind: "peer" } }] }));
  await assert.rejects(rpc("create", create, false));
  await rpc("create", create);
  await rpc("create", create);
  await assert.rejects(rpc("create", { ...create, name: "Substitution" }));
  const rename = { event_id: "rename", name: "Local room" };
  await rpc("rename", rename);
  await rpc("rename", rename);
  await rpc("context", { event_id: "purpose", purpose: "  Review today ", notes: "Work together." });
  assert.equal((await rpc("list")).rooms[0].name, rename.name);
  const request = send("Welcome.");
  assert.deepEqual(await rpc("send", request), await rpc("send", request));
  await assert.rejects(rpc("send", send("Changed", request.event_id)));
  assert.equal(runs.size, 2);
  assert.equal(sessions.size, 2);
  for (const { input } of calls.filter(call => call.method === "chat.send")) {
    assert.match(input.message, /Review today/);
    assert.match(input.message, /gateway-owner/);
    const session = sessions.get(input.sessionKey);
    const runId = input.idempotencyKey;
    runs.set(runId, { runId, status: "ok", terminalReceipt: { runId, sessionId: session.sessionId },
      terminalReply: { disposition: "visible", text: "Agent says hello" } });
  }
  const state = await rpc("state");
  assert.equal(state.driver_status.working, false);
  const first = await rpc("log", { limit: 2 });
  assert.equal(first.has_more, true);
  const next = await rpc("log", { since_seq: first.cursor });
  assert.equal(next.authority.gateway_id, cap.authority_gateway_id);
  const events = [...first.events, ...next.events];
  assert.deepEqual(events.map(event => event.seq), events.map((_, idx) => idx + 1));
  assert.equal(events.filter(event => event.kind === "message.member").length, 2);
  assert.equal(events.at(-1).payload.status, "settled");
  assert.equal(JSON.stringify(events).includes("bighelp-room:"), false);
  await rpc("send", send("@second, go on"));
  const member = calls.filter(call => call.method === "chat.send").at(-1).input;
  assert.equal(runs.size, 3);
  assert.match(member.sessionKey, /^agent:second:/);
  assert.match(member.message, /Agent says hello/);
  assert.deepEqual(await rpc("stop", { cancel_id: "stop" }), { cancelled: 1 });
  await rpc("stop", { cancel_id: "stop" });
  assert.equal(calls.filter(call => call.method === "chat.abort").length, 1);
  assert.deepEqual(await rpc("disband"), await rpc("disband"));
  assert.deepEqual((await rpc("list")).rooms, []);
  await assert.rejects(rpc("send", send("stale")));
  assert.ok((await rpc("state", { include_disbanded: true })).room.disbanded_at);
});

test("approvals bind to a visible command on this physical session, run and generation", async t => {
  const { rpc, native, sessions, approved } = fixture(t);
  await rpc("create", create);
  await rpc("send", send("Ask @second"));
  const [session] = sessions.values();
  const request = { sessionKey: session.key, sessionId: session.sessionId, runId: session.activeRunIds[0],
    command: "echo Review", allowedDecisions: ["allow-once", "allow-always", "deny"], warningText: "Review this" };
  const pending = { id: randomUUID(), approvalKind: "exec", expiresAtMs: Date.now() + 30000, request };
  native.approvals = [pending, { ...pending, id: "expired", expiresAtMs: 0 },
    ...[{ sessionKey: "other" }, { sessionId: "other" }, { runId: "other" }, { hasReviewEvidence: true }]
      .map(change => ({ ...pending, id: randomUUID(), request: { ...request, ...change } }))];
  const actions = (await rpc("state")).driver_status.pending_actions;
  assert.equal(actions.length, 1);
  const [item] = actions;
  assert.deepEqual(item.approval.choices, ["once", "deny"]);
  assert.match(item.approval.description, /Review this/);
  const input = { ...item, choice: "once" };
  await assert.rejects(rpc("approve", { ...input, execution_generation: 2 }));
  await assert.rejects(rpc("approve", { ...input, choice: "always" }));
  await assert.rejects(rpc("approve", { ...input, request_id: "expired" }));
  await assert.rejects(rpc("approve", input, false));
  session.activeRunIds = [];
  await assert.rejects(rpc("approve", input));
  session.activeRunIds = [request.runId];
  await rpc("approve", input);
  await assert.rejects(rpc("approve", input));
  assert.deepEqual(approved, [{ id: pending.id, decision: "allow-once" }]);
});

test("retry creates one new generation, unconfirmed output is never republished", async t => {
  const { rpc, runs, sessions, dir } = fixture(t);
  await rpc("create", create);
  await rpc("send", send("@second hello"));
  const [first] = runs.values();
  first.status = "error";
  const [failed] = (await rpc("state")).driver_status.pending_actions;
  assert.equal(failed.kind, "retry");
  await assert.rejects(rpc("retry", { ...failed, task_id: "other" }));
  const result = await rpc("retry", failed);
  assert.equal(result.task.execution_generation, 2);
  assert.deepEqual(result, await rpc("retry", failed));
  assert.equal(runs.size, 2);
  const latest = Array.from(sessions.values()).at(-1);
  latest.activeRunIds = [];
  latest.messages = [{ role: "assistant", stopReason: "stop", content: "Do not publish",
    __openclaw: { runId: first.runId } }];
  const store = new RoomStore(dir, () => {});
  try {
    const data = store.read(room_id);
    store.write(data, () => { data.tasks[0].startedAt = Date.now() - 60000; });
  } finally { store.close(); }
  const [uncertain] = (await rpc("state")).driver_status.pending_actions;
  assert.equal(uncertain.kind, "discard");
  await assert.rejects(rpc("retry", uncertain));
  assert.deepEqual(await rpc("discard", uncertain), await rpc("discard", uncertain));
  assert.equal(JSON.stringify(await rpc("log")).includes("Do not publish"), false);
});

test("authenticated operator boundary rejects synthetic, delegated or stale callers", async () => {
  let handler;
  let dispatches = 0;
  const api = { config: { gateway: { auth: { mode: "token" } } }, registerGatewayMethod(name, callback, options) {
    assert.equal(name, "bighelp.groups");
    assert.equal(options.scope, "operator.write");
    handler = callback;
  } };
  let current;
  registerRooms(api, { authority: () => current, dispatch() { dispatches++; } });
  const client = { connId: "socket", connect: { role: "operator" } };
  const auth = { scopes: ["operator.read", "operator.write"], attributionProfileId: "gateway-owner" };
  for (const changes of [{ scopes: [] }, { attributionProfileId: "guest" }, { requiredGrantPluginId: "delegate" },
    { personProfileId: "person" }, { synthetic: true }]) {
    current = { ...auth, ...changes };
    const result = await handler({ client: { ...client, internal: { syntheticClient: changes.synthetic } },
      params: { method: "groups.list", input: {} }, respond: (ok, data, error) => error.code });
    assert.equal(result, "FORBIDDEN");
  }
  assert.equal(dispatches, 0);
});


test("lead and automatic picks are restricted to the room and explicit mentions bypass inference", async t => {
  const { rpc, native, sessions } = fixture(t);
  const picks = [];
  native.route = async (agent, input) => {
    picks.push([agent, input.lead]);
    return picks.length === 1 ? ["id-second"] : ["external"];
  };
  await rpc("create", create);
  const edit = { purpose: "Work", notes: "", routing: "lead", lead_member_id: "id-default", event_id: "lead" };
  await assert.rejects(rpc("context", { ...edit, lead_member_id: "outside" }));
  await rpc("context", edit);
  const request = send("Choose a member");
  await rpc("send", request);
  await rpc("send", request);
  assert.match(Array.from(sessions.keys())[0], /^agent:second:/);
  await rpc("send", send("@default start"));
  assert.equal(picks.length, 1);
  await rpc("context", { purpose: "", notes: "", routing: "auto", event_id: "auto" });
  await rpc("send", send("Another task"));
  assert.deepEqual(picks, [["main", "id-default"], ["main", undefined]]);
  assert.equal(sessions.size, 4);
  const { events } = await rpc("log", {});
  assert.deepEqual(events.find(x => x.kind === "room.assignment").payload.member_ids, ["id-second"]);
  assert.equal(events.find(x => x.kind === "room.routed").payload.fallback, true);
});

test("a lost native receipt is recovered once from the exact transcript after restart", async t => {
  const { dir, rpc, sessions, runs } = fixture(t);
  await rpc("create", create);
  await rpc("send", send("@second, recover"));
  const [session] = sessions.values();
  const [runId] = session.activeRunIds;
  session.activeRunIds = [];
  session.messages = [
    { role: "assistant", content: "another run", stopReason: "stop", __openclaw: { runId: "other" } },
    { role: "assistant", content: [{ type: "text", text: "recovered" }], stopReason: "stop", __openclaw: { runId } },
  ];
  const first = new RoomStore(dir, () => {});
  const second = new RoomStore(dir, () => {});
  try {
    const before = first.read(room_id);
    const stale = second.read(room_id);
    first.write(before, () => { before.tasks[0].startedAt = Date.now() - 60000; });
    assert.throws(() => second.write(stale, () => { stale.tasks = []; }));
  } finally {
    first.close();
    second.close();
  }
  const { events } = await rpc("log");
  assert.deepEqual(events.filter(e => e.kind === "message.member").map(e => e.payload.text), ["recovered"]);
  assert.deepEqual((await rpc("log")).events, events);
  assert.equal(runs.size, 1);
});
