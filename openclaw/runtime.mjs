import { setupCompanion } from "./companion/setup.mjs";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { brief, chatBrief, unattendedTools } from "./brief.mjs";
import { Worker } from "./companion/client.mjs";

const manifest = JSON.parse(readFileSync(new URL("./openclaw.plugin.json", import.meta.url)));
const prefix = "/api/plugins/loopdy";
const profileName = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const sessionId = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/;
const chatName = /^(?:bot-chat(?:-[1-9][0-9]{0,5})?|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/i;
const headers = new Set(["content-type", "accept-language", "if-match", "x-loopdy-request-id",
  "x-bighelp-features", "x-loopdy-upload-id", "x-loopdy-upload-offset", "x-loopdy-chunk-sha256"]);

// OpenClaw can prepare a fresh registration for each turn. Only the Gateway
// service owns the worker, which must also own outstanding phone requests.
const workers = globalThis[Symbol.for("bighelp.openclaw.workers.v1")] ??= new Map();

// Only the configured per-agent key. With shared DM routing even an empty
// chat could later deliver the owner's private tool results to another sender.
function nativeMain({ agentId, sessionKey }, { config }) {
  const { scope = "per-sender", mainKey = "main", dmScope = "main" } = config.session ?? {};
  if (scope !== "per-sender" || typeof mainKey !== "string") return false;
  const suffix = mainKey.trim().toLowerCase() || "main";
  if (!/^[a-z0-9._-]{1,128}$/.test(suffix) || sessionKey !== "agent:" + agentId + ":" + suffix) return false;
  return ["per-peer", "per-channel-peer", "per-account-channel-peer"].includes(dmScope) ||
    !Object.entries(config.channels ?? {}).some(([name, settings]) =>
      !["defaults", "modelByChannel"].includes(name) && settings && settings.enabled !== false);
}

function privateMain(entry) {
  return !entry.publicShare && !entry.publicRead && !entry.isBackground && !entry.isDock && !entry.pluginOwnerId &&
    !entry.hookExternalContentSource && !entry.forkSource && !entry.parentSessionKey &&
    (!entry.delivery || ["none", "internal"].includes(entry.delivery.kind)) && !entry.groupId && !entry.groupChannel &&
    [entry.channel, entry.lastChannel, entry.origin?.provider, entry.origin?.surface, entry.deliveryContext?.channel]
      .every(channel => !channel || channel === "webchat");
}

// The SDK session row omits public links and silent readers. Only authenticated
// HTTP handlers can ask the Gateway for these facts. Fail closed on older hosts.
async function ownerOnly(sdk, agentId, sessionKey) {
  const result = await sdk.dispatch("session.members.listEvidence", { agentId, sessionKey }, { timeoutMs: 3000 });
  const facts = result?.payload;
  const owner = actor => actor?.type === "human" && actor.id === "gateway-owner";
  return result?.ok && facts?.sessionKey === sessionKey && facts.role === "owner" && owner(facts.owner) &&
    !facts.publicShare && facts.members?.length === 0 && facts.permissions?.length === 0 &&
    facts.toolGrants?.length === 0 && Array.isArray(facts.identities) && facts.identities.every(owner);
}

// A successful app note authorizes one upcoming run, never a later turn
// after a share change. Tools may be enumerated before the first prompt.
function checkedMain(runtime, ctx) {
  const check = runtime.mains.get(ctx.sessionKey);
  if (!check || check.id !== ctx.sessionId) return false;
  if (check.runId) return check.runId === ctx.runId;
  if (check.until <= Date.now()) return false;
  if (ctx.runId) check.runId = ctx.runId;
  return true;
}

function scope(ctx, runtime) {
  if (!runtime || ctx.sandboxed || ctx.backgroundRun || ctx.readOnly || ctx.oneShotCliRun ||
      ctx.memoryFlush || ctx.jobId || ctx.hookInvocation?.cacheOnly) return;
  if (ctx.requesterProfile && ctx.requesterProfile.id !== "gateway-owner") return;
  if (ctx.inputProvenance && ctx.inputProvenance.kind !== "external_user") return;
  const channel = ctx.messageChannel ?? ctx.messageProvider ?? ctx.requester?.channel;
  if (channel && channel !== "webchat") return;
  const { agentId, sessionKey, memoryAudience } = ctx;
  if (!runtime.profiles.has(agentId) || typeof ctx.sessionId !== "string" || !sessionId.test(ctx.sessionId)) return;
  if (memoryAudience && (memoryAudience.agentId !== agentId ||
      (memoryAudience.kind === "conversation" &&
       (memoryAudience.sessionKey !== sessionKey || memoryAudience.sessionId !== ctx.sessionId)))) return;
  const base = "agent:" + agentId + ":bighelp:";
  const dashboard = "agent:" + agentId + ":dashboard:";
  if (nativeMain(ctx, runtime)) {
    if (ctx.senderIsOwner === false || [ctx.messageProvider, ctx.requester?.channel]
        .some(source => source && source !== "webchat")) return;
  } else if (!(sessionKey?.startsWith(base) && chatName.test(sessionKey.slice(base.length))) &&
      !(sessionKey?.startsWith(dashboard) && /^[0-9a-f-]{36}$/i.test(sessionKey.slice(dashboard.length)))) return;
  return { profile: runtime.profiles.get(agentId), sessionId: ctx.sessionId };
}

// A scheduled task's own run: the Gateway's scheduler started it in that job's session, and
// nobody is at the other end. The Gateway states where a run came from; a session key alone
// can be anyone's. It gets the tools that need no chat, and its result alerts the phone.
// A messaging channel in its context is where the result goes: a person writing there has a
// run of their own, from "external_user". A task someone else made has senderIsOwner false.
function scheduled(ctx, runtime) {
  if (!runtime || ctx.sandboxed || ctx.readOnly || ctx.oneShotCliRun || ctx.memoryFlush ||
      ctx.hookInvocation?.cacheOnly || ctx.requesterProfile || ctx.senderIsOwner === false) return;
  const from = ctx.inputProvenance;
  if (from?.kind !== "internal_system" || from.sourceTool !== "cron" || typeof from.jobId !== "string") return;
  const { agentId, sessionKey } = ctx;
  if (!runtime.profiles.has(agentId) || typeof ctx.sessionId !== "string" || !sessionId.test(ctx.sessionId) ||
      sessionKey !== "agent:" + agentId + ":cron:" + from.jobId + ":run:" + ctx.sessionId) return;
  return { profile: runtime.profiles.get(agentId), sessionId: ctx.sessionId, source: "cron" };
}

// OpenClaw builds a run's tool list without waiting, and a dashboard key can be any
// chat made in the Control UI. Only a fork already checked gets the tools listed: the
// app's note before each message checks it, so a fork has them from its first turn.
function listed(ctx, runtime, binding) {
  // One checked physical ID per configured main key. A reset keeps the key.
  if (nativeMain(ctx, runtime)) return !runtime.ended.has(ctx.runId) && checkedMain(runtime, ctx);
  return !ctx.sessionKey.startsWith("agent:" + ctx.agentId + ":dashboard:") || runtime.forks.has(binding.sessionId);
}

const escaped = text => text.replace(/[.+?^${}()|[\]\\]/g, "\\$&");

// Whether the Gateway's own tool lists let this agent have the optional Bighelp tools.
// It reads the global and the agent's lists only. A run that gets the tools corrects it.
export function toolsAllowed(config, agentId, names) {
  const ours = ["bighelp", "group:plugins", ...names];
  const lists = [config.tools, config.agents?.entries?.[agentId]?.tools].filter(Boolean);
  const any = entries => Array.isArray(entries) && entries.some(entry => {
    const pattern = new RegExp("^" + String(entry).trim().toLowerCase().split("*").map(escaped).join(".*") + "$");
    return ours.some(name => pattern.test(name));
  });
  const all = entries => Array.isArray(entries) && entries.some(entry =>
    ["*", "bighelp", "group:plugins"].includes(String(entry).trim().toLowerCase()));
  if (lists.some(list => all(list.deny))) return false;
  const grants = list => list.profile === "full" || any(list.allow) || any(list.alsoAllow);
  const own = lists[lists.length - 1];
  // An agent's own allow list replaces what it inherits.
  return lists.length > 0 && (Array.isArray(own.allow) && own !== config.tools ? any(own.allow) : lists.some(grants));
}

// A key survives reset and can be chosen by other Gateway clients. Bind the
// exact physical chat and its operator before using personal data or tools.
export function eligible(entry, id) {
  const actor = entry?.createdActor;
  const participants = entry?.participants ?? [];
  return entry?.sessionId === id && entry.createdVia === "operator" &&
    actor?.type === "human" && actor.source === "profile" && actor.id === "gateway-owner" &&
    (!entry.owner || (entry.owner.actor?.type === "human" && entry.owner.actor.id === "gateway-owner")) &&
    (entry.participantCount ?? participants.length) === participants.length &&
    participants.every(({ identity }) => identity?.type === "profile" && identity.id === "gateway-owner") &&
    !entry.spawnedBy && !entry.incognito && !entry.archivedAt && !entry.sandbox &&
    (!entry.chatType || entry.chatType === "direct");
}

async function currentSession(api, runtime, ctx, sdk) {
  const { agentId, sessionKey } = ctx;
  const { session } = api.runtime.agent;
  const storePath = session.resolveStorePath(runtime.config.session?.store, { agentId });
  const entry = await session.getSessionEntryAsync({ agentId, storePath, sessionKey, readConsistency: "latest" });
  if (nativeMain(ctx, runtime)) {
    if (eligible(entry, ctx.sessionId) && privateMain(entry)) {
      if (!sdk) return checkedMain(runtime, ctx);
      if (await ownerOnly(sdk, agentId, sessionKey).catch(() => false)) {
        const latest = await session.getSessionEntryAsync({ agentId, storePath, sessionKey, readConsistency: "latest" });
        if (eligible(latest, ctx.sessionId) && privateMain(latest)) return true;
      }
    }
    runtime.mains.delete(sessionKey);
    return false;
  }
  if (!eligible(entry, ctx.sessionId)) return false;
  if (!sessionKey.startsWith("agent:" + agentId + ":dashboard:")) return true;
  const fork = await bighelpFork(session, storePath, agentId, sessionKey, entry);
  runtime.forks.delete(ctx.sessionId);
  if (fork) runtime.forks.set(ctx.sessionId, true);
  if (runtime.forks.size > 256) runtime.forks.delete(runtime.forks.keys().next().value);
  return fork;
}

async function bighelpFork(session, storePath, agentId, sessionKey, entry) {
  // A dashboard chat only inherits Bighelp tools through an intact chain
  // of Gateway-created forks of a private operator chat.
  let parent = entry;
  const seen = new Set([sessionKey]);
  while (parent.forkSource) {
    const { sessionKey: key, sessionId: id, entryId } = parent.forkSource;
    if (typeof key !== "string" || !entryId || !id || seen.has(key) || seen.size >= 64 ||
        !key.startsWith("agent:" + agentId + ":")) return false;
    seen.add(key);
    parent = await session.getSessionEntryAsync({ agentId, storePath, sessionKey: key, readConsistency: "latest" });
    if (!eligible(parent, id)) return false;
    const base = "agent:" + agentId + ":bighelp:";
    if (key.startsWith(base)) return chatName.test(key.slice(base.length));
    if (!key.startsWith("agent:" + agentId + ":dashboard:")) return false;
  }
  return false;
}

// Match agents.list when explicit ownership has no ambient default. This
// compatibility ID only maps the already verified agent to Bighelp's default
// profile. Every chat and tool still supplies its own agent and session.
export function primaryAgent(sdk, config, agents) {
  let primary;
  try {
    primary = sdk.resolveDefaultAgentId(config);
  } catch (error) {
    if (config.agents?.ownership !== "explicit" || error.name !== "AgentSelectionRequiredError") throw error;
    const system = config.agents.defaults?.systemAgent?.agentId?.trim().toLowerCase();
    primary = agents.includes(system) ? system : agents[0];
  }
  if (!agents.includes(primary) || !profileName.test(primary)) throw new Error("Unsupported primary Bighelp agent.");
  return primary;
}

function start(api, sdk, { stateDir, config }) {
  const options = api.pluginConfig ?? {};
  if (config.gateway?.auth?.mode !== "token") {
    throw new Error("Bighelp requires a personal token Gateway.");
  }
  const agents = sdk.listAgentIds(config);
  const primary = primaryAgent(sdk, config, agents);
  const profiles = new Map();
  const paths = Object.create(null);
  for (const agentId of agents) {
    // Swift escapes these reserved names with "oc.". The native profile
    // contract cannot represent dots. Do not alias them to another agent.
    if (agentId !== primary && (agentId === "default" || agentId === "all")) continue;
    const profile = agentId === primary ? "default" : agentId;
    if (!profileName.test(profile) || Object.hasOwn(paths, profile)) {
      throw new Error("Unsupported or duplicate Bighelp profile.");
    }
    profiles.set(agentId, profile);
    paths[profile] = api.runtime.agent.resolveAgentWorkspaceDir(config, agentId);
  }
  const allowed = new Set([...profiles].filter(([agentId]) =>
    toolsAllowed(config, agentId, manifest.contracts.tools)).map(([, profile]) => profile));
  for (const [agentId, profile] of profiles) {
    if (!allowed.has(profile)) {
      api.logger.warn("Bighelp tools are off for agent " + agentId + ": the Gateway's tool lists don't name them. " +
        "Add \"bighelp\" to tools.alsoAllow (or to that agent's tools.allow) in openclaw.json.");
    }
  }
  const runtime = { profiles, config, tools: [], budgets: new Map(), forks: new Map(), mains: new Map(), allowed,
    runs: new Map(), ended: new Set(), settled: new Map(), turns: new Map(), models: new Map(), helpers: new Map(),
    children: new Map(), approvals: new Map(), telling: new Map(), speaking: new Map() };
  // An alert is titled with the agent's own name. The primary agent's profile is always "default".
  const names = Object.fromEntries([...profiles].map(([agentId, profile]) =>
    [profile, String(config.agents?.entries?.[agentId]?.name ?? "").trim().slice(0, 80) || agentId]));
  const observes = config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess === true;
  if (!observes) {
    api.logger.warn("Bighelp can't alert for replies, approvals or questions: hooks.allowConversationAccess " +
      "is off for the bighelp plugin in openclaw.json.");
  }
  const init = { op: "init", profiles: paths, defaultProfile: "default", toolProfiles: [...allowed], names, observes,
    gitPushTargets: options.gitPushTargets ?? [], gitRoots: options.gitRoots ?? [],
    allowWorkspaceWrites: options.allowWorkspaceWrites === true };
  runtime.init = init;
  const workerOptions = options.companionPath ? options : { ...options, prepare: () => setupCompanion(stateDir, options, line => api.logger.info?.(line)) };
  runtime.worker = new Worker(workerOptions, join(stateDir, "bighelp", primary), init, ({ tools }) => {
    // The manifest is an authorization boundary, not a snapshot of the library
    // release. Additions must not take down the worker or expose unreviewed tools.
    if (!Array.isArray(tools)) throw new Error("Invalid Bighelp companion tool catalog");
    const known = new Map();
    const allowedNames = new Set(manifest.contracts.tools);
    for (const tool of tools) {
      if (!allowedNames.has(tool?.name)) continue;
      if (typeof tool.description !== "string" || !tool.parameters || typeof tool.parameters !== "object" ||
          Array.isArray(tool.parameters) || known.has(tool.name)) continue;
      known.set(tool.name, tool);
    }
    runtime.tools = manifest.contracts.tools.flatMap(name => known.has(name) ? [known.get(name)] : []);
    const missing = manifest.contracts.tools.filter(name => !known.has(name));
    if (missing.length) api.logger.warn("Bighelp companion tools unavailable: " + missing.join(", "));
  }, line => api.logger.warn(line));
  return runtime;
}

function fail(res, status, code) {
  res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
  res.end(JSON.stringify({ error: { code, message: "Bighelp could not complete this request." } }));
  return true;
}

async function bindHttp(runtime, api, sdk, path, body, authority, noticeProfile) {
  let fields;
  try {
    fields = JSON.parse(body.toString("utf8"));
  } catch {
    return false;
  }
  if (!fields || typeof fields !== "object") return false;
  const profile = noticeProfile === undefined ? fields.agentId : fields.profile;
  if (noticeProfile !== undefined && noticeProfile !== profile) return false;
  const agentId = [...runtime.profiles].find(([, value]) => value === profile)?.[0];
  const id = path.endsWith("/attachments/resolve") ? fields.storedId : fields.sessionId;
  if (!agentId || typeof id !== "string" || !sessionId.test(id)) return false;
  const { session } = api.runtime.agent;
  const storePath = session.resolveStorePath(runtime.config.session?.store, { agentId });
  const lookup = { agentId, storePath, sessionId: id };
  const row = await session.getSessionEntryByIdAsync({ ...lookup, readConsistency: "latest" });
  if (!eligible(row?.entry, id) || !scope({ ...lookup, sessionKey: row.sessionKey }, runtime)) return false;
  if (!await currentSession(api, runtime, { ...lookup, sessionKey: row.sessionKey }, sdk)) return false;
  const binding = { op: "session", profile, sessionId: id };
  if (path.endsWith("/attachments/resolve") || path.endsWith("/voice/offer")) {
    if (runtime.config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess !== true) return false;
    const rows = await sdk.history({ agentId, storePath, sessionKey: row.sessionKey, limit: 50 });
    if (!await currentSession(api, runtime, { ...lookup, sessionKey: row.sessionKey }, sdk)) return false;
    binding.history = rows.map(({ role, text }) => ({ role, content: text.slice(0, 16384) }));
  }
  authority.assertCurrent(authority.requiredGrantPluginId);
  await runtime.worker.call(binding);
  return { ...lookup, sessionKey: row.sessionKey };
}

// A call's finished lines, as ordinary messages of its chat. Each has its own key, so the
// Gateway keeps one copy however often a line is written.
function spokenMessages(voiceId, lines) {
  const none = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
  return lines.map(({ id, role, text, at }) => ({ message: { role, content: [{ type: "text", text }],
    timestamp: Math.round(at * 1000), idempotencyKey: "bighelp-voice:" + voiceId + ":" + id,
    // Said by the voice model: no agent model wrote it.
    ...(role === "assistant" ? { api: "openai-responses", provider: "bighelp", model: "live-voice", usage: none,
      stopReason: "stop" } : {}) } }));
}

// The worker said which lines are new. They are written here, only while no turn runs in the
// chat: a line must never land between a turn's tool call and its result.
async function saveSpoken(runtime, sdk, chat, profile, reply) {
  const value = JSON.parse(Buffer.from(reply.body, "base64").toString("utf8"));
  const { lines = [], ...answer } = value;
  if (lines.length) {
    try {
      const busy = await sdk.dispatch("sessions.describe", { key: chat.sessionKey }, { timeoutMs: 10000 });
      if (!busy?.ok || busy.payload?.session?.sessionId !== chat.sessionId || busy.payload.session.hasActiveRun) throw new Error();
      const saved = await sdk.append({ ...chat, messages: spokenMessages(answer.voiceId, lines) });
      if (saved.length !== lines.length) throw new Error();
    } catch {
      await runtime.worker.call({ op: "voice_release", profile, sessionId: chat.sessionId, voiceId: answer.voiceId,
        ids: lines.map(line => line.id) }, 3000).catch(() => {});
      return;
    }
  }
  return Buffer.from(JSON.stringify(answer));
}

// Work for one chat, one after another in the order it was asked for.
function inOrder(queues, id, work) {
  const turn = (queues.get(id) ?? Promise.resolve()).then(work);
  const over = turn.catch(() => {}).then(() => {
    if (queues.get(id) === over) queues.delete(id);
  });
  queues.set(id, over);
  return turn;
}

async function http(api, sdk, runtime, req, res) {
  const authority = sdk.authority();
  const auth = req.headersDistinct.authorization;
  if (auth?.length !== 1 || !/^Bearer [^\s]+$/i.test(auth[0]) ||
      authority?.personProfileId || authority?.requiredGrantPluginId ||
      !authority?.scopes.some(scope => scope === "operator.write" || scope === "operator.admin")) {
    return fail(res, 403, "operator_required");
  }
  if (!runtime) return fail(res, 503, "companion_unavailable");
  const path = req.url.split("?", 1)[0];
  if (!path.startsWith(prefix + "/") || !/^[a-zA-Z0-9._/-]+$/.test(path) || path.includes("..") ||
      path.split("/").slice(1).some(part => !part || part === ".")) {
    return fail(res, 404, "route_not_found");
  }
  if (path.startsWith(prefix + "/native/openclaw/git") && !authority.scopes.includes("operator.admin")) {
    return fail(res, 403, "operator_required");
  }
  const forwarded = {};
  for (const [name, values] of Object.entries(req.headersDistinct)) {
    if (!headers.has(name)) continue;
    if (values.length !== 1) return fail(res, 400, "duplicate_header");
    forwarded[name] = values[0];
  }
  const chunks = [];
  const limit = path.endsWith("/uploads/chunk") ? 4 * 1024 * 1024 : 1024 * 1024;
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > limit) return fail(res, 413, "payload_too_large");
    chunks.push(chunk);
  }
  const body = Buffer.concat(chunks);
  await runtime.worker.ready();
  await authority.revalidate(authority.requiredGrantPluginId);
  const sessionPost = req.method === "POST" &&
    /\/(?:device-tools\/connect|people\/speaking|attachments\/resolve|voice\/(?:offer|transcript)|image-drafts\/[^/]+)$/.test(path);
  const sessionNotice = ["PUT", "POST"].includes(req.method) &&
    /\/notifications\/enrollments\/[^/]+\/(?:sessions|work|live-activities\/[^/]+)$/.test(path);
  let chat;
  if (sessionPost || sessionNotice) {
    const profiles = new URL(req.url, "http://bighelp.invalid").searchParams.getAll("profile");
    const noticeProfile = sessionNotice ? profiles[0] ?? "default" : undefined;
    chat = profiles.length > 1 ? undefined : await bindHttp(runtime, api, sdk, path, body, authority, noticeProfile);
    if (!chat) return fail(res, 404, "session_not_found");
  }
  authority.assertCurrent(authority.requiredGrantPluginId);
  const answered = async () => {
    const reply = await runtime.worker.call({ op: "http", method: req.method, path: req.url,
      headers: forwarded, body: body.toString("base64") });
    authority.assertCurrent(authority.requiredGrantPluginId);
    if (reply.status === 200 && path.endsWith("/people/speaking") && nativeMain(chat, runtime)) {
      runtime.mains.set(chat.sessionKey, { id: chat.sessionId, until: Date.now() + 60000 });
    }
    if (reply.status !== 200 || !spoken) return reply;
    const answer = await saveSpoken(runtime, sdk, chat, runtime.profiles.get(chat.agentId), reply);
    return answer && { ...reply, body: answer.toString("base64") };
  };
  // The worker claims a call's lines, and gives them back when they can't be written. The same
  // lines sent again in between would be told that the chat has them.
  const spoken = path.endsWith("/voice/transcript");
  const reply = spoken ? await inOrder(runtime.speaking, chat.sessionId, answered) : await answered();
  // The app sends the lines again when the turn has ended.
  if (!reply) return fail(res, 409, "voice_chat_busy");
  res.setHeader("cache-control", "no-store");
  for (const key of ["content-type", "etag", "x-loopdy-request-id"]) {
    if (reply.headers[key]) res.setHeader(key, reply.headers[key]);
  }
  res.statusCode = reply.status;
  res.end(Buffer.from(reply.body, "base64"));
  return true;
}

