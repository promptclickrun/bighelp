import assert from "node:assert/strict";
import { randomUUID, createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { cp, mkdtemp, mkdir, readdir, readFile, readlink, rename, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
import { chmod } from "node:fs/promises";
import { Companion, timing, Worker } from "../companion/client.mjs";
import { brief, chatBrief, unattendedTools } from "../brief.mjs";
import { primaryAgent, register, toolsAllowed } from "../runtime.mjs";

const companionPath = process.env.BIGHELP_PLUGIN_PATH;
const agentId = "main";
const sessionId = randomUUID();
const sessionKey = "agent:main:bighelp:" + randomUUID();
const ctx = { sessionKey, agentId, sessionId, runId: randomUUID() };
const native = "/api/plugins/loopdy/native/";
const guest = { scopes: ["operator.read"] };
const owner = { scopes: ["operator.write"], assertCurrent() {}, async revalidate() {} };

function setup(workspace, allowWorkspaceWrites = true, liveVoice = false) {
  const plugin = { hooks: {}, chats: {}, registrations: [], transcript: [], entry: { sessionId, createdVia: "operator", chatType: "direct",
    participants: [{ identity: { type: "profile", id: "gateway-owner" } }], participantCount: 1,
    createdActor: { type: "human", source: "profile", id: "gateway-owner" } } };
  const config = { gateway: { auth: { mode: "token" } } };
  const api = {
    config, pluginConfig: { companionPath, allowWorkspaceWrites, liveVoice, python: process.env.PYTHON ?? "python3" },
    runtime: { state: { resolveStateDir: () => workspace }, events: {
      onAgentEvent: listener => { plugin.agentEvent = listener; },
      onApprovalDecision: listener => { plugin.approvalDecision = listener; },
    }, agent: {
      resolveAgentWorkspaceDir: (_, id) => join(workspace, id),
      session: {
        resolveStorePath() {},
        async getSessionEntryByIdAsync(query) {
          if (query.agentId !== agentId && query.agentId !== "other") return;
          if (query.agentId === agentId && query.sessionId === sessionId) return { sessionKey, entry: plugin.entry };
          const other = Object.entries(plugin.chats).find(([key, entry]) => key.startsWith("agent:" + query.agentId + ":") && entry.sessionId === query.sessionId);
          if (other) return { sessionKey: other[0], entry: other[1] };
        },
        async getSessionEntryAsync(query) {
          if (query.agentId !== agentId && query.agentId !== "other") return;
          if (!query.sessionKey.startsWith("agent:" + query.agentId + ":")) return;
          return query.sessionKey === sessionKey ? plugin.entry : plugin.chats[query.sessionKey];
        },
      },
    } },
    registerHttpRoute: route => plugin.route = route,
    registerTool: (factory, options) => plugin.registrations.push({ factory, options }),
    registerService: service => plugin.service = service,
    on: (name, observer) => plugin.hooks[name] = observer,
    logger: { warn(message) { plugin.log ? plugin.log.push(message) : assert.fail(message); } },
  };
  const sdk = {
    authority: () => plugin.authority ?? owner,
    resolveDefaultAgentId: () => agentId,
    listAgentIds: () => [agentId, "other"],
    history: query => { plugin.historyQuery = query; return plugin.history ?? []; },
    // sessions.describe and the transcript append, with the answers OpenClaw 2026.12.22 gave the plugin.
    dispatch: async (method, params) => {
      if (method === "session.members.listEvidence") {
        const owner = { type: "human", id: "gateway-owner" };
        return { ok: true, payload: { sessionKey: params.sessionKey, owner, role: "owner",
          members: [], identities: [owner], toolGrants: [], permissions: [], ...plugin.sharing } };
      }
      assert.deepEqual([method, params], ["sessions.describe", { key: sessionKey }]);
      return { ok: true, payload: { session: { key: sessionKey, sessionId, hasActiveRun: plugin.running === true } } };
    },
    // resolveAgentRunLifecycleTerminalFacts, as OpenClaw 2026.12.22's own answered for every end in these tests.
    outcome: ({ phase, data }) => ({ reason: phase === "end" ? "completed" : data.timeoutPhase ? "hard_timeout" :
      data.livenessState === "blocked" ? "blocked" : !data.aborted ? "failed" : data.stopReason === "stop" ? "cancelled" : "aborted" }),
    append: async ({ messages, ...chat }) => {
      assert.deepEqual(chat, { agentId, sessionKey, sessionId, storePath: undefined });
      if (plugin.appendFails) throw new Error("Transcript session changed before batch append");
      plugin.transcript.push(...messages.map(({ message }) => message));
      return messages.map(() => ({ appended: true }));
    },
  };
  register(api, sdk);
  plugin.api = api;
  // A run's tools are what every registration gives it, as the Gateway puts them together.
  plugin.factory = context => {
    const tools = plugin.registrations.flatMap(({ factory }) => factory(context) ?? []);
    return tools.length ? tools : null;
  };
  plugin.options = { optional: plugin.registrations.every(({ options }) => options.optional),
    names: plugin.registrations.flatMap(({ options }) => options.names) };
  // A run's last word: OpenClaw says once that every attempt of it is over.
  plugin.settled = (runId, data) => plugin.agentEvent({ stream: "lifecycle", runId, sessionKey,
    data: { ...data.phase ? {} : { phase: "end", stopReason: "stop", aborted: false, livenessState: "working" }, ...data, executionSettled: true } });
  plugin.request = async (path, data, extraHeaders = {}, method) => {
    const body = Buffer.isBuffer(data) ? data : Buffer.from(JSON.stringify(data ?? {}));
    const req = Readable.from(data === undefined ? [] : [body]);
    req.method = method ?? (data === undefined ? "GET" : "POST");
    req.url = path.startsWith("/") ? path : native + path;
    req.headersDistinct = {
      authorization: ["Bearer test"],
      "content-type": ["application/json"], "x-loopdy-request-id": [randomUUID()],
      ...plugin.context && { "if-match": [plugin.context] }, ...extraHeaders,
    };
    const res = {
      headers: {},
      writeHead(status, headers) { this.statusCode = status; this.headers = headers; },
      setHeader(key, value) { this.headers[key] = value; },
      end(body) { if (body?.length) this.body = JSON.parse(body); },
    };
    assert.equal(await plugin.route.handler(req, res), true);
    return res;
  };
  plugin.post = async (...args) => {
    const response = await plugin.request(...args);
    assert.equal(response.statusCode, 200, JSON.stringify(response.body));
    return response.body;
  };
  plugin.tool = async (name, params, binding = ctx) => {
    const tool = plugin.factory(binding).find(tool => tool.name === name);
    assert.ok(tool);
    const result = await tool.execute(randomUUID(), params);
    assert.deepEqual(result.details, JSON.parse(result.content[0].text));
    return result.details;
  };
  return plugin;
}

// No hook waits for what it tells the worker, so a test looks until it has arrived.
async function eventually(check) {
  for (let i = 0; ; ++i) {
    try {
      return await check();
    } catch (error) {
      if (i === 100) throw error;
      await new Promise(resolve => setTimeout(resolve, 30));
    }
  }
}

test("only Gateway-authorized operator requests enter the companion", async () => {
  const plugin = setup(".");
  assert.equal(plugin.route.auth, "gateway");
  assert.equal(plugin.route.match, "prefix");
  assert.equal(plugin.options.optional, true);
  assert.equal(plugin.factory(ctx), null);
  plugin.authority = guest;
  assert.equal((await plugin.request("context")).statusCode, 403);
  plugin.authority = { ...owner, personProfileId: "guest" };
  assert.equal((await plugin.request("context")).statusCode, 403);
  plugin.authority = { ...owner, requiredGrantPluginId: "delegate" };
  assert.equal((await plugin.request("context")).statusCode, 403);
  plugin.authority = owner;
  for (const authorization of [[], ["Bearer one", "Bearer two"], ["Basic test"]]) {
    assert.equal((await plugin.request("context", undefined, { authorization })).statusCode, 403);
  }
  assert.equal((await plugin.request("context")).statusCode, 503);
});

// The README's plugin entry: with conversation access, so the Gateway calls the hooks.
const plugins = { entries: { bighelp: { hooks: { allowConversationAccess: true } } } };
const real = { skip: !companionPath && "set BIGHELP_PLUGIN_PATH to a bighelp-plugin checkout" };
async function launch(t, allowWorkspaceWrites = true, liveVoice = false, tools = { alsoAllow: ["bighelp"] }, python, session, channels) {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  const workspace = join(stateDir, "main");
  await mkdir(workspace);
  await mkdir(join(stateDir, "other"));
  const plugin = setup(stateDir, allowWorkspaceWrites, liveVoice);
  plugin.stateDir = stateDir;
  if (python) plugin.api.pluginConfig.python = python;
  const config = { gateway: { auth: { mode: "token" } }, tools, plugins, session, channels };
  if (!tools.alsoAllow) plugin.log = [];
  plugin.service.start({ stateDir, config });
  t.after(async () => {
    await plugin.service.stop();
    await rm(stateDir, { force: true, recursive: true });
  });
  const response = await plugin.request("context");
  assert.equal(response.statusCode, 200);
  const features = response.body.features;
  assert.equal(features.includes("native-core-files-v1"), false);
  assert.equal(features.includes("native-uploads-v1"), allowWorkspaceWrites);
  assert.equal(features.includes("native-voice-v1"), liveVoice);
  assert.ok(features.includes("native-device-tools-v1"));
  assert.ok(features.includes("bighelp-openclaw-cards-v1"));
  assert.ok(features.includes("bighelp-openclaw-notifications-v1"));
  assert.ok(features.includes("bighelp-openclaw-main-v1"));
  assert.equal(features.includes("bighelp-openclaw-tools-v1"), tools.alsoAllow !== undefined);
  const productSchema = plugin.factory(ctx)?.find(tool => tool.name === "bighelp_show_app")?.parameters?.properties;
  if (productSchema) assert.equal(features.includes("native-html-products-v1"), Object.hasOwn(productSchema, "products"));
  // Nothing here watches OpenClaw's browser, so the app must not ask for a preview.
  assert.ok(!features.includes("native-browser-previews-v1"));
  assert.equal(response.body.principal, null);
  assert.ok(!features.includes("native-host-restart-v1"));
  assert.match(response.headers.etag, /^"sha256:[a-f0-9]{64}"$/);
  plugin.context = response.headers.etag;
  return { plugin, workspace };
}

test("native main chats bind the current private operator session for each bot", real, async t => {
  for (const mainKey of [undefined, "desk"]) {
    const { plugin: p } = await launch(t, false, false, undefined, undefined, { mainKey });
    for (const agentId of ["main", "other"]) {
      const key = "agent:" + agentId + ":" + (mainKey ?? "main");
      const sessionId = randomUUID();
      const turn = { agentId, sessionId, sessionKey: key, runId: randomUUID(), messageChannel: "webchat" };
      const entry = { ...p.entry, sessionId, delivery: { kind: "none" } };
      p.chats[key] = entry;
      const note = { agentId: agentId === "main" ? "default" : agentId, sessionId, name: "Sam", personId: randomUUID() };
      assert.equal(p.factory(turn), null);
      await p.post("people/speaking", note);
      const resolve = { agentId: note.agentId, storedId: sessionId, items: [{ itemId: "a", text: "Hello" }] };
      assert.deepEqual((await p.post("attachments/resolve", resolve)).items[0].attachments, []);
      assert.equal(p.historyQuery.sessionKey, key);
      assert.equal(p.historyQuery.agentId, agentId);
      const notice = "/api/plugins/loopdy/notifications/enrollments/" + randomUUID() + "/sessions?profile=" + note.agentId;
      const body = { version: 1, profile: note.agentId, sessionId, enabled: true };
      const response = await p.request(notice, body, {}, "PUT");
      assert.equal(response.body.detail.code, "notification_enrollment_inactive");
      assert.equal((await p.request(notice, { ...body, sessionId: randomUUID() }, {}, "PUT")).body.error.code, "session_not_found");
      // Stock 2026.12.24 changes delivery from none to internal on chat.send.
      entry.delivery = { kind: "internal" };
      assert.match(JSON.stringify(await p.tool("bighelp_people", {}, turn)), /Sam/);
      await p.post("people/speaking", note);
      assert.match(JSON.stringify(await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, turn)), /Sam/);
      for (const patch of [{ senderIsOwner: false }, { messageChannel: "telegram" },
          { requester: { channel: "telegram" } }, { sessionId: randomUUID() }]) {
        assert.equal(p.factory({ ...turn, ...patch }), null);
      }
      assert.equal(p.factory({ ...turn, runId: randomUUID() }), null);
      const tool = p.factory(turn).find(tool => tool.name === "bighelp_people");
      for (const sharing of [{ publicShare: { id: randomUUID() } }, { members: ["reader"] },
          { permissions: [{}] }, { role: "viewer" }, { sessionKey: "agent:wrong:main" }]) {
        p.sharing = sharing;
        assert.equal((await p.request("people/speaking", note)).statusCode, 404);
        assert.equal(p.factory(turn), null);
        assert.equal(await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, turn), undefined);
      }
      p.sharing = undefined;
      await p.post("people/speaking", note);
      for (const patch of [{ delivery: { kind: "external" } }, { delivery: { kind: "channel" } }, { lastChannel: "signal" },
          { origin: { provider: "telegram" } }, { participantCount: 2 }, { publicRead: true },
          { archivedAt: Date.now() }, { chatType: "group" }, { sessionId: randomUUID() }]) {
        p.chats[key] = { ...entry, ...patch };
        assert.equal((await p.request("people/speaking", note)).statusCode, 404);
        assert.equal(await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, turn), undefined);
        assert.equal(p.factory(turn), null);
      }
      await assert.rejects(tool.execute(randomUUID(), {}));
      if (mainKey) {
        p.chats["agent:" + agentId + ":main"] = entry;
        assert.equal((await p.request("people/speaking", note)).statusCode, 404);
      }
    }
  }
});

