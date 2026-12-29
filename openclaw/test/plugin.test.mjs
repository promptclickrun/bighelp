import assert from "node:assert/strict";
import { randomUUID, createHash } from "node:crypto";
import { mkdtemp, mkdir, rename, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { chmod } from "node:fs/promises";
import { Companion, timing } from "../companion/client.mjs";
import { primaryAgent, register } from "../runtime.mjs";

const companionPath = process.env.BIGHELP_PLUGIN_PATH;
const agentId = "main";
const sessionId = randomUUID();
const sessionKey = "agent:main:bighelp:" + randomUUID();
const ctx = { sessionKey, agentId, sessionId, runId: randomUUID() };
const native = "/api/plugins/loopdy/native/";
const guest = { scopes: ["operator.read"] };
const owner = { scopes: ["operator.write"], assertCurrent() {}, async revalidate() {} };

function setup(workspace, allowWorkspaceWrites = true, liveVoice = false) {
  const plugin = { hooks: {}, entry: { sessionId, createdVia: "operator", chatType: "direct",
    participants: [{ identity: { type: "profile", id: "gateway-owner" } }], participantCount: 1,
    createdActor: { type: "human", source: "profile", id: "gateway-owner" } } };
  const config = { gateway: { auth: { mode: "token" } } };
  const api = {
    config, pluginConfig: { companionPath, allowWorkspaceWrites, liveVoice, python: process.env.PYTHON ?? "python3" },
    runtime: { state: { resolveStateDir: () => workspace }, agent: {
      resolveAgentWorkspaceDir: (_, id) => join(workspace, id),
      session: {
        resolveStorePath() {},
        async getSessionEntryByIdAsync(query) {
          if (query.agentId === agentId && query.sessionId === sessionId) {
            return { sessionKey, entry: plugin.entry };
          }
        },
        async getSessionEntryAsync(query) {
          if (query.agentId === agentId && query.sessionKey === sessionKey) return plugin.entry;
        },
      },
    } },
    registerHttpRoute: route => plugin.route = route,
    registerTool: (factory, options) => Object.assign(plugin, { factory, options }),
    registerService: service => plugin.service = service,
    on: (name, observer) => plugin.hooks[name] = observer,
    logger: { warn(message) { plugin.log ? plugin.log.push(message) : assert.fail(message); } },
  };
  const sdk = {
    authority: () => plugin.authority ?? owner,
    resolveDefaultAgentId: () => agentId,
    listAgentIds: () => [agentId, "other"],
    history: () => plugin.history ?? [],
  };
  register(api, sdk);
  plugin.api = api;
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

const real = { skip: !companionPath && "set BIGHELP_PLUGIN_PATH to the pinned bighelp-plugin checkout" };
async function launch(t, allowWorkspaceWrites = true, liveVoice = false) {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  const workspace = join(stateDir, "main");
  await mkdir(workspace);
  await mkdir(join(stateDir, "other"));
  const plugin = setup(stateDir, allowWorkspaceWrites, liveVoice);
  plugin.stateDir = stateDir;
  const config = { gateway: { auth: { mode: "token" } },
    plugins: { entries: { bighelp: { hooks: { allowConversationAccess: true } } } } };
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
  assert.equal(response.body.principal, null);
  assert.ok(!features.includes("native-host-restart-v1"));
  assert.match(response.headers.etag, /^"sha256:[a-f0-9]{64}"$/);
  plugin.context = response.headers.etag;
  return { plugin, workspace };
}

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
  assert.equal((await p.post("board/activity", agent)).activity[0].summary, "Done.");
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

test("a worker that can't start says which error, without the path", async t => {
  const stateDir = await mkdtemp(join(tmpdir(), "bighelp-test-"));
  t.after(() => rm(stateDir, { force: true, recursive: true }));
  const plugin = setup(stateDir);
  if (!process.env.PYTHON) return t.skip("set PYTHON to the worker's interpreter");
  // An existing folder that is no bighelp-plugin checkout.
  plugin.api.pluginConfig.companionPath = stateDir;
  plugin.log = [];
  const failures = [];
  plugin.service.start({ stateDir, config: { gateway: { auth: { mode: "token" } } },
    serviceHealth: { reportFailure: error => failures.push(error.message) } });
  t.after(() => plugin.service.stop());
  assert.equal((await plugin.request("context")).statusCode, 503);
  assert.deepEqual(failures, ["Check the Bighelp companion installation."]);
  assert.deepEqual(plugin.log, ["Bighelp companion stopped: ValueError", "Bighelp companion worker did not start (exit 1)."]);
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