// OpenClaw cuts the middle out of a tool result longer than its limit for the
// run's model (docs: Tools, "Large tool results"). A card cut that way can't be drawn.
function resultLimit(contextTokens) {
  if (!(contextTokens > 0)) return 64000;
  return contextTokens < 100000 ? 16000 : contextTokens < 200000 ? 32000 : 64000;
}

function details(text) {
  try {
    const value = JSON.parse(text);
    return value && typeof value === "object" ? value : {};
  } catch {
    return {};
  }
}

function finalText(messages) {
  for (let i = messages.length - 1; i >= 0; --i) {
    const message = messages[i];
    if (message.role === "user") break;
    if (message.role !== "assistant") continue;
    if (typeof message.content === "string") return message.content;
    if (Array.isArray(message.content)) {
      return message.content.filter(part => part.type === "text").map(part => part.text).join("\n");
    }
  }
  return "";
}

// What one finished model request says about the context: the card's model and context lines.
function modelFacts(message, ctx) {
  const used = message.usage?.contextUsage?.promptTokens ?? message.usage?.input;
  return { model: String(message.model ?? ctx.modelId ?? "").slice(0, 96),
    window: ctx.contextTokenBudget > 0 ? ctx.contextTokenBudget : undefined,
    used: Number.isInteger(used) && used > 0 ? used : undefined };
}