test("channel DMs that could enter Main Chat preclude private tools", real, async t => {
  const channels = { telegram: { enabled: true } };
  for (const dmScope of [undefined, "per-channel-peer"]) {
    const { plugin: p } = await launch(t, false, false, undefined, undefined, { dmScope }, channels);
    const id = randomUUID();
    p.chats["agent:main:main"] = { ...p.entry, sessionId: id };
    const response = await p.request("people/speaking", { agentId: "default", sessionId: id,
      name: "Sam", personId: randomUUID() });
    assert.equal(response.statusCode, dmScope ? 200 : 404);
  }
});

test("global scope never offers an individual Main Chat", real, async t => {
  const { plugin: p } = await launch(t, false, false, undefined, undefined, { scope: "global" });
  const id = randomUUID();
  p.chats["agent:main:main"] = { ...p.entry, sessionId: id };
  assert.equal((await p.request("people/speaking", { agentId: "default", sessionId: id,
    name: "Sam", personId: randomUUID() })).statusCode, 404);
});

test("turns and HTTP requests require the same current operator chat", real, async t => {
  const { plugin: p } = await launch(t);
  const agent = { agentId: "default" };
  const speaking = { ...agent, sessionId, name: "Sam", personId: randomUUID() };
  const board = p.factory(ctx).find(tool => tool.name === "bighelp_board");
  for (const patch of [{ jobId: randomUUID() }, { memoryFlush: {} }, { requesterProfile: { id: "other" } },
      { inputProvenance: { kind: "inter_session" } }, { messageChannel: "external" },
      { memoryAudience: { kind: "conversation", agentId, sessionKey, sessionId: randomUUID() } }]) {
    assert.equal(p.factory({ ...ctx, ...patch }), null);
  }
  const entry = p.entry;
  for (const patch of [{ sessionId: randomUUID() }, { archivedAt: Date.now() }, { incognito: true },
      { spawnedBy: "agent:main:main" }, { createdActor: { ...entry.createdActor, id: "other" } },
      { participantCount: 2 }, { participants: [{ identity: { type: "profile", id: "other" } }] },
      { owner: { actor: { type: "human", id: "other" } } }, { chatType: "group" }]) {
    p.entry = { ...entry, ...patch };
    await assert.rejects(board.execute(randomUUID(), { action: "idea", title: "No", body: "No." }));
    assert.equal(await p.hooks.before_prompt_build({ currentUserMessage: "No" }, ctx), undefined);
    assert.equal((await p.request("people/speaking", speaking)).statusCode, 404);
  }
  p.entry = entry;
  assert.deepEqual((await p.post("board/list", agent)).items, []);
  const notice = "/api/plugins/loopdy/notifications/enrollments/" + randomUUID() + "/sessions";
  const body = { version: 1, profile: "default", sessionId, enabled: true };
  const mismatch = await p.request(notice + "?profile=other", body, {}, "PUT");
  assert.equal(mismatch.body.error.code, "session_not_found");
  await p.post("people/speaking", speaking);
});

test("two Gateway state directories sharing a companion checkout stay separate", real, async t => {
  const { plugin: first } = await launch(t);
  const { plugin: second } = await launch(t);
  await first.tool("bighelp_board", { action: "idea", title: "First", body: "Only here." });
  const agent = { agentId: "default" };
  assert.equal((await first.post("board/list", agent)).items[0].title, "First");
  assert.deepEqual((await second.post("board/list", agent)).items, []);
});

test("companion HTTP, lifecycle observers and tool contracts", real, async t => {
  const { plugin: p, workspace } = await launch(t);
  const agent = { agentId: "default" };
  assert.deepEqual(p.factory(ctx).map(t => t.name).sort(), [...p.options.names].sort());
  for (const patch of [{ agentId: "other" }, { sandboxed: true }, { sessionKey: "agent:main:main" }]) {
    assert.equal(p.factory({ ...ctx, ...patch }), null);
  }
  assert.equal((await p.request("openclaw/git", {})).statusCode, 403);
  assert.equal((await p.request("./openclaw/git", {})).statusCode, 404);
  assert.equal((await p.request("host/restart", { confirm: true })).statusCode, 404);
  assert.equal((await p.request("board/list", agent, { "if-match": ["wrong"] })).statusCode, 412);
  assert.equal((await p.request("board/list", agent, { "if-match": ["a", "b"] })).statusCode, 400);
  assert.equal((await p.request("board/list", { agentId: "missing" })).statusCode, 404);
  const personId = randomUUID();
  await p.post("people/speaking", { ...agent, sessionId, name: "Sam", personId });
  const { prependContext } = await p.hooks.before_prompt_build({ currentUserMessage: "Test" }, ctx);
  assert.match(prependContext, /Sam/);
  // What the tools are for is said only to a run that can call them (promptGuidance).
  assert.doesNotMatch(prependContext, /display_markdown|card/);
  // A big file reaches the chat as an @file: line (the app's uploads): the bot is told what that is.
  assert.match(prependContext, /@file: in a message names a file the person sent/);
  const idea = await p.tool("bighelp_board", { action: "idea", title: "Title", body: "An idea." });
  const { items } = await p.post("board/list", agent);
  assert.equal(items[0].id, idea.id);
  await p.post("board/accept", { ...agent, itemId: idea.id });
  assert.deepEqual((await p.post("board/list", { agentId: "other" })).items, []);
  assert.deepEqual((await p.post("cards/templates/list", agent)).templates, []);
  assert.deepEqual((await p.post("my-templates/list", {})).templates, []);
  await p.hooks.before_tool_call({ toolName: "read" }, ctx);
  await p.hooks.after_tool_call({ toolName: "read" }, ctx);
  await p.hooks.agent_end({ success: true, messages: [{ role: "assistant", content: "Done." }] }, ctx);
  p.settled(ctx.runId, { terminalReply: { disposition: "visible", text: "Done." } });
  await eventually(async () => assert.equal((await p.post("board/activity", agent)).activity[0].summary, "Done."));
  const notifications = "/api/plugins/loopdy/notifications/capabilities?profile=";
  const main = await p.post(notifications + "default");
  assert.equal(main.producerCapabilities.sessionCompletion, true);
  assert.notEqual(main.hostKeyId, (await p.post(notifications + "other")).hostKeyId);
  assert.equal((await p.request(notifications + "unknown")).statusCode, 404);
  await writeFile(join(workspace, "SOUL.md"), "Test identity");
  assert.equal((await p.post("board/identity", agent)).soul.text, "Test identity");
  assert.equal((await p.request("core-files/write", {})).statusCode, 404);
  const state = { person: personId, device: randomUUID(), keys: {
    "today.layout": { value: ["goals"], revision: 1, baseRevision: 0 },
  } };
  await p.post("app-state/write", state);
  assert.match(JSON.stringify(await p.post("app-state/read", { person: personId })), /goals/);

  const content = Buffer.from("notes");
  const sha256 = createHash("sha256").update(content).digest("hex");
  const { uploadId } = await p.post("uploads/start", { ...agent,
    fileName: "notes.txt", mimeType: "text/plain", byteCount: content.length, sha256 });
  await p.post("uploads/chunk", content, { "content-type": ["application/octet-stream"],
    "x-loopdy-upload-id": [uploadId], "x-loopdy-upload-offset": ["0"], "x-loopdy-chunk-sha256": [sha256] });
  const file = await p.post("uploads/finish", { uploadId });
  assert.equal(file.inWorkspace, true);
  assert.equal((await p.post("workspace-files/read", { path: file.path })).size, content.length);
  const text = "MEDIA:" + file.path;
  const resolve = { ...agent, storedId: sessionId, items: [{ itemId: "a", text }] };
  assert.deepEqual((await p.post("attachments/resolve", resolve)).items[0].attachments, []);
  p.history = [{ role: "assistant", text }];
  const attachmentId = (await p.post("attachments/resolve", resolve)).items[0].attachments[0].id;
  const fetch = { ...agent, attachmentId, offset: 0 };
  assert.equal((await p.post("attachments/fetch", fetch)).data, content.toString("base64"));
  assert.equal((await p.request("attachments/fetch", { ...fetch, agentId: "other" })).statusCode, 404);
  p.history = [];
  assert.deepEqual((await p.post("attachments/resolve", resolve)).items[0].attachments, []);
  const post = await p.tool("bighelp_board", { action: "post", title: "Document", body: "Notes", files: [file.path] });
  const { attachment } = await p.post("attachments/board", { ...agent, itemId: post.id, index: 0 });
  assert.equal(attachment.fileName, "notes.txt");
  const path = join(workspace, "link");
  await symlink(file.path, path);
  assert.notEqual((await p.request("workspace-files/read", { path })).statusCode, 200);
  await writeFile(join(workspace, ".env"), "blocked");
  assert.equal((await p.request("workspace-files/read", { path: join(workspace, ".env") })).statusCode, 403);
});

