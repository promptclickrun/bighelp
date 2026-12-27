import { readFileSync } from "node:fs";
import { join } from "node:path";
import { Companion } from "./companion/client.mjs";

const manifest = JSON.parse(readFileSync(new URL("./openclaw.plugin.json", import.meta.url)));
const prefix = "/api/plugins/loopdy";
const profileName = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const sessionId = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/;
const chatName = /^(?:bot-chat|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/i;
const headers = new Set(["content-type", "accept-language", "if-match", "x-loopdy-request-id",
  "x-bighelp-features", "x-loopdy-upload-id", "x-loopdy-upload-offset", "x-loopdy-chunk-sha256"]);

// OpenClaw can prepare a fresh registration for each turn. Only the Gateway
// service owns the worker, which must also own outstanding phone requests.
const workers = globalThis[Symbol.for("bighelp.openclaw.workers.v1")] ??= new Map();

function scope(ctx, runtime) {
  if (!runtime || ctx.sandboxed || ctx.backgroundRun || ctx.readOnly || ctx.oneShotCliRun) return;
  const { agentId, sessionKey } = ctx;
  if (!runtime.profiles.has(agentId) || !sessionId.test(ctx.sessionId ?? "")) return;
  const base = "agent:" + agentId + ":bighelp:";
  if (!sessionKey?.startsWith(base) || !chatName.test(sessionKey.slice(base.length))) return;
  return { profile: runtime.profiles.get(agentId), sessionId: ctx.sessionId };
}

function start(api, sdk, { stateDir, config }) {
  const options = api.pluginConfig;
  if (!options?.companionPath || config.gateway?.auth?.mode !== "token") {
    throw new Error("Configure a Bighelp companion and a personal token Gateway.");
  }
  const primary = sdk.resolveDefaultAgentId(config);
  if (!profileName.test(primary)) throw new Error("Unsupported primary Bighelp agent.");
  const profiles = new Map();
  const paths = Object.create(null);
  for (const agentId of sdk.listAgentIds(config)) {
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
  const worker = new Companion(options, join(stateDir, "bighelp", primary));
  const runtime = { worker, profiles, config, tools: [] };
  runtime.ready = worker.call({ op: "init", profiles: paths, defaultProfile: "default",
    allowWorkspaceWrites: options.allowWorkspaceWrites === true }).then(({ tools }) => {
    const names = new Set(tools.map(tool => tool.name));
    if (names.size !== manifest.contracts.tools.length ||
        manifest.contracts.tools.some(name => !names.has(name))) {
      throw new Error("Unexpected Bighelp plugin tools");
    }
    runtime.tools = tools;
    return runtime;
  });
  return runtime;
}

function fail(res, status, code) {
  res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
  res.end(JSON.stringify({ error: { code, message: "Bighelp could not complete this request." } }));
  return true;
}

async function bindHttp(runtime, api, sdk, path, body, authority) {
  let fields;
  try {
    fields = JSON.parse(body.toString("utf8"));
  } catch {
    return false;
  }
  if (!fields || typeof fields !== "object") return false;
  const profile = fields.agentId ?? fields.profile;
  const agentId = [...runtime.profiles].find(([, value]) => value === profile)?.[0];
  const id = fields.sessionId ?? fields.storedId;
  if (!agentId || typeof id !== "string" || !sessionId.test(id)) return false;
  const { session } = api.runtime.agent;
  const storePath = session.resolveStorePath(runtime.config.session?.store, { agentId });
  const lookup = { agentId, storePath, sessionId: id };
  const row = await session.getSessionEntryByIdAsync(lookup);
  if (row?.entry?.sessionId !== id || !scope({ ...lookup, sessionKey: row.sessionKey }, runtime)) return false;
  const binding = { op: "session", profile, sessionId: id };
  if (path.endsWith("/attachments/resolve") || path.endsWith("/voice/offer")) {
    if (runtime.config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess !== true) return false;
    const rows = await sdk.history({ agentId, storePath, sessionKey: row.sessionKey, limit: 50 });
    const current = await session.getSessionEntryAsync({ agentId, storePath, sessionKey: row.sessionKey });
    if (current?.sessionId !== id) return false;
    binding.history = rows.map(({ role, text }) => ({ role, content: text.slice(0, 16384) }));
  }
  authority.assertCurrent(authority.requiredGrantPluginId);
  await runtime.worker.call(binding);
  return true;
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
  if (!path.startsWith(prefix + "/") || !/^[a-zA-Z0-9._/-]+$/.test(path) || path.includes("..")) {
    return fail(res, 404, "route_not_found");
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
  await runtime.ready;
  await authority.revalidate(authority.requiredGrantPluginId);
  const sessionPost = req.method === "POST" &&
    /\/(?:device-tools\/connect|people\/speaking|attachments\/resolve|voice\/offer)$/.test(path);
  const sessionNotice = ["PUT", "POST"].includes(req.method) &&
    /\/notifications\/enrollments\/[^/]+\/(?:sessions|work|live-activities\/[^/]+)$/.test(path);
  if (sessionPost || sessionNotice) {
    if (!await bindHttp(runtime, api, sdk, path, body, authority)) {
      return fail(res, 404, "session_not_found");
    }
  }
  authority.assertCurrent(authority.requiredGrantPluginId);
  const reply = await runtime.worker.call({ op: "http", method: req.method, path: req.url,
    headers: forwarded, body: body.toString("base64") });
  authority.assertCurrent(authority.requiredGrantPluginId);
  res.setHeader("cache-control", "no-store");
  for (const key of ["content-type", "etag", "x-loopdy-request-id"]) {
    if (reply.headers[key]) res.setHeader(key, reply.headers[key]);
  }
  res.statusCode = reply.status;
  res.end(Buffer.from(reply.body, "base64"));
  return true;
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

export function register(api, sdk) {
  const key = api.pluginConfig?.companionPath;
  let owned;
  api.registerService({
    id: "bighelp",
    start(ctx) {
      owned = start(api, sdk, ctx);
      const current = owned;
      workers.set(key, current);
      current.ready.catch(() => {
        if (workers.get(key) === current) workers.delete(key);
        current.worker.close();
        ctx.serviceHealth?.reportFailure(new Error("Check the Bighelp companion installation."));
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
        return await http(api, sdk, workers.get(key), req, res);
      } catch {
        if (!res.headersSent) return fail(res, 503, "companion_unavailable");
        res.end();
        return true;
      }
    },
  });
  api.registerTool(ctx => {
    const runtime = workers.get(key);
    const binding = scope(ctx, runtime);
    if (!binding) return null;
    return runtime.tools.map(tool => ({
      ...tool,
      label: tool.name,
      async execute(toolCallId, args, signal) {
        await runtime.worker.call({ op: "session", ...binding });
        signal?.throwIfAborted();
        ctx.assertInvocationCurrent?.();
        const text = await runtime.worker.call({ op: "tool", ...binding,
          runId: ctx.runId, name: tool.name, args, toolCallId }, 365000, signal);
        return { content: [{ type: "text", text }], details: JSON.parse(text) };
      },
    }));
  }, { names: manifest.contracts.tools, optional: true });

  // These observations must not fail a chat or an unrelated tool when the optional
  // companion is offline. Never pass arbitrary tool arguments or results to observers.
  function hook(eventName, observe) {
    api.on(eventName, async (event, ctx) => {
      const runtime = workers.get(key);
      const binding = scope(ctx, runtime);
      if (!binding) return;
      try {
        await runtime.ready;
        ctx.hookInvocation?.assertActive();
        await runtime.worker.call({ op: "session", ...binding }, 3000);
        const send = (name, fields) => runtime.worker.call({ op: "event", ...binding, name,
          runId: ctx.runId ?? event.runId, ...fields }, 3000);
        return await observe(event, send, ctx);
      } catch {
        api.logger.warn("Bighelp companion observer unavailable");
      }
    });
  }
  hook("before_prompt_build", async (event, send, ctx) => {
    const latest = event.messages?.findLast(message => message?.role === "user");
    const text = event.currentUserMessage ?? (typeof latest?.content === "string" ? latest.content : "");
    await send("start", { text });
    const brief = await send("brief");
    ctx.hookInvocation?.assertActive();
    return { prependContext: brief };
  });
  for (const [name, action] of [["before_tool_call", "tool_start"], ["after_tool_call", "tool_end"]]) {
    hook(name, async (event, send) => {
      await send(action, { tool: event.toolName, toolCallId: event.toolCallId });
    });
  }
  hook("agent_end", async (event, send) => {
    await send(event.success ? "end" : "error", { text: event.success ? finalText(event.messages) : "" });
  });
}