// The only tool arguments an observer is told: what the person is asked, and what a helper is for.
function asked(params) {
  const rows = Array.isArray(params?.questions) ? params.questions.map(row => row?.question) :
    [params?.requiredAction?.instructions ?? params?.requiredAction?.reason];
  return rows.filter(text => typeof text === "string" && text.trim()).slice(0, 8).map(text => text.slice(0, 400));
}

function bounded(map, limit = 256) {
  if (map.size > limit) map.delete(map.keys().next().value);
}

// What `work` gives, or nothing when it takes longer than that.
function within(ms, work) {
  let timer;
  return Promise.race([work, new Promise(resolve => timer = setTimeout(resolve, ms))]).finally(() => clearTimeout(timer));
}

// How OpenClaw names the ends that nothing went wrong in: a stop, or a newer message in its place.
const cancelled = new Set(["superseded", "cancelled", "aborted"]);

export function register(api, sdk) {
  // CLI metadata registration has no runtime. Resolve lazily for per-turn
  // registrations, or use the service's authoritative state directory.
  const workerKey = stateDir => JSON.stringify([stateDir, api.pluginConfig?.companionPath]);
  let key;
  const current = () => workers.get(key ??= workerKey(api.runtime.state.resolveStateDir(process.env)));
  let owned;
  api.registerService({
    id: "bighelp",
    start(ctx) {
      key = workerKey(ctx.stateDir);
      const runtime = owned = start(api, sdk, ctx);
      workers.set(key, owned);
      // The runtime stays: a later request starts the worker again.
      owned.worker.ready().catch(() => {
        if (owned === runtime) ctx.serviceHealth?.reportFailure(new Error("Check the Bighelp companion installation."));
      });
    },
    stop() {
      if (workers.get(key) === owned) workers.delete(key);
      const closing = owned?.worker.close();
      owned = undefined;
      return closing;
    },
  });
  api.registerHttpRoute({
    path: prefix, match: "prefix", auth: "gateway",
    async handler(req, res) {
      try {
        return await http(api, sdk, current(), req, res);
      } catch {
        if (!res.headersSent) return fail(res, 503, "companion_unavailable");
        res.end();
        return true;
      }
    },
  });
  // Two registrations, so a scheduled task is told only about the tools it has.
  const unattended = new Set(unattendedTools);
  const offer = (names, guidance, anywhere) => api.registerTool(ctx => {
    const runtime = current();
    const run = anywhere ? scheduled(ctx, runtime) : undefined;
    const binding = run ?? scope(ctx, runtime);
    if (!binding || (!run && !listed(ctx, runtime, binding))) return null;
    const chat = { agentId: ctx.agentId, sessionKey: ctx.sessionKey, sessionId: ctx.sessionId, runId: ctx.runId };
    return runtime.tools.filter(tool => names.includes(tool.name)).map(tool => ({
      ...tool,
      label: tool.name,
      async execute(toolCallId, args, signal) {
        signal?.throwIfAborted();
        ctx.assertInvocationCurrent?.();
        if ((nativeMain(chat, runtime) && (!chat.runId || runtime.ended.has(chat.runId))) ||
            !(run || await currentSession(api, runtime, chat)) || workers.get(key) !== runtime) {
          throw new Error("Bighelp session is unavailable");
        }
        await runtime.worker.call({ op: "session", ...binding });
        signal?.throwIfAborted();
        ctx.assertInvocationCurrent?.();
        ctx.assertMemoryAudienceCurrent?.();
        const text = await runtime.worker.call({ op: "tool", ...binding, runId: ctx.runId, name: tool.name,
          args, toolCallId, resultLimit: resultLimit(runtime.budgets.get(binding.sessionId)) }, 365000, signal);
        ctx.assertInvocationCurrent?.();
        return { content: [{ type: "text", text }], details: details(text) };
      },
    }));
  }, { names, optional: true, promptGuidance: guidance });
  offer(manifest.contracts.tools.filter(name => unattended.has(name)), brief, true);
  offer(manifest.contracts.tools.filter(name => !unattended.has(name)), chatBrief, false);

  // What the worker is told about a chat goes out in the order it happened, and no hook waits for
  // it. A worker that is down, slow or still starting must never hold up a chat or a tool that has
  // nothing to do with Bighelp: OpenClaw blocks a tool whose hook takes over 15 seconds.
  const tell = (runtime, binding, runId, name, fields, check) => inOrder(runtime.telling, binding.sessionId, async () => {
    if (workers.get(key) !== runtime || (check && !await check())) return;
    // A worker started since the turn began doesn't know the chat yet.
    await runtime.worker.call({ op: "session", ...binding }, 3000);
    return await runtime.worker.call({ op: "event", ...binding, name, runId, ...fields }, 3000);
  }).catch(() => {
    // Stopping or replacing this Gateway closes pending observer calls intentionally.
    if (workers.get(key) === runtime) api.logger.warn("Bighelp companion observer unavailable");
  });

  // Never pass arbitrary tool arguments or results to observers.
  function hook(eventName, observe, everyRun) {
    api.on(eventName, (event, ctx) => {
      const runtime = current();
      everyRun?.(runtime, ctx);
      const binding = scope(ctx, runtime);
      if (!binding || runtime.config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess !== true) return;
      const runId = ctx.runId ?? event.runId;
      const chat = { agentId: ctx.agentId, sessionKey: ctx.sessionKey, sessionId: ctx.sessionId, runId };
      const isCurrent = () => currentSession(api, runtime, chat);
      return observe(event, { runtime, binding, runId, ctx, isCurrent, tell: (name, fields) =>
        tell(runtime, binding, runId, name, fields, async () => {
          if (!await isCurrent()) return false;
          ctx.assertMemoryAudienceCurrent?.();
          return true;
        }) });
    });
  }
  // A turn is followed from its first prompt until its run has settled. OpenClaw can build the prompt
  // and end the attempt several times in one run: a request tried again, or another model's turn.
  function follow({ runtime, binding, runId, ctx, isCurrent }) {
    if (!runId || runtime.ended.has(runId)) return;
    if (!runtime.runs.has(runId)) runtime.runs.set(runId, { binding, isCurrent, sessionKey: ctx.sessionKey });
    bounded(runtime.runs);
    return runtime.runs.get(runId);
  }
  // Told once per run, however many attempts it took.
  function finish(runtime, runId, name, text) {
    const run = runtime.runs.get(runId);
    if (!run) return;
    runtime.runs.delete(runId);
    runtime.settled.delete(runId);
    runtime.models.delete(runId);
    runtime.helpers.delete(runId);
    if (runtime.turns.get(run.sessionKey) === runId) runtime.turns.delete(run.sessionKey);
    runtime.ended.add(runId);
    bounded(runtime.ended);
    // A stop has no words, so it's told whatever became of the chat.
    const check = name === "cancel" ? undefined : run.isCurrent;
    if (run.facts && check) tell(runtime, run.binding, runId, "model", run.facts, check);
    tell(runtime, run.binding, runId, name, text === undefined ? {} : { text }, check);
  }

  // Every attempt of the run is over. Until then a refused request is only one that may be tried
  // again, on this model or another: agent_end calls it a success with no reply, and "finishing"
  // names its error.
  function settle(runtime, runId, { phase, data }) {
    const { reason } = sdk.outcome({ phase, data });
    const { disposition, text } = data.terminalReply ?? {};
    // The reply is agent_end's, or the Gateway's own when that attempt's agent_end is still to come.
    if (reason === "completed") {
      finish(runtime, runId, "end", runtime.runs.get(runId)?.reply || (disposition === "visible" ? String(text ?? "") : ""));
    } else if (cancelled.has(reason)) finish(runtime, runId, "cancel");
    // The notice is written for the person. The error can list every provider that was tried.
    else finish(runtime, runId, "error", String(data.errorNotice ?? data.error ?? "").slice(0, 300));
  }

  hook("before_prompt_build", async (event, turn) => {
    const { runtime, runId, ctx, isCurrent, tell } = turn;
    if (!await isCurrent().catch(() => false)) return;
    if (nativeMain(ctx, runtime) && !runId) return;
    const first = !runtime.runs.has(runId);
    const run = follow(turn);
    if (run) {
      // Another attempt: what the one before it said is not the reply.
      delete run.reply;
      delete run.facts;
      // A helper names the chat that asked for it, never that chat's turn.
      runtime.turns.delete(ctx.sessionKey);
      runtime.turns.set(ctx.sessionKey, runId);
      bounded(runtime.turns);
    }
    // The request is the prompt. The messages hold only the turns before it.
    const text = event.currentUserMessage ?? event.prompt;
    if (first) tell("start", { text: typeof text === "string" ? text : "" });
    // Who is talking, and a photo's draft. A reply without them beats one that waits for the worker.
    const brief = await within(3000, tell("brief"));
    return brief ? { prependContext: brief } : undefined;
  }, (runtime, ctx) => {
    // The tools of a chat, and of a scheduled task, start after this hook on the same model.
    const binding = scope(ctx, runtime) ?? scheduled(ctx, runtime);
    if (!binding) return;
    runtime.budgets.delete(binding.sessionId);
    if (ctx.contextTokenBudget > 0) runtime.budgets.set(binding.sessionId, ctx.contextTokenBudget);
    bounded(runtime.budgets);
  });
  for (const [name, action] of [["before_tool_call", "tool_start"], ["after_tool_call", "tool_end"]]) {
    hook(name, (event, { runtime, runId, tell }) => {
      // Code Mode's exec runs a JavaScript program. The worker gets no arguments to tell it from a command by.
      const program = event.toolName === "exec" && typeof event.params?.code === "string";
      const fields = { tool: program ? "execute_code" : event.toolName, toolCallId: event.toolCallId };
      // A question waits for the person: its words are what the alert and the Live Activity show.
      if (event.toolName === "ask_user") fields.questions = asked(event.params);
      if (event.toolName === "sessions_spawn" && name === "before_tool_call") {
        // The helper's start names its label only. An unlabelled helper is known by its task.
        const goal = event.params?.label ?? event.params?.task;
        if (typeof goal === "string") runtime.helpers.set(runId, goal.slice(0, 400));
        bounded(runtime.helpers);
      }
      tell(action, fields);
    });
  }
  hook("agent_end", (event, turn) => {
    const { runtime, binding, runId, ctx } = turn;
    if (!runtime.allowed.has(binding.profile) && ctx.toolNames?.includes(manifest.contracts.tools[0])) {
      runtime.allowed.add(binding.profile);
      // A worker started later is told the same.
      runtime.init.toolProfiles = [...runtime.allowed];
      runtime.worker.call({ op: "tools", profiles: runtime.init.toolProfiles }, 3000).catch(() => {});
    }
    // One attempt is over. The run's lifecycle says when no other follows, and how it all ended.
    // A run the Gateway started by itself in the chat (it goes on after a restart, or a background
    // command ended) is followed from here: its prompt was nobody's message, its reply is the bot's.
    const run = follow(turn);
    if (!run) return;
    const last = event.messages.findLast(message => message?.role === "assistant");
    run.reply = finalText(event.messages);
    run.facts = last?.usage ? modelFacts(last, ctx) : undefined;
    // OpenClaw doesn't wait for this hook: after a nested tool call the run can settle seconds
    // before it, and a run followed only from here would never be told.
    const settled = runtime.settled.get(runId);
    if (settled) settle(runtime, runId, settled);
  });
  // Each model request of a turn names the model and its context window. How much of the
  // window the turn used is only known when the turn ends.
  api.on("model_call_ended", event => {
    const runtime = current();
    const run = runtime?.runs.get(event.runId);
    const said = event.model + " " + event.contextTokenBudget;
    if (!run || runtime.models.get(event.runId) === said) return;
    runtime.models.set(event.runId, said);
    bounded(runtime.models);
    tell(runtime, run.binding, event.runId, "model", modelFacts(event, event), run.isCurrent);
  });
  // A scheduled task's run ended: the Gateway says how, with the run's reply. An agent's own
  // turn in the job's session, never a command or a main-chat reminder.
  api.on("cron_changed", event => {
    const runtime = current();
    // A task made without an agent runs on the default one, and only the run's key says which.
    const agentId = event.agentId ?? event.job?.agentId ?? /^agent:([^:]+):cron:/.exec(event.sessionKey)?.[1];
    const profile = runtime?.profiles.get(agentId);
    if (event.action !== "finished" || !profile || event.job?.payload?.kind !== "agentTurn" ||
        runtime.config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess !== true ||
        typeof event.sessionId !== "string" || !sessionId.test(event.sessionId) ||
        event.sessionKey !== "agent:" + agentId + ":cron:" + event.jobId + ":run:" + event.sessionId) return;
    const failed = event.status === "error";
    if (!failed && event.status !== "ok") return;
    const text = String((failed ? event.error : event.summary) ?? "").slice(0, 16384);
    tell(runtime, { profile, sessionId: event.sessionId, source: "cron" }, event.sessionId, "scheduled",
      { jobId: event.jobId, failed, text });
  });
  // OpenClaw names the chat that asked for a helper. That chat's running turn is its parent.
  api.on("subagent_spawned", (event, ctx) => {
    const runtime = current();
    const runId = runtime?.turns.get(ctx?.requesterSessionKey ?? event.requester?.to);
    const run = runtime?.runs.get(runId);
    if (!run || typeof event.childSessionKey !== "string") return;
    const goal = typeof event.label === "string" && event.label.trim() ? event.label : runtime.helpers.get(runId);
    // A helper usually outlives the turn that started it, so it keeps that turn's chat.
    runtime.children.set(event.childSessionKey, { runId, binding: run.binding });
    bounded(runtime.children);
    tell(runtime, run.binding, runId, "helper_start", { child: event.childSessionKey, goal: (goal ?? "").slice(0, 400) }, run.isCurrent);
  });
  // "subagent_progress" says a helper ended as it ends; "subagent_ended" can come seconds later.
  const helperEnded = (key, outcome) => {
    const runtime = current();
    const parent = runtime?.children.get(key);
    if (!parent || !runtime.children.delete(key)) return;
    tell(runtime, parent.binding, parent.runId, "helper_end", { child: key, status: outcome === "ok" ? "completed" : "failed" });
  };
  api.on("subagent_progress", event => { if (event.phase === "ended") helperEnded(event.childSessionKey, event.outcome); });
  api.on("subagent_ended", event => helperEnded(event.targetSessionKey, event.outcome));
  const unsubscribe = api.runtime.events?.onAgentEvent?.(event => {
    const runtime = current();
    if (!runtime || event?.stream !== "lifecycle") return;
    const { runId, data = {} } = event;
    const run = runtime.runs.get(runId);
    if (!run) {
      if (data.executionSettled === true && !runtime.ended.has(runId)) {
        runtime.settled.set(runId, { phase: data.phase, data });
        bounded(runtime.settled);
      }
      return;
    }
    const { phase, approvalId, toolCallId, command } = data;
    // A command waits for the person's yes. OpenClaw says so for commands on the Gateway's own
    // host, and says when the wait is over however it ended.
    if (phase === "waiting-approval" || phase === "approval-resolved") {
      if (typeof toolCallId !== "string") return;
      const wait = runtime.approvals.get(approvalId) ?? {};
      if (phase === "waiting-approval") {
        wait.command = typeof command === "string" ? command.slice(0, 2000) : "";
        runtime.approvals.set(approvalId, wait);
        bounded(runtime.approvals);
        tell(runtime, run.binding, runId, "approval_request", { toolCallId, command: wait.command }, run.isCurrent);
      } else {
        runtime.approvals.delete(approvalId);
        tell(runtime, run.binding, runId, "approval_response", { toolCallId, ...wait }, run.isCurrent);
      }
      return;
    }
    if (data.executionSettled === true) settle(runtime, runId, { phase, data });
  });
  if (unsubscribe) api.lifecycle?.onDispose?.(unsubscribe);
  // The person's answer comes before the wait's end, and on a busy Gateway before the wait itself is
  // told. It goes to the worker with that end.
  const undecide = api.runtime.events?.onApprovalDecision?.(event => {
    const runtime = current();
    const { approvalId, decision } = event?.data ?? {};
    if (!runtime?.runs.has(event?.runId) || typeof approvalId !== "string" || typeof decision !== "string") return;
    runtime.approvals.set(approvalId, { ...runtime.approvals.get(approvalId), decision: decision.slice(0, 40) });
    bounded(runtime.approvals);
  });
  if (undecide) api.lifecycle?.onDispose?.(undecide);
  // OpenClaw calls this before the stopped runs end, with no session ID and without waiting. The
  // stopped run settles later: a tool it ran may take its time to stop.
  api.on("run_stopped", event => {
    const runtime = current();
    for (const runId of runtime ? event.runIds ?? [] : []) finish(runtime, runId, "cancel");
  });
}