test("phone calls retain owner, session, tool and replay fences across the pipes", real, async t => {
  const { plugin: p } = await launch(t, false);
  const channelId = randomUUID();
  const fields = { channelId, agentId: "default", sessionId, deviceId: randomUUID(),
    hostId: "local-host", authorizationEpoch: 1, enabled: ["reminders"] };
  assert.equal((await p.request("device-tools/connect", { ...fields, sessionId: randomUUID() })).statusCode, 404);
  assert.equal((await p.post("device-tools/connect", fields)).connected, true);
  const pending = p.tool("iphone_reminders", { operation: "list", sessionId: "forged" });
  let request;
  for (let i = 0; i < 24 && !request; ++i) {
    const poll = await p.post("device-tools/poll", { channelId, after: 0 });
    request = poll.requests[0]?.request;
    if (!request) await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.equal(request.sessionId, sessionId);
  assert.equal(request.turnId, ctx.runId);
  const result = { version: 1, type: "device.tool.result", status: "completed", payload: { items: [] } };
  for (const key of ["requestId", "deviceId", "hostId", "authorizationEpoch", "sessionId",
    "agentId", "turnId", "operation", "sentAt"]) result[key] = request[key];
  const forged = await p.request("device-tools/result", { channelId, result: { ...result, turnId: "other" } });
  assert.notEqual(forged.statusCode, 200);
  assert.equal((await p.post("device-tools/result", { channelId, result })).accepted, true);
  assert.deepEqual((await pending).payload.items, []);
  assert.notEqual((await p.request("device-tools/result", { channelId, result })).statusCode, 200);
  const controller = new AbortController();
  const tool = p.factory(ctx).find(tool => tool.name === "iphone_reminders");
  const waiting = tool.execute(randomUUID(), { operation: "list" }, controller.signal);
  let next;
  for (let i = 0; i < 24 && !next; ++i) {
    const poll = await p.post("device-tools/poll", { channelId, after: 1 });
    next = poll.requests[0]?.request;
    if (!next) await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.ok(next);
  controller.abort();
  await assert.rejects(waiting);
  const late = { ...result, requestId: next.requestId, sentAt: next.sentAt };
  assert.notEqual((await p.request("device-tools/result", { channelId, result: late })).statusCode, 200);
  assert.equal((await p.post("device-tools/close", { channelId })).closed, true);
});

test("card callbacks bind the owner and allow one consumption", real, async t => {
  const { plugin: p } = await launch(t, false);
  const form = await p.tool("bighelp_render_form", {
    schema: "bighelp.generative_ui", version: 2, component: "form", title: "Trip",
    data: { description: "Travel plans", submit_label: "Send",
      fields: [{ id: "destination", kind: "text", label: "Destination", required: true }] },
  });
  assert.match(form.display_markdown, /destination/);
  const { request_id, owner } = JSON.parse(form.display_markdown.slice("```loopdy-card\n".length, -4)).action;
  assert.deepEqual(owner, { profile: "default", session_id: sessionId });
  const base = "/api/plugins/loopdy/generative-ui/v2/forms/" + request_id;
  const submission = {
    schema: "loopdy.generative_ui.action_request", version: 2, kind: "submit_form",
    idempotency_key: randomUUID(), owner, submitted_at: new Date().toISOString(), values: { destination: "Paris" },
  };
  const invalid = { ...submission, owner: { ...owner, session_id: randomUUID() } };
  assert.equal((await p.post(base + "/submit", invalid)).code, "owner_mismatch");
  assert.equal((await p.post(base + "/submit", submission)).code, "accepted");
  assert.equal((await p.post(base + "/status?profile=default&session_id=" + sessionId)).state, "success");
  const consume = () => p.tool("bighelp_await_form_response", { request_id });
  assert.deepEqual((await consume()).values, submission.values);
  assert.equal((await consume()).code, "already_consumed");
});

// A static card with `count` text rows, as bighelp_render_card takes it.
function textCard(count, chars) {
  const elements = { card: { type: "card", props: { title: "Rows" }, children: [] } };
  for (let i = 0; i < count; ++i) {
    if (i % 18 === 0) {
      elements["stack" + i / 18] = { type: "vstack", props: {}, children: [] };
      elements.card.children.push("stack" + i / 18);
    }
    elements["t" + i] = { type: "text", props: { value: { literal: ("row " + i + " \"ok\" ").repeat(chars).slice(0, chars) } }, children: [] };
    elements["stack" + Math.floor(i / 18)].children.push("t" + i);
  }
  return { schema: "bighelp.card", version: 1, title: "Rows", spoken_summary: "Rows.", data_sources: [], root: "card", elements };
}

test("a refused card says what to fix, and never reads as the plugin being down", real, async t => {
  const { plugin: p } = await launch(t, false);
  // Schema-valid for the tool (schema, version and component are const, not required), refused by the renderer.
  const missing = await p.tool("bighelp_render_summary", { title: "T", body: "B" });
  assert.match(missing.error, /^Tool execution failed: ValueError: unsupported generative UI version/);
  const root = await p.tool("bighelp_render_card", { ...textCard(1, 10), root: "zz" });
  assert.match(root.error, /BighelpCardError: Root element is not defined/);
  const place = { ...textCard(1, 10) };
  place.elements.t0 = { type: "place", props: { name: "Cafe", latitude: 1, longitude: 2 }, children: [] };
  assert.match((await p.tool("bighelp_render_card", place)).error, /can't show place components\. Rebuild the card/);
  const template = await p.tool("bighelp_get_card_template", { template_id: "missing" });
  assert.match(template.error, /Bighelp card template was not found/);
  assert.doesNotMatch(JSON.stringify([missing, root, template]), /unavailable/);
  assert.equal((await p.request("context")).statusCode, 200);
});

test("a card comes back once, and one the chat's model can't read whole is refused", real, async t => {
  const { plugin: p } = await launch(t, false);
  const tool = p.factory(ctx).find(tool => tool.name === "bighelp_render_card");
  const render = async card => (await tool.execute(randomUUID(), card)).content[0].text;
  const small = textCard(2, 200);
  const text = await render(small);
  const result = JSON.parse(text);
  assert.equal(result.card, undefined);
  assert.deepEqual(Object.keys(result).slice(0, 1), ["instruction"]);
  const fence = /^```loopdy-card\n(.*)\n```$/s.exec(result.display_markdown);
  assert.equal(JSON.parse(fence[1]).elements.t1.props.value.literal, small.elements.t1.props.value.literal);
  assert.ok(text.length < JSON.stringify(small).length * 1.3 + 600, String(text.length));
  // OpenClaw 2026.12.22 gave a 120,000-token model 32,000 characters of a tool result and cut the middle.
  const big = textCard(15, 1900);
  await p.hooks.before_prompt_build({ prompt: "Show the rows", messages: [] }, { ...ctx, contextTokenBudget: 120000 });
  const refused = JSON.parse(await render(big));
  assert.match(refused.error, /too large .* 32,000 characters/);
  await p.hooks.before_prompt_build({ prompt: "Show the rows", messages: [] }, { ...ctx, contextTokenBudget: 200000 });
  assert.match(JSON.parse(await render(big)).display_markdown, /^```loopdy-card\n/);
  await p.hooks.before_prompt_build({ prompt: "Show the rows", messages: [] }, { ...ctx, contextTokenBudget: 32000 });
  assert.match(JSON.parse(await render(textCard(5, 1900))).display_markdown, /^```loopdy-card\n/);
  assert.match(JSON.parse(await render(textCard(9, 1900))).error, /16,000 characters/);
  // A scheduled task's own run has a model too, and the simple cards.
  const { context, jobId } = cronRun();
  const metrics = Object.fromEntries(Array.from({ length: 20 }, (_, i) => [("Row " + i + " ").padEnd(280, "x"), "y".repeat(490)]));
  const rows = async () => (await p.factory(context).find(tool => tool.name === "bighelp_render_metrics").execute(randomUUID(),
    { version: 1, component: "metrics", title: "Rows", metrics })).content[0].text;
  await p.hooks.before_prompt_build({ prompt: "Show the rows", messages: [] }, { ...context, jobId, contextTokenBudget: 40000 });
  assert.match(JSON.parse(await rows()).error, /16,000 characters/);
  await p.hooks.before_prompt_build({ prompt: "Show the rows", messages: [] }, { ...context, jobId, contextTokenBudget: 200000 });
  assert.match(JSON.parse(await rows()).display_markdown, /^```loopdy-card\n/);
});

test("products to compare ride on an app's card for an app that draws them", real, async t => {
  const { plugin: p } = await launch(t, false);
  if (!Object.hasOwn(p.factory(ctx).find(tool => tool.name === "bighelp_show_app").parameters.properties, "products")) {
    return t.skip("companion does not support product rows");
  }
  const products = [
    { title: "Canvas bag", url: "https://shop.example/products/canvas", price: "£39", previous_price: "£45" },
    { title: "Folding bag", url: "https://store.example/products/folding" },
  ];
  const note = renders => p.post("people/speaking", { agentId: "default", sessionId, name: "Sam", personId: randomUUID(), renders });
  const app = async () => {
    const result = await p.tool("bighelp_show_app", { title: "Bags", description: "Two bags compared.", html: "<p>Bags</p>", products });
    assert.equal(result.error, undefined, JSON.stringify(result));
    return JSON.parse(/^```loopdy-card\n(.*)\n```$/s.exec(result.display_markdown)[1]).elements.app;
  };
  // An app from before the rows declares only the page, and gets the page's card as it was.
  await note(["html_app"]);
  assert.equal((await app()).products, undefined);
  await note(["html_app", "html_app_products"]);
  const element = await app();
  assert.deepEqual(element.products, products);
  assert.deepEqual(Object.keys(element.props).sort(), ["app_id", "description", "live", "sends_answers"]);
  // A note may list more than eight names now. The browser result tool isn't offered: this worker saves no pages.
  await note(["contact", "place", "music", "contact_draft", "event_draft", "html_app", "space_draft", "html_app_products", "browser_result"]);
  assert.equal(p.factory(ctx).some(tool => tool.name === "bighelp_show_browser_result"), false);
});

test("tools are listed only in a chat where they will run", real, async t => {
  const { plugin: p } = await launch(t, false);
  // A chat made in the Control UI has a dashboard key too. Listed there, every call was refused.
  const plain = { ...ctx, sessionKey: "agent:main:dashboard:" + randomUUID(), sessionId: randomUUID() };
  p.chats[plain.sessionKey] = { ...p.entry, sessionId: plain.sessionId };
  assert.equal(p.factory(plain), null);
  assert.equal(await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, plain), undefined);
  assert.equal(p.factory(plain), null);
  // A fork the Gateway made of a Bighelp chat carries its source.
  const fork = { ...ctx, sessionKey: "agent:main:dashboard:" + randomUUID(), sessionId: randomUUID() };
  p.chats[fork.sessionKey] = { ...p.entry, sessionId: fork.sessionId,
    forkSource: { sessionKey, sessionId, entryId: "a1b2c3d4" } };
  assert.equal(p.factory(fork), null);
  // The app's note before the first message is what checks it.
  await p.post("people/speaking", { agentId: "default", sessionId: fork.sessionId, name: "Sam", personId: randomUUID() });
  assert.equal(p.factory(fork).length, p.options.names.length);
  assert.match(JSON.stringify(await p.tool("bighelp_people", {}, fork)), /Sam/);
  // A fork that stops being one loses them at the next check.
  p.chats[fork.sessionKey] = { ...p.chats[fork.sessionKey], forkSource: undefined };
  assert.equal(await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, fork), undefined);
  assert.equal(p.factory(fork), null);
});

test("the context says whether the Gateway lets the bot have the tools", real, async t => {
  // The README's openclaw.json without its "tools" block: every route works and no bot has a tool.
  const { plugin: p } = await launch(t, false, false, {});
  assert.deepEqual(p.log, ["main", "other"].map(agent => "Bighelp tools are off for agent " + agent +
    ": the Gateway's tool lists don't name them. Add \"bighelp\" to tools.alsoAllow (or to that agent's " +
    "tools.allow) in openclaw.json."));
  const context = (await p.request("context")).body;
  assert.equal(context.unavailable["bighelp-openclaw-tools-v1"], "tools_not_allowed");
  assert.ok(context.features.includes("bighelp-openclaw-cards-v1"));
  // OpenClaw 2026.12.22 listed a run's tools in agent_end's context: proof the lists allow them after all.
  p.log = [];
  await p.hooks.agent_end({ success: true, messages: [], runId: ctx.runId }, { ...ctx, toolNames: ["read", ...p.options.names] });
  const after = await eventually(async () => {
    const answer = await p.request("context");
    assert.ok(answer.body.features.includes("bighelp-openclaw-tools-v1"));
    return answer;
  });
  assert.equal(after.body.unavailable, undefined);
  assert.notEqual(after.headers.etag, p.context);
  assert.deepEqual(p.log, []);
});

test("the Gateway's tool lists decide which agents can have the tools", () => {
  const names = ["bighelp_board", "iphone_location"];
  const allowed = (tools, agent) => toolsAllowed({ tools, agents: { entries: { main: { tools: agent } } } }, "main", names);
  assert.equal(allowed(undefined), false);
  assert.equal(allowed({ alsoAllow: [] }), false);
  assert.equal(allowed({ alsoAllow: ["bighelp"] }), true);
  assert.equal(allowed({ allow: ["read", "group:plugins"] }), true);
  assert.equal(allowed({ alsoAllow: ["bighelp_*"] }), true);
  assert.equal(allowed({ alsoAllow: ["BigHelp_Board"] }), true);
  assert.equal(allowed({ profile: "full" }), true);
  assert.equal(allowed({ profile: "coding" }), false);
  assert.equal(allowed({ alsoAllow: ["bighelp"], deny: ["bighelp"] }), false);
  assert.equal(allowed({ alsoAllow: ["bighelp"], deny: ["iphone_location"] }), true);
  assert.equal(allowed({ alsoAllow: ["bighelp"] }, { allow: ["read"] }), false);
  assert.equal(allowed({ alsoAllow: ["bighelp"] }, { deny: ["group:plugins"] }), false);
  assert.equal(allowed(undefined, { alsoAllow: ["bighelp"] }), true);
});

test("the bot is told what the tools are for, in OpenClaw's own terms", real, async t => {
  const { plugin: p } = await launch(t, false);
  const names = new Set(p.options.names);
  // Each registration's guidance names only tools that registration gives, so a run is told
  // about exactly the tools it has: a scheduled task gets the first registration's alone.
  const [anywhere, inChat] = p.registrations.map(({ options }) => options);
  assert.deepEqual([anywhere.promptGuidance, inChat.promptGuidance], [brief, chatBrief]);
  assert.deepEqual(anywhere.names, p.options.names.filter(name => unattendedTools.includes(name)));
  assert.equal(anywhere.names.length, unattendedTools.length);
  assert.equal(names.size, anywhere.names.length + inChat.names.length);
  for (const [name] of brief.matchAll(/\b(?:bighelp|iphone)_[a-z_]+\b/g)) {
    assert.ok(anywhere.names.includes(name) || name === "bighelp_render_", name);
  }
  for (const [name] of chatBrief.matchAll(/\b(?:bighelp|iphone)_[a-z_]+\b/g)) assert.ok(names.has(name), name);
  assert.match(brief, /dispatch_action with the name in id and the parameters in args/);
  assert.doesNotMatch(brief + chatBrief, /Hermes|tool_call|cron|skill_view/);
  assert.doesNotMatch(brief, /iphone_[a-z]|form|You're talking/);
  const tools = p.factory(ctx);
  for (const tool of tools) assert.doesNotMatch(JSON.stringify(tool), /Hermes|tool_call|skill\b/, tool.name);
  assert.equal(tools.find(tool => tool.name === "bighelp_board").parameters.properties.images.description, "https URLs of pictures.");
  // The tools a bot uses most keep their schemas loaded. OpenClaw loads them in contracts order
  // while they fit a 13,000-byte share.
  const manifest = JSON.parse(await readFile(new URL("../openclaw.plugin.json", import.meta.url)));
  const loaded = manifest.contracts.tools.filter(name => manifest.toolMetadata[name].loading === "always");
  assert.deepEqual(loaded, manifest.contracts.tools.slice(0, loaded.length));
  const size = loaded.reduce((sum, name) => sum + JSON.stringify(
    (({ name, description, parameters }) => ({ name, description, parameters }))(tools.find(tool => tool.name === name))).length, 0);
  assert.ok(loaded.length >= 7 && size < 10000, String(size));
  // Every example in the skill is a call the tools take.
  const skill = await readFile(new URL("../skills/bighelp/SKILL.md", import.meta.url), "utf8");
  assert.deepEqual(manifest.skills, ["skills"]);
  const examples = [...skill.matchAll(/^`((?:bighelp|iphone)_[a-z_]+)`\n\n```json\n(.*?)\n```/gms)];
  assert.ok(examples.length >= 8);
  for (const [, name, body] of examples) {
    assert.equal((await p.tool(name, JSON.parse(body))).error, undefined, name);
  }
  for (const [name] of skill.matchAll(/\b(?:bighelp|iphone)_[a-z_]+\b/g)) assert.ok(names.has(name), name);
});

test("a turn's request is its own message, and a stopped turn is told as stopped", real, async t => {
  const { python, arrived } = await tee(t);
  const { plugin: p } = await launch(t, false, false, undefined, python);
  // OpenClaw 2026.12.22 gives before_prompt_build the prompt and the turns before it, and no currentUserMessage.
  const history = [{ role: "user", content: "First question" }, { role: "assistant", content: "First answer" }];
  await p.hooks.before_prompt_build({ prompt: "Second question", messages: history }, ctx);
  await p.hooks.after_tool_call({ toolName: "read", toolCallId: "call1" }, ctx);
  await p.hooks.agent_end({ success: true, messages: [...history, { role: "assistant", content: "Second answer" }], runId: ctx.runId }, ctx);
  p.settled(ctx.runId, { terminalReply: { disposition: "visible", text: "Second answer" } });
  await eventually(async () => {
    const [row] = (await p.post("board/activity", { agentId: "default" })).activity;
    assert.deepEqual([row.request, row.summary], ["Second question", "Second answer"]);
  });
  // chat.abort: run_stopped comes first, with no session ID, then the run's own end, read-only and
  // failed. The lifecycle says "end" at once and settles later.
  const stopped = { ...ctx, runId: randomUUID() };
  await p.hooks.before_prompt_build({ prompt: "A long job", messages: history }, stopped);
  p.hooks.run_stopped({ source: "client", sessions: [{ agentId, sessionKey }], runIds: [stopped.runId] }, { agentId, sessionKey });
  p.agentEvent({ stream: "lifecycle", runId: stopped.runId, sessionKey, data: { phase: "end", status: "cancelled", aborted: true, stopReason: "rpc" } });
  await p.hooks.agent_end({ success: false, messages: history, runId: stopped.runId }, { ...stopped, readOnly: true });
  p.settled(stopped.runId, { phase: "error", error: "agent run aborted | OPENCLAW_DIRECT_ABORT", aborted: true, stopReason: "stop" });
  // A request the provider refused: OpenClaw 2026.12.22 named the error in the run's lifecycle
  // ("finishing"), then called agent_end as a success with no reply.
  const failed = { ...ctx, runId: randomUUID() };
  const refusal = "LLM request rejected: The made\\-up provider refused this request\\.";
  await p.hooks.before_prompt_build({ prompt: "Another job", messages: history }, failed);
  p.agentEvent({ stream: "lifecycle", runId: failed.runId, sessionKey, data: { phase: "finishing", error: refusal, aborted: false, livenessState: "blocked" } });
  await p.hooks.agent_end({ success: true, messages: history, runId: failed.runId }, failed);
  p.settled(failed.runId, { phase: "error", livenessState: "blocked", error: refusal, errorNotice: refusal });
  const told = (await arrived(7)).filter(message => message.runId !== ctx.runId);
  assert.deepEqual(told.map(({ name, runId, text }) => [name, runId, text]), [
    ["start", stopped.runId, "A long job"], ["cancel", stopped.runId, undefined],
    ["start", failed.runId, "Another job"], ["error", failed.runId, refusal],
  ]);
});

test("a turn that is tried again, or cut by a newer message, is told once, as it ended", real, async t => {
  const worker = await tee(t);
  const { plugin: p } = await launch(t, false, false, undefined, worker.python);
  // One attempt, as OpenClaw 2026.12.22 ran it: the prompt is built, the provider refuses, and
  // agent_end calls it a success whose last message is an empty one of the assistant's.
  const attempt = async (run, refusal, reply = "") => {
    assert.match((await p.hooks.before_prompt_build({ prompt: "Plan the week", messages: [] }, run)).prependContext, /Bighelp/);
    p.agentEvent({ stream: "lifecycle", runId: run.runId, sessionKey, data: refusal ?
      { phase: "finishing", error: refusal, aborted: false, livenessState: "blocked" } :
      { phase: "finishing", stopReason: "stop", aborted: false, livenessState: "working" } });
    await p.hooks.agent_end({ success: true, runId: run.runId, messages: [{ role: "user", content: "Plan the week" },
      { role: "assistant", content: reply ? [{ type: "text", text: reply }] : [] }] }, run);
  };
  const trouble = "The AI service is having trouble. Please try again in a moment.";
  const again = { ...ctx, runId: randomUUID() };
  await attempt(again, trouble);
  await attempt(again, trouble);
  await attempt(again, undefined, "Here is your week.");
  p.settled(again.runId, { terminalReply: { disposition: "visible", text: "Here is your week." } });
  // Every model refused. The alert has OpenClaw's notice for the person, never its list of providers.
  const lost = { ...ctx, runId: randomUUID() };
  await attempt(lost, trouble);
  await attempt(lost, "Couldn't sign in to the AI service.");
  p.settled(lost.runId, { phase: "error", livenessState: "blocked", errorNotice: trouble,
    error: "All models failed (2): one/a: 500 (server_error) | two/b: 401 (auth)." });
  // Send with the redirect choice (queueMode interrupt): no run_stopped, a read-only agent_end, then this.
  const cut = { ...ctx, runId: randomUUID() };
  await p.hooks.before_prompt_build({ prompt: "Count to a million", messages: [] }, cut);
  await p.hooks.agent_end({ success: false, messages: [], runId: cut.runId }, { ...cut, readOnly: true });
  p.settled(cut.runId, { phase: "error", error: "agent run aborted", aborted: true, stopReason: "aborted" });
  // A turn that ran out of time failed. Nobody stopped it.
  const late = { ...ctx, runId: randomUUID() };
  const limit = "Request timed out before a response was generated: the run reached its 6s limit.";
  await p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, late);
  await p.hooks.agent_end({ success: false, messages: [{ role: "assistant", content: [] }], runId: late.runId }, late);
  p.settled(late.runId, { phase: "error", error: limit, timeoutPhase: "provider", providerStarted: true, aborted: false, livenessState: "paused" });
  // The Gateway restarted in the middle of a turn and goes on by itself. Only the prompt's hook is told so.
  const resumed = { ...ctx, runId: randomUUID() };
  assert.equal(await p.hooks.before_prompt_build({ prompt: "Note: The previous agent run was interrupted.", messages: [] },
    { ...resumed, trigger: "event", inputProvenance: { kind: "internal_system", sourceTool: "restart", runId: randomUUID() } }), undefined);
  await p.hooks.agent_end({ success: true, messages: [{ role: "assistant", content: "I'm back." }], runId: resumed.runId }, { ...resumed, trigger: "event" });
  p.settled(resumed.runId, { terminalReply: { disposition: "visible", text: "I'm back." } });
  await worker.arrived(9);
  await p.request("context");
  assert.deepEqual((await worker.events()).map(({ name, runId, text }) => [name, runId, text]), [
    ["start", again.runId, "Plan the week"], ["end", again.runId, "Here is your week."],
    ["start", lost.runId, "Plan the week"], ["error", lost.runId, trouble],
    ["start", cut.runId, "Count to a million"], ["cancel", cut.runId, undefined],
    ["start", late.runId, "Hello"], ["error", late.runId, limit],
    ["end", resumed.runId, "I'm back."],
  ]);
});

// OpenClaw doesn't wait for agent_end. After a nested tool call (Tool Search's dispatch_action) the
// run settled up to 2.8 seconds before it on a real Gateway.
test("a reply is told when the run settles before its last agent_end", real, async t => {
  const worker = await tee(t);
  const { plugin: p } = await launch(t, false, false, undefined, worker.python);
  const said = text => [{ role: "user", content: "Plan the week" }, { role: "assistant", content: text ? [{ type: "text", text }] : [] }];
  // A background command ended and the Gateway went on by itself: only the prompt's hook is told so.
  const woken = { ...ctx, runId: randomUUID() };
  await p.hooks.before_prompt_build({ prompt: "[OpenClaw exec completion]", messages: [] },
    { ...woken, trigger: "event", inputProvenance: { kind: "internal_system", sourceTool: "exec", runId: randomUUID() } });
  p.settled(woken.runId, { terminalReply: { disposition: "visible", text: "The build is done." } });
  await p.hooks.agent_end({ success: true, messages: said("The build is done."), runId: woken.runId }, { ...woken, trigger: "event" });
  // The same, stopped by the person: nobody was told it began, so nobody is told it was stopped.
  const halted = { ...ctx, runId: randomUUID() };
  p.settled(halted.runId, { phase: "error", error: "agent run aborted", aborted: true, stopReason: "aborted" });
  await p.hooks.agent_end({ success: false, messages: [], runId: halted.runId }, { ...halted, readOnly: true });
  // Refused once, then answered. An attempt before it had left a few words.
  for (const [first, reply] of [["", "Here is your week."], ["Let me", "Here is your month."]]) {
    const again = { ...ctx, runId: randomUUID() };
    await p.hooks.before_prompt_build({ prompt: "Plan the week", messages: [] }, again);
    await p.hooks.agent_end({ success: true, messages: said(first), runId: again.runId }, again);
    await p.hooks.before_prompt_build({ prompt: "Plan the week", messages: [] }, again);
    p.settled(again.runId, { terminalReply: { disposition: "visible", text: reply } });
    await p.hooks.agent_end({ success: true, messages: said(reply), runId: again.runId }, again);
  }
  // A bot that chose to say nothing alerts nobody with the words for that.
  const quiet = { ...ctx, runId: randomUUID() };
  await p.hooks.before_prompt_build({ prompt: "Plan the week", messages: [] }, quiet);
  await p.hooks.agent_end({ success: true, messages: said(""), runId: quiet.runId }, quiet);
  p.settled(quiet.runId, { terminalReply: { disposition: "silent", text: "NO_REPLY" } });
  await worker.arrived(7);
  await p.request("context");
  assert.deepEqual((await worker.events()).map(({ name, text }) => [name, text]), [
    ["end", "The build is done."],
    ["start", "Plan the week"], ["end", "Here is your week."], ["start", "Plan the week"], ["end", "Here is your month."],
    ["start", "Plan the week"], ["end", ""],
  ]);
});

// What OpenClaw 2026.12.22 gave the tool factory and the hooks for a scheduled task's run.
function cronRun() {
  const jobId = randomUUID();
  const run = randomUUID();
  const key = "agent:main:cron:" + jobId + ":run:" + run;
  return { jobId, key, run, context: { agentId, sessionKey: key, sessionId: run, runId: randomUUID(), sandboxed: false,
    conversationReadOrigin: "delegated", inputProvenance: { kind: "internal_system", sourceTool: "cron",
      sourcePromptPrefix: "[cron:" + jobId + " evening news]", jobId, runId: run, sourceSessionKey: key } } };
}

test("a scheduled task can post to the Feed, alert the phone and draw a card, and nothing else", real, async t => {
  const { plugin: p } = await launch(t, false);
  const { context, jobId, key, run } = cronRun();
  assert.deepEqual(p.factory(context).map(tool => tool.name).sort(), [...unattendedTools].sort());
  const post = await p.tool("bighelp_board", { action: "post", title: "Evening news", body: "Three things happened." }, context);
  assert.equal(post.error, undefined, JSON.stringify(post));
  assert.equal((await p.post("board/list", { agentId: "default" })).items[0].title, "Evening news");
  const card = await p.tool("bighelp_render_summary", { version: 1, component: "summary", title: "News", body: "Quiet." }, context);
  assert.match(card.display_markdown, /^```loopdy-card\n/);
  // No phone has alerts on in this test: the tool ran and says so.
  assert.deepEqual(await p.tool("bighelp_send_notification", { title: "News", message: "The evening news is in your Feed." }, context),
    { sent: 0, reason: "No phone has notifications on for this agent." });
  // The result can go to a messaging channel too. The Gateway then names that channel in the run's
  // context: it's where the result goes, and the scheduler is still the one who asked.
  const announced = { ...context, messageChannel: "telegram", deliveryContext: { channel: "telegram", to: "777001" } };
  assert.deepEqual(p.factory(announced).map(tool => tool.name).sort(), [...unattendedTools].sort());
  assert.equal((await p.tool("bighelp_board", { action: "post", title: "Late news", body: "One more." }, announced)).error, undefined);
  // Someone who isn't the owner can have a task as well. OpenClaw 2026.12.22 said so for a task made
  // from Telegram by a person who is no longer in commands.ownerAllowFrom.
  assert.equal(p.factory({ ...announced, senderIsOwner: false }), null);
  // The same person, or the owner, writing to the bot in Telegram.
  for (const senderIsOwner of [false, true]) {
    assert.equal(p.factory({ ...ctx, sessionKey: "agent:main:main", messageChannel: "telegram", requesterSenderId: "777001", senderIsOwner,
      conversationReadOrigin: "delegated", inputProvenance: { kind: "external_user" } }), null);
  }
  // Only the Gateway's own scheduler makes such a run. A session key proves nothing by itself.
  const from = context.inputProvenance;
  for (const patch of [{ inputProvenance: undefined }, { inputProvenance: { ...from, kind: "external_user" } },
      { inputProvenance: { ...from, sourceTool: "sessions_send" } }, { inputProvenance: { ...from, jobId: randomUUID() } },
      { sessionId: randomUUID() }, { sandboxed: true }, { readOnly: true }, { senderIsOwner: false },
      { requesterProfile: { id: "gateway-owner" } }, { agentId: "unknown" },
      { sessionKey: "agent:main:cron:" + jobId + ":run:" + run + ":extra" }]) {
    assert.equal(p.factory({ ...context, ...patch }), null, JSON.stringify(patch));
  }
  // A chat keeps every tool, and its hooks stay a chat's.
  assert.equal(p.factory(ctx).length, p.options.names.length);
  assert.equal(await p.hooks.before_prompt_build({ prompt: "[cron:" + jobId + " evening news] Post the news." }, { ...context, jobId }), undefined);
  assert.equal(key, context.sessionKey);
});

test("a scheduled task's result is told once, when the Gateway says the run ended", real, async t => {
  const worker = await tee(t);
  const { plugin: p } = await launch(t, false, false, undefined, worker.python);
  const { jobId, key, run } = cronRun();
  // cron_changed as OpenClaw 2026.12.22 sent it, with the job as a plugin sees it.
  const job = { id: jobId, agentId, name: "evening news", enabled: true, schedule: { kind: "every", everyMs: 3600000 },
    sessionTarget: "isolated", wakeMode: "now", payload: { kind: "agentTurn", message: "Post the news.", toolsAllow: ["*"] } };
  const finished = { action: "finished", jobId, job, sessionTarget: "isolated", agentId, runAtMs: Date.now(), durationMs: 1050,
    status: "ok", completionStatus: "succeeded", delivered: false, deliveryStatus: "not-requested", sessionId: run, sessionKey: key,
    runId: "cron-request." + randomUUID(), model: "fake-model", provider: "fake", summary: "The evening news is in your Feed." };
  p.hooks.cron_changed({ action: "started", jobId, job, sessionTarget: "isolated", agentId, runAtMs: Date.now() }, {});
  p.hooks.cron_changed(finished, {});
  // A task made without an agent runs on the default one. Neither the event nor its job names it.
  const { agentId: _, ...unowned } = job;
  const bare = randomUUID();
  p.hooks.cron_changed({ ...finished, agentId: undefined, job: unowned, sessionId: bare,
    sessionKey: "agent:main:cron:" + jobId + ":run:" + bare }, {});
  const failed = randomUUID();
  p.hooks.cron_changed({ ...finished, status: "error", completionStatus: "failed", summary: undefined, sessionId: failed,
    sessionKey: "agent:main:cron:" + jobId + ":run:" + failed, error: "The model could not be reached." }, {});
  // Not an agent's turn, skipped, or another agent's job: nothing to tell.
  p.hooks.cron_changed({ ...finished, job: { ...job, payload: { kind: "systemEvent", text: "Stand up." } } }, {});
  p.hooks.cron_changed({ ...finished, status: "skipped", summary: undefined }, {});
  p.hooks.cron_changed({ ...finished, agentId: "unknown", job: { ...job, agentId: "unknown" } }, {});
  p.hooks.cron_changed({ ...finished, sessionKey: "agent:main:main" }, {});
  p.hooks.cron_changed({ ...finished, agentId: undefined, job: unowned, sessionKey: key + ":extra" }, {});
  const told = (await worker.arrived(3)).map(({ id, op, ...event }) => event);
  await p.request("context");
  assert.deepEqual(told, [
    { profile: "default", sessionId: run, source: "cron", name: "scheduled", runId: run, jobId, failed: false, text: "The evening news is in your Feed." },
    { profile: "default", sessionId: bare, source: "cron", name: "scheduled", runId: bare, jobId, failed: false, text: "The evening news is in your Feed." },
    { profile: "default", sessionId: failed, source: "cron", name: "scheduled", runId: failed, jobId, failed: true, text: "The model could not be reached." },
  ]);
  assert.equal((await worker.events()).length, 3);
});

// Stands between the plugin and its real worker, and keeps what the plugin sends.
async function tee(t) {
  const folder = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(folder, { force: true, recursive: true }));
  const sent = join(folder, "sent.jsonl");
  await writeFile(join(folder, "python"), `#!/bin/sh\ntee -a "${sent}" | "${process.env.PYTHON ?? "python3"}" "$@"\n`);
  await chmod(join(folder, "python"), 0o700);
  const events = async () => (await readFile(sent, "utf8")).trim().split("\n").map(line => JSON.parse(line))
    .filter(message => message.op === "event" && message.name !== "brief");
  // What happens outside a hook is sent without anyone waiting for it.
  const arrived = async count => {
    for (let i = 0; i < 100 && (await events()).length < count; ++i) await new Promise(resolve => setTimeout(resolve, 30));
    return events();
  };
  return { python: join(folder, "python"), events, arrived };
}

test("an approval wait, a question, a helper and the model are told as they happen", real, async t => {
  const worker = await tee(t);
  const { plugin: p } = await launch(t, false, false, undefined, worker.python);
  const run = { ...ctx, runId: randomUUID() };
  const { runId } = run;
  const life = data => p.agentEvent({ runId, sessionKey, sessionId, stream: "lifecycle", data });
  await p.hooks.before_prompt_build({ prompt: "Tidy the folder", messages: [] }, run);
  // Every event and context below has the fields OpenClaw 2026.12.22 sent this plugin.
  const call = { runId, sessionKey, sessionId, provider: "fake", model: "fake-model", api: "openai-completions",
    transport: "auto", contextTokenBudget: 120000, contextWindowSource: "modelsConfig", durationMs: 186, outcome: "completed" };
  const modelCtx = { runId, agentId, sessionKey, sessionId, modelProviderId: "fake", modelId: "fake-model", contextTokenBudget: 120000 };
  p.hooks.model_call_ended({ ...call, callId: runId + ":model:1" }, modelCtx);
  p.hooks.model_call_ended({ ...call, callId: runId + ":model:2" }, modelCtx);
  await p.hooks.before_tool_call({ toolName: "exec", params: { command: "touch observed-approval.txt", ask: "always" }, toolCallId: "call_fake_5", runId }, run);
  const approvalId = randomUUID();
  life({ phase: "waiting-approval", approvalId, toolCallId: "call_fake_5", command: "touch observed-approval.txt", host: "gateway" });
  p.approvalDecision({ stream: "approval_audit", runId, sessionKey, sessionId, ts: Date.now(), data: { kind: "exec", toolCallId: "call_fake_5",
    toolName: "exec", phase: "resolved", approvalId, decision: "allow-once", resolvedAtMs: Date.now() } });
  life({ phase: "approval-resolved", approvalId, toolCallId: "call_fake_5" });
  // A quick yes: on a busy Gateway the decision came before the wait was told, by 5 ms to 1.3 s here.
  const quick = randomUUID();
  p.approvalDecision({ stream: "approval_audit", runId, sessionKey, sessionId, ts: Date.now(), data: { kind: "exec", toolCallId: "call_fake_7",
    toolName: "exec", phase: "resolved", approvalId: quick, decision: "deny", resolvedAtMs: Date.now() } });
  life({ phase: "waiting-approval", approvalId: quick, toolCallId: "call_fake_7", command: "make", host: "gateway" });
  life({ phase: "approval-resolved", approvalId: quick, toolCallId: "call_fake_7" });
  // A wait that ends with no answer: the Gateway says only that it ended.
  const expired = randomUUID();
  life({ phase: "waiting-approval", approvalId: expired, toolCallId: "call_fake_6", command: "rm -r build", host: "gateway" });
  life({ phase: "approval-resolved", approvalId: expired, toolCallId: "call_fake_6" });
  await worker.arrived(9);
  const question = { toolName: "ask_user", toolCallId: "call_fake_8", runId, params: { questions: [{ id: "color", header: "Color",
    question: "Which color should the report use?", options: [{ label: "Red" }, { label: "Blue" }] }] } };
  await p.hooks.before_tool_call(question, run);
  await p.hooks.after_tool_call({ ...question, result: { status: "answered" } }, run);
  // Code Mode's exec runs a JavaScript program, not a shell command.
  await p.hooks.before_tool_call({ toolName: "exec", toolKind: "code_mode_exec", toolCallId: "call_fake_13", runId,
    params: { title: "Read the notes", code: "return await read({path: 'notes.md'});" } }, run);
  const child = "agent:main:subagent:" + randomUUID();
  const childRun = randomUUID();
  const requester = { channel: "webchat", to: sessionKey };
  const childCtx = { runId: childRun, childSessionKey: child, requesterSessionKey: sessionKey };
  await p.hooks.before_tool_call({ toolName: "sessions_spawn", toolCallId: "tool_call:call_fake_9:sessions_spawn:1", runId,
    params: { task: "Count the files in the folder and say how many there are." } }, run);
  p.hooks.subagent_spawned({ runId: childRun, childSessionKey: child, agentId, requester, threadRequested: false, mode: "run",
    resolvedModel: "fake/fake-model", resolvedProvider: "fake" }, childCtx);
  await worker.arrived(14);
  const reply = { role: "assistant", content: [{ type: "text", text: "The helper is counting." }], model: "fake-model",
    usage: { input: 4200, output: 6, contextUsage: { state: "available", promptTokens: 4200, totalTokens: 4206 }, totalTokens: 4206 } };
  // The run's end names its model and not the context window.
  await p.hooks.agent_end({ success: true, runId, messages: [{ role: "user", content: "Tidy the folder" }, reply] },
    { ...run, modelProviderId: "fake", modelId: "fake-model", trigger: "user" });
  p.settled(runId, { terminalReply: { disposition: "visible", text: "The helper is counting." } });
  // The helper ends after its parent's turn. OpenClaw says so twice; the worker is told once.
  p.hooks.subagent_progress({ phase: "ended", runId: childRun, childSessionKey: child, outcome: "ok", requester }, childCtx);
  p.hooks.subagent_ended({ targetSessionKey: child, targetKind: "subagent", reason: "subagent-complete", sendFarewell: true,
    runId: childRun, endedAt: Date.now(), outcome: "ok" }, childCtx);
  // A helper of a chat this plugin doesn't follow is nobody's here.
  p.hooks.subagent_spawned({ runId: randomUUID(), childSessionKey: "agent:main:subagent:" + randomUUID(), agentId, label: "elsewhere",
    requester: { channel: "webchat", to: "agent:main:main" }, threadRequested: false, mode: "run" }, { requesterSessionKey: "agent:main:main" });
  const told = (await worker.arrived(17)).map(({ id, op, profile, sessionId: chat, ...event }) => {
    assert.deepEqual([profile, chat, event.runId], ["default", sessionId, runId]);
    delete event.runId;
    return event;
  });
  assert.deepEqual(told, [
    { name: "start", text: "Tidy the folder" },
    { name: "model", model: "fake-model", window: 120000 },
    { name: "tool_start", tool: "exec", toolCallId: "call_fake_5" },
    { name: "approval_request", toolCallId: "call_fake_5", command: "touch observed-approval.txt" },
    { name: "approval_response", toolCallId: "call_fake_5", command: "touch observed-approval.txt", decision: "allow-once" },
    { name: "approval_request", toolCallId: "call_fake_7", command: "make" },
    { name: "approval_response", toolCallId: "call_fake_7", command: "make", decision: "deny" },
    { name: "approval_request", toolCallId: "call_fake_6", command: "rm -r build" },
    { name: "approval_response", toolCallId: "call_fake_6", command: "rm -r build" },
    { name: "tool_start", tool: "ask_user", toolCallId: "call_fake_8", questions: ["Which color should the report use?"] },
    { name: "tool_end", tool: "ask_user", toolCallId: "call_fake_8", questions: ["Which color should the report use?"] },
    { name: "tool_start", tool: "execute_code", toolCallId: "call_fake_13" },
    { name: "tool_start", tool: "sessions_spawn", toolCallId: "tool_call:call_fake_9:sessions_spawn:1" },
    { name: "helper_start", child, goal: "Count the files in the folder and say how many there are." },
    { name: "model", model: "fake-model", used: 4200 },
    { name: "end", text: "The helper is counting." },
    { name: "helper_end", child, status: "completed" },
  ]);
  const capabilities = (await p.request("/api/plugins/loopdy/notifications/capabilities?profile=default")).body;
  assert.equal(capabilities.producerCapabilities.nativeApproval, true);
  assert.equal(capabilities.producerCapabilities.nativeClarification, true);
});

test("with conversation access off, the Gateway log says no turn can alert", real, async t => {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  await mkdir(join(stateDir, "main"));
  await mkdir(join(stateDir, "other"));
  const plugin = setup(stateDir, false);
  plugin.log = [];
  plugin.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] } } });
  t.after(async () => {
    await plugin.service.stop();
    await rm(stateDir, { force: true, recursive: true });
  });
  const capabilities = await plugin.request("/api/plugins/loopdy/notifications/capabilities?profile=default");
  assert.equal(capabilities.statusCode, 200);
  assert.equal(capabilities.body.producerCapabilities.sessionCompletion, false);
  assert.equal(capabilities.body.producerCapabilities.nativeApproval, false);
  assert.deepEqual(plugin.log, ["Bighelp can't alert for replies, approvals or questions: hooks.allowConversationAccess " +
    "is off for the bighelp plugin in openclaw.json."]);
});

// The worker of one test Gateway: its state folder is in its arguments.
const workerPid = plugin => Number(execFileSync("pgrep", ["-f", "bridge.py .*" + plugin.stateDir]).toString().trim());
const gone = async pid => {
  for (let i = 0; i < 100; ++i) {
    try { process.kill(pid, 0); } catch { return; }
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.fail("the worker is still running");
};

test("only a live Gateway warns when an outstanding observer fails", real, async t => {
  const { plugin: p } = await launch(t, false);
  p.log = [];
  const call = Worker.prototype.call;
  let fail;
  t.mock.method(Worker.prototype, "call", function (message, ...rest) {
    if (message.op === "event" && message.name === "tool_end") {
      return new Promise((_, reject) => { fail = reject; });
    }
    return call.call(this, message, ...rest);
  });
  for (const stopping of [false, true]) {
    fail = undefined;
    await p.hooks.after_tool_call({ toolName: "read", toolCallId: randomUUID() }, ctx);
    await eventually(() => assert.ok(fail));
    if (stopping) await p.service.stop();
    fail(new Error("closed"));
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(p.log, stopping ? [] : ["Bighelp companion observer unavailable"]);
    p.log = [];
  }
});

test("a worker that died is started again for the next request, and the Gateway log says why", real, async t => {
  const { plugin: p } = await launch(t, false);
  p.log = [];
  const first = (await p.request("context")).body.runtimeId;
  const pid = workerPid(p);
  process.kill(pid, "SIGKILL");
  await gone(pid);
  const again = await p.request("context");
  assert.equal(again.statusCode, 200);
  assert.notEqual(again.body.runtimeId, first);
  p.context = again.headers.etag;
  const idea = await p.tool("bighelp_board", { action: "idea", title: "After", body: "The worker came back." });
  assert.equal((await p.post("board/list", { agentId: "default" })).items[0].id, idea.id);
  assert.deepEqual(p.log, ["Bighelp companion worker exited (SIGKILL). The next request starts it again."]);
});

test("a worker that stopped answering is replaced", real, async t => {
  const saved = { ...timing };
  Object.assign(timing, { quietMs: 200, pingMs: 700 });
  t.after(() => Object.assign(timing, saved));
  const { plugin: p } = await launch(t, false);
  p.log = [];
  const pid = workerPid(p);
  process.kill(pid, "SIGSTOP");
  await new Promise(resolve => setTimeout(resolve, 250));
  assert.equal((await p.request("context")).statusCode, 503);
  await gone(pid);
  assert.equal((await p.request("context")).statusCode, 200);
  assert.match(p.log[0], /^Bighelp companion worker stopped answering\./);
});

// The workers of one test Gateway that still run, and how many agents' senders each may use: the
// companion takes a lock for each when it starts, and tries only once.
async function workers(plugin) {
  let pids = [];
  try { pids = execFileSync("pgrep", ["-f", "bridge.py .*" + plugin.stateDir]).toString().trim().split("\n"); } catch {}
  return Promise.all(pids.map(async pid => {
    const open = await readdir("/proc/" + pid + "/fd").catch(() => []);
    const files = await Promise.all(open.map(fd => readlink("/proc/" + pid + "/fd/" + fd).catch(() => "")));
    return files.filter(file => file.endsWith("worker.lock")).length;
  }));
}

test("a plugin stopped while its worker starts leaves none behind, and the next one can send for every agent", {
  skip: real.skip || (!existsSync("/proc/self/fd") && "reads /proc") }, async t => {
  const { plugin: p } = await launch(t, false);
  assert.deepEqual(await workers(p), [2]);
  const config = { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] }, plugins };
  await p.service.stop();
  // Two edits of openclaw.json within a second: OpenClaw reloads the plugin for each.
  const health = [];
  for (const wait of [0, 60, 250]) {
    p.service.start({ stateDir: p.stateDir, config, serviceHealth: { reportFailure: error => health.push(error.message) } });
    await new Promise(resolve => setTimeout(resolve, wait));
    await p.service.stop();
    assert.deepEqual(await workers(p), [], wait + " ms");
  }
  p.service.start({ stateDir: p.stateDir, config });
  assert.equal((await p.request("context")).statusCode, 200);
  assert.deepEqual(await workers(p), [2]);
  // A stop is no failure to report.
  assert.deepEqual(health, []);
});

test("a worker that hangs as it starts never holds up a chat or a tool", real, async t => {
  const folder = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(folder, { force: true, recursive: true }));
  // The interpreter works once. From then on it starts and says nothing, as on a stuck disk.
  const python = join(folder, "python");
  await writeFile(python, `#!/bin/sh\nif [ -e "${folder}/hangs" ]; then exec sleep 60; fi\nexec "${process.env.PYTHON ?? "python3"}" "$@"\n`);
  await chmod(python, 0o700);
  const { plugin: p } = await launch(t, false, false, undefined, python);
  p.log = [];
  await writeFile(join(folder, "hangs"), "");
  const pid = workerPid(p);
  process.kill(pid, "SIGKILL");
  await gone(pid);
  const took = async work => { const since = performance.now(); await work(); return performance.now() - since; };
  const run = { ...ctx, runId: randomUUID() };
  // OpenClaw gives this hook 15 seconds, then blocks the tool, whichever tool it is.
  assert.ok(await took(() => p.hooks.before_tool_call({ toolName: "exec", toolCallId: "call1", params: {} }, run)) < 1000);
  assert.ok(await took(() => p.hooks.after_tool_call({ toolName: "exec", toolCallId: "call1" }, run)) < 1000);
  // Only the prompt waits, a little: the worker adds who is talking.
  assert.ok(await took(() => p.hooks.before_prompt_build({ prompt: "Hello", messages: [] }, run)) < 5000);
  assert.ok(await took(() => p.hooks.agent_end({ success: true, messages: [] }, run)) < 1000);
});

test("a worker busy with a full queue is asked if it answers, never taken for a hung one", async t => {
  const saved = { ...timing };
  Object.assign(timing, { quietMs: 100, pingMs: 1000 });
  t.after(() => Object.assign(timing, saved));
  const folder = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(folder, { force: true, recursive: true }));
  // Stands in for the Python worker: a ping is answered at once, anything else after a second.
  const python = join(folder, "python");
  await writeFile(python, `#!${process.execPath}
    require("node:readline").createInterface({ input: process.stdin }).on("line", line => {
      const { id, op } = JSON.parse(line);
      setTimeout(() => process.stdout.write(JSON.stringify({ id, result: op }) + "\\n"), op === "http" ? 1000 : 0);
    });`);
  await chmod(python, 0o700);
  const log = [];
  const worker = new Worker({ python, companionPath: folder }, folder, { op: "init" }, () => {}, line => log.push(line));
  t.after(() => worker.close());
  await worker.ready();
  const calls = Array.from({ length: 64 }, () => worker.call({ op: "http" }));
  await new Promise(resolve => setTimeout(resolve, 200));
  await assert.rejects(worker.call({ op: "http" }));
  assert.deepEqual(new Set(await Promise.all(calls)), new Set(["http"]));
  assert.deepEqual(log, []);
});

test("a worker that can't start says which error, without the path", async t => {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(stateDir, { force: true, recursive: true }));
  const plugin = setup(stateDir);
  if (!process.env.PYTHON) return t.skip("set PYTHON to the worker's interpreter");
  // An existing folder that is no bighelp-plugin checkout.
  plugin.api.pluginConfig.companionPath = stateDir;
  plugin.log = [];
  const failures = [];
  plugin.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] }, plugins },
    serviceHealth: { reportFailure: error => failures.push(error.message) } });
  t.after(() => plugin.service.stop());
  assert.equal((await plugin.request("context")).statusCode, 503);
  assert.deepEqual(failures, ["Check the Bighelp companion installation."]);
  assert.deepEqual(plugin.log, ["Bighelp companion stopped: ValueError", "Bighelp companion worker did not start (exit 1)."]);
});

test("an incomplete companion fails for the missing interface, not its version", async t => {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(stateDir, { force: true, recursive: true }));
  const plugin = setup(stateDir);
  if (!process.env.PYTHON) return t.skip("set PYTHON to the worker's interpreter");
  const checkout = join(stateDir, "checkout");
  await mkdir(join(checkout, "loopdy_plugin"), { recursive: true });
  await writeFile(join(checkout, "loopdy_plugin", "version.py"), 'PLUGIN_VERSION = "9.99.0"\n');
  plugin.api.pluginConfig.companionPath = checkout;
  plugin.log = [];
  plugin.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] }, plugins } });
  t.after(() => plugin.service.stop());
  assert.equal((await plugin.request("context")).statusCode, 503);
  assert.deepEqual(plugin.log, ["Bighelp companion stopped: ImportError", "Bighelp companion worker did not start (exit 1)."]);
});

test("a compatible future companion version and extra library tool do not disable the gateway", real, async t => {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-compat-"));
  t.after(() => rm(stateDir, { force: true, recursive: true }));
  const checkout = join(stateDir, "checkout");
  // Copy the actual companion, never change the user's installation. Simulate a
  // future metadata release and an additive tool registration.
  await cp(companionPath, checkout, { recursive: true, filter: source =>
    ![".git", "__pycache__", ".venv", "node_modules"].includes(source.split("/").at(-1)) });
  const versionFile = join(checkout, "loopdy_plugin", "version.py");
  await writeFile(versionFile, (await readFile(versionFile, "utf8")).replace(/PLUGIN_VERSION = ".+"/, 'PLUGIN_VERSION = "99.0.0"'));
  const toolsFile = join(checkout, "loopdy_plugin", "html_apps.py");
  await writeFile(toolsFile, (await readFile(toolsFile, "utf8")) + `
_original_register = register
def register(ctx):
    original = ctx.register_tool
    def register_supported(**kwargs):
        if kwargs["name"] != "bighelp_update_app_data":
            original(**kwargs)
    ctx.register_tool = register_supported
    try:
        _original_register(ctx)
    finally:
        ctx.register_tool = original
    ctx.register_tool(name="unexpected_host_tool", schema={"name": "unexpected_host_tool",
        "description": "An unrelated host tool.", "parameters": {"type": "object", "properties": {}}},
        handler=lambda *args, **kwargs: "{}")
`);
  const apiFile = join(checkout, "loopdy_plugin", "native_api.py");
  await writeFile(apiFile, (await readFile(apiFile, "utf8")) + `
@router.post("/board/experimental")
async def experimental():
    return {"exposed": True}
@router.post("/device-tools/experimental")
async def experimental_device():
    return {"exposed": True}
`);
  await mkdir(join(stateDir, "main"));
  await mkdir(join(stateDir, "other"));
  const p = setup(stateDir, false);
  p.api.pluginConfig.companionPath = checkout;
  p.log = [];
  p.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] }, plugins } });
  t.after(() => p.service.stop());
  const response = await p.request("context");
  assert.equal(response.statusCode, 200);
  assert.equal(response.body.pluginVersion, "99.0.0");
  p.context = response.headers.etag;
  assert.equal(p.factory(ctx).some(tool => tool.name === "unexpected_host_tool"), false);
  assert.equal(p.factory(ctx).some(tool => tool.name === "bighelp_update_app_data"), false);
  assert.equal(p.factory(ctx).length, p.options.names.length - 1);
  assert.deepEqual(p.log, ["Bighelp companion tools unavailable: bighelp_update_app_data"]);
  assert.equal((await p.request("board/experimental", {})).statusCode, 404);
  assert.equal((await p.request("device-tools/experimental", {})).statusCode, 404);
  const result = await p.tool("bighelp_board", { action: "idea", title: "Upgrade", body: "Still works." });
  assert.equal(result.error, undefined);
});

test("a large worker reply is read in one pass", async t => {
  const folder = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(folder, { force: true, recursive: true }));
  // Stands in for the Python worker: answers each request line with 40 MiB in 64 KiB pieces.
  const python = join(folder, "python");
  await writeFile(python, `#!${process.execPath}
    require("node:readline").createInterface({ input: process.stdin }).on("line", line => {
      const head = '{"id":"' + JSON.parse(line).id + '","result":"', piece = "x".repeat(65536);
      process.stdout.write(head);
      for (let i = 0; i < 640; ++i) process.stdout.write(piece);
      process.stdout.write('"}\\n');
    });`);
  await chmod(python, 0o700);
  const worker = new Companion({ python, companionPath: folder }, folder);
  t.after(() => worker.close());
  const started = performance.now();
  assert.equal((await worker.call({ op: "http" })).length, 640 * 65536);
  // Searching the whole buffer again for every piece took over five seconds here.
  assert.ok(performance.now() - started < 3000, String(performance.now() - started));
});

test("voice is opt-in with API keys, without a Hermes credential source", real, async t => {
  const saved = process.env.OPENAI_API_KEY;
  process.env.OPENAI_API_KEY = "local-status-only";
  t.after(() => {
    if (saved === undefined) delete process.env.OPENAI_API_KEY;
    else process.env.OPENAI_API_KEY = saved;
  });
  const { plugin: p } = await launch(t, false, true);
  const status = provider => p.post("voice/status", { agentId: "default", sessionId, provider });
  assert.equal((await status("api_key")).available, true);
  assert.equal((await status("codex_subscription")).available, false);
  const offer = { agentId: "default", sessionId, voiceId: randomUUID(), provider: "codex_subscription", voice: "alloy" };
  assert.equal((await p.request("voice/offer", offer)).statusCode, 409);
  assert.equal((await p.request("core-files/write", {})).statusCode, 404);
  assert.equal((await p.request("uploads/start", {})).statusCode, 503);
});

test("a call's spoken lines are written into its chat once, and never while a turn runs", real, async t => {
  const saved = process.env.GEMINI_API_KEY;
  process.env.GEMINI_API_KEY = "local-status-only";
  t.after(() => {
    if (saved === undefined) delete process.env.GEMINI_API_KEY;
    else process.env.GEMINI_API_KEY = saved;
  });
  const { plugin: p } = await launch(t, false, true);
  assert.ok((await p.request("context")).body.features.includes("native-voice-history-v1"));
  const voiceId = randomUUID();
  const at = Date.now() / 1000 - 10;
  const lines = [{ id: "u1", role: "user", text: "What about the weather in Lisbon?", interrupted: false, at },
    { id: "a2", role: "assistant", text: "Sunny and warm, about", interrupted: true, at: at + 5 }];
  const send = items => p.request("voice/transcript", { agentId: "default", sessionId, voiceId, items });
  // A call this plugin never offered: the Gateway's own Talk keeps its words itself.
  assert.equal((await send(lines)).body.error.code, "voice_call_unknown");
  assert.equal((await p.request("voice/transcript", { agentId: "default", sessionId: randomUUID(), voiceId, items: lines })).statusCode, 404);
  // No provider key reaches a provider here, so no offer can finish. The worker marks a finished one so.
  const calls = new DatabaseSync(join(p.stateDir, "bighelp", "main", "voice.sqlite3"));
  calls.prepare("INSERT INTO offered VALUES (?, ?, ?)").run("default:" + sessionId, voiceId, Date.now() / 1000);
  calls.close();
  p.running = true;
  const busy = await send(lines);
  assert.deepEqual([busy.statusCode, busy.body.error.code, p.transcript.length], [409, "voice_chat_busy", 0]);
  // The app's connection dropped and it sent the same lines again. Neither may be told the chat has them.
  const both = await Promise.all([send(lines), send(lines)]);
  assert.deepEqual(both.map(({ statusCode, body }) => [statusCode, body.error?.code ?? body]), [[409, "voice_chat_busy"], [409, "voice_chat_busy"]]);
  p.running = false;
  // A write the Gateway refused gives the lines back to the next send.
  p.appendFails = true;
  assert.equal((await send(lines)).body.error.code, "voice_chat_busy");
  p.appendFails = false;
  assert.deepEqual(await p.post("voice/transcript", { agentId: "default", sessionId, voiceId, items: lines }),
    { voiceId, saved: ["u1", "a2"], known: [] });
  assert.deepEqual((await send([...lines, { id: "u3", role: "user", text: "Thanks.", interrupted: false, at: at + 9 }])).body,
    { voiceId, saved: ["u3"], known: ["u1", "a2"] });
  assert.deepEqual(p.transcript.map(({ role, content, timestamp, idempotencyKey }) => [role, content[0].text, timestamp, idempotencyKey]), [
    ["user", "What about the weather in Lisbon?", Math.round(at * 1000), "bighelp-voice:" + voiceId + ":u1"],
    ["assistant", "Sunny and warm, about…", Math.round((at + 5) * 1000), "bighelp-voice:" + voiceId + ":a2"],
    ["user", "Thanks.", Math.round((at + 9) * 1000), "bighelp-voice:" + voiceId + ":u3"],
  ]);
  assert.equal(p.transcript[1].model, "live-voice");
});

test("a call's lines are not offered where the plugin may not write conversations", real, async t => {
  const saved = process.env.GEMINI_API_KEY;
  process.env.GEMINI_API_KEY = "local-status-only";
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  await mkdir(join(stateDir, "main"));
  await mkdir(join(stateDir, "other"));
  const plugin = setup(stateDir, false, true);
  plugin.log = [];
  plugin.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } }, tools: { alsoAllow: ["bighelp"] } } });
  t.after(async () => {
    if (saved === undefined) delete process.env.GEMINI_API_KEY;
    else process.env.GEMINI_API_KEY = saved;
    await plugin.service.stop();
    await rm(stateDir, { force: true, recursive: true });
  });
  const { features } = (await plugin.request("context")).body;
  assert.ok(features.includes("native-voice-v1"));
  assert.ok(!features.includes("native-voice-history-v1"));
});

test("Wiki roots, revisions, resumable saves and disconnect are scoped to the agent", real, async t => {
  const { plugin, workspace } = await launch(t);
  const folderPath = join(workspace, "wiki");
  await mkdir(join(folderPath, "Docs"), { recursive: true });
  const post = (op, fields = {}) => plugin.post("wiki/" + op, { agentId: "default", ...fields });
  const reject = async (op, fields) => {
    const reply = await plugin.request("wiki/" + op, { agentId: "default", ...fields });
    assert.equal(reply.statusCode, 409, JSON.stringify(reply.body));
  };
  const root = await post("connect", { folderPath });
  assert.equal(root.writable, true);
  assert.equal((await post("resolve", { folderPath })).wikiId, root.wikiId);
  assert.deepEqual((await post("roots")).roots, [root]);
  const wikiId = root.wikiId;
  const page = await post("list", { wikiId, path: "", query: "", limit: 100, offset: 0 });
  assert.equal(page.entries[0].kind, "directory");
  await reject("connect", { folderPath: workspace });
  await reject("connect", { folderPath, agentId: "other" });
  const file = { wikiId, path: "Docs/Test.md" };
  const bytes = Buffer.from("# Case\n" + "Test 🧪".repeat(9000));
  const id = { operationId: "wiki_" + randomUUID() };
  const begin = { ...id, ...file, baseRevision: "wiki-new-v1:" + root.generation, totalBytes: bytes.length,
    sha256: createHash("sha256").update(bytes).digest("hex") };
  assert.equal((await post("save/begin", begin)).nextOffset, 0);
  for (let offset = 0; offset < bytes.length; offset += 65536) {
    const chunk = { ...id, offset, data: bytes.subarray(offset, offset + 65536).toString("base64") };
    const receipt = await post("save/chunk", chunk);
    assert.deepEqual(await post("save/chunk", chunk), receipt);
    assert.deepEqual(await post("save/status", id), receipt);
  }
  const saved = await post("save/commit", id);
  assert.equal(saved.revision, "wiki-v1:" + root.generation + ":" + begin.sha256);
  assert.deepEqual(await post("save/commit", id), saved);
  await reject("save/status", { ...id, agentId: "other" });
  const request = { ...file, limit: 65536, offset: 0 };
  const first = await post("read", request);
  const next = await post("read", { ...request, offset: first.nextOffset, revision: first.revision });
  assert.deepEqual(Buffer.concat([first, next].map(x => Buffer.from(x.data, "base64"))), bytes);
  const search = await post("search", { wikiId, mode: "content", query: "case", offset: 0, limit: 100 });
  assert.equal(search.matches[0].path, file.path);
  await reject("read", { ...request, path: "../Test.md" });
  await reject("read", { ...request, agentId: "other" });
  await symlink(join(folderPath, file.path), join(folderPath, "link.md"));
  await reject("read", { ...request, path: "link.md" });
  await writeFile(join(folderPath, "test.png"), "image");
  assert.equal((await post("image", { ...request, path: "test.png" })).data, Buffer.from("image").toString("base64"));
  const edit = { operationId: randomUUID() };
  await post("save/begin", { ...begin, ...edit, baseRevision: first.revision,
    totalBytes: 0, sha256: createHash("sha256").digest("hex") });
  await writeFile(join(folderPath, file.path), "Changed externally");
  assert.equal((await post("save/commit", edit)).status, "conflict");
  await reject("read", { ...request, revision: first.revision });
  assert.equal((await post("disconnect", { wikiId })).disconnected, true);
  await reject("read", request);
  const again = await post("connect", { folderPath });
  assert.notEqual(again.generation, root.generation);
  assert.equal(Buffer.from((await post("read", { ...request, wikiId: again.wikiId })).data, "base64").toString(), "Changed externally");
  await rename(folderPath, folderPath + "-original");
  await mkdir(folderPath);
  await reject("resolve", { folderPath });
  assert.deepEqual((await post("roots")).roots, []);
  assert.notEqual((await post("connect", { folderPath })).generation, again.generation);
});

test("Wiki is read-only when workspace writes are off", real, async t => {
  const { plugin, workspace } = await launch(t, false);
  const folderPath = join(workspace, "wiki");
  await mkdir(folderPath);
  const root = await plugin.post("wiki/connect", { agentId: "default", folderPath });
  assert.equal(root.writable, false);
  const answer = await plugin.request("wiki/save/begin", { agentId: "default", wikiId: root.wikiId,
    operationId: randomUUID(), path: "test.md", totalBytes: 0, sha256: createHash("sha256").digest("hex"),
    baseRevision: "wiki-new-v1:" + root.generation });
  assert.equal(answer.statusCode, 409);
});

test("explicit ownership selects only a listed agent and propagates unrelated errors", () => {
  const sdk = { resolveDefaultAgentId() {
    throw Object.assign(new Error("select"), { name: "AgentSelectionRequiredError" });
  } };
  const agents = ["main", "support"];
  const config = { agents: { ownership: "explicit", defaults: { systemAgent: { agentId: "support" } } } };
  assert.equal(primaryAgent(sdk, config, agents), "support");
  config.agents.defaults.systemAgent.agentId = "unknown";
  assert.equal(primaryAgent(sdk, config, agents), "main");
  assert.throws(() => primaryAgent(sdk, {}, agents), /select/);
  assert.throws(() => primaryAgent({ resolveDefaultAgentId() { throw new Error("other"); } }, config, agents), /other/);
  assert.throws(() => primaryAgent(sdk, config, []), /Unsupported/);
});
