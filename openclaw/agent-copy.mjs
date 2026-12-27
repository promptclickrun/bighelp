import { randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readdir, realpath, rename, rm } from "node:fs/promises";
import { join, resolve } from "node:path";
import { isDeepStrictEqual } from "node:util";

const id = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const ensure = value => { if (!value) throw Error("Copy precondition failed"); };

export async function copySkills(source, destination, current) {
  ensure(source !== destination && await realpath(source) === source && await realpath(destination) === destination);
  const skills = join(source, "skills");
  const entry = await lstat(skills).catch(error => { if (error.code !== "ENOENT") throw error; });
  if (!entry) return;
  ensure(entry.isDirectory());
  const target = join(destination, "skills");
  const stage = join(destination, ".skills-" + randomUUID());
  let size = 0, count = 0;
  async function visit(from, to) {
    current();
    ensure(++count <= 10000 && await realpath(from) === from);
    const info = await lstat(from);
    if (info.isDirectory()) {
      await mkdir(to, { mode: 0o700 });
      for (const name of await readdir(from)) await visit(join(from, name), join(to, name));
    } else {
      ensure(info.isFile() && info.nlink === 1 && (size += info.size) <= 134217728);
      const input = await open(from, constants.O_RDONLY | constants.O_NOFOLLOW);
      try {
        const stat = await input.stat();
        ensure(stat.dev === info.dev && stat.ino === info.ino && stat.size === info.size);
        const output = await open(to, "wx", info.mode & 0o111 ? 0o700 : 0o600);
        try { await output.writeFile(await input.readFile()); } finally { await output.close(); }
      } finally { await input.close(); }
    }
  }
  try {
    await visit(skills, stage);
    current();
    await rename(stage, target); // never merge an existing nonempty directory
  } finally { await rm(stage, { force: true, recursive: true }); }
}

// SDK stores can include inherited profiles. Only the source's local store
// is eligible. Never put a key, token or credential identifier on the wire.
export async function copyCredentials(sdk, config, from, to, current) {
  const source = sdk.resolveAgentDir(config, from);
  const agentDir = sdk.resolveAgentDir(config, to);
  ensure(source !== agentDir && resolve(source) === await realpath(source));
  await mkdir(agentDir, { mode: 0o700, recursive: true });
  ensure(resolve(agentDir) === await realpath(agentDir));
  const store = await sdk.ensureAuthProfileStoreForLocalUpdateAsync(source);
  const entries = Object.entries(store.profiles);
  if (!entries.length) return;
  current();
  const result = await sdk.updateAuthProfileStoreWithLock({ agentDir, updater: target => {
    current();
    for (const [key, value] of entries) {
      ensure(!["__proto__", "constructor", "prototype"].includes(key));
      ensure(!Object.hasOwn(target.profiles, key) || isDeepStrictEqual(target.profiles[key], value));
      target.profiles[key] = structuredClone(value);
    }
    return true;
  } });
  ensure(result);
  const saved = await sdk.ensureAuthProfileStoreForLocalUpdateAsync(agentDir);
  ensure(entries.every(([key, value]) => isDeepStrictEqual(saved.profiles[key], value)));
}

export function visiblePrefix(rows, through) {
  const index = through === undefined ? rows.length - 1 : rows.findIndex(r => r.entryId === through);
  ensure(index >= 0 || through === undefined);
  const messages = [];
  for (const { message } of rows.slice(0, index + 1)) {
    if (message.role !== "user" && message.role !== "assistant") continue;
    const content = Array.isArray(message.content) ?
      message.content.filter(p => p.type === "text" || p.type === "image") : message.content;
    if (!content?.length) continue;
    const { role, timestamp, api, model, provider, stopReason } = message;
    messages.push({ message: { role, timestamp, content, ...(role === "assistant" ?
      { api, model, provider, stopReason: stopReason === "toolUse" ? "stop" : stopReason } : {}) } });
  }
  return messages;
}

export function registerAgentCopy(api, sdk) {
  for (const method of ["bighelp.clone", "bighelp.checkpoint"]) {
    if (method === "bighelp.checkpoint" && api.config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess !== true) continue;
    const scope = method === "bighelp.clone" ? "operator.admin" : "operator.write";
    api.registerGatewayMethod(method, async ({ client, params, respond }) => {
      try {
        const auth = sdk.authority();
        const config = api.config;
        ensure(client?.connId && !client.internal?.syntheticClient && client.connect?.role === "operator" &&
          !auth?.personProfileId && !auth?.requiredGrantPluginId && auth?.attributionProfileId === "gateway-owner" &&
          config.gateway?.auth?.mode === "token" && (auth.scopes.includes("operator.admin") ||
            (scope === "operator.write" && auth.scopes.includes("operator.read") && auth.scopes.includes("operator.write"))));
        await auth.revalidate();
        const current = () => auth.assertCurrent();
        const call = async (name, fields) => {
          current();
          const reply = await sdk.dispatch(name, fields, { timeoutMs: 20000 });
          current();
          ensure(reply?.ok);
          return reply.payload;
        };
        const { source, destination, history, credentials, skills } = params;
        ensure(typeof source === "string" && id.test(source));
        const roster = await call("agents.list", {});
        ensure(roster.agents.some(row => row.id === source));
        const copy = async (key, physical, to, through, title) => {
          ensure(config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess === true);
          const { session: row } = await call("sessions.describe", { key });
          ensure(row?.sessionId === physical && row.agentId === source && row.key === key &&
            row.kind === "direct" && !row.incognito && !row.hasActiveRun && !row.spawnedBy &&
            !row.archivedAt && (row.createdVia === "operator" || key.startsWith("agent:" + source + ":bighelp:")));
          const { session } = api.runtime.agent;
          const identity = (agentId, sessionKey, sessionId) => ({ agentId, sessionKey, sessionId,
            storePath: session.resolveStorePath(config.session?.store, { agentId }) });
          const from = identity(source, key, physical);
          const entry = await session.getSessionEntryAsync({ ...from, readConsistency: "latest" });
          ensure(sdk.eligible(entry, physical));
          const messages = visiblePrefix(await sdk.readVisibleSessionTranscriptMessageEntries(from), through);
          if (!messages.length && through === undefined) return;
          ensure(messages.length);
          const newKey = "agent:" + to + ":bighelp:" + randomUUID();
          const child = await call("sessions.create", { key: newKey, agentId: to,
            displayName: (title || row.displayName || "Copy").slice(0, 500) });
          ensure(child.ok && child.key === newKey && child.sessionId && child.sessionId !== physical);
          const target = identity(to, newKey, child.sessionId);
          try {
            current();
            const saved = await sdk.appendSessionTranscriptMessagesByIdentity({ ...target, messages });
            ensure(saved.length === messages.length && saved.every(r => r.appended));
            current();
            return { key: newKey, sessionId: child.sessionId };
          } catch (error) {
            await call("sessions.delete", { key: newKey, expectedSessionId: child.sessionId, deleteTranscript: true });
            throw error;
          }
        };
        if (method === "bighelp.checkpoint") {
          ensure(typeof params.entry === "string" && params.entry && typeof params.key === "string" &&
            typeof params.sessionId === "string" && typeof params.title === "string");
          return respond(true, await copy(params.key, params.sessionId, source, params.entry, params.title));
        }
        ensure(typeof destination === "string" && id.test(destination) && destination !== source &&
          !roster.agents.some(row => row.id === destination) && [history, credentials, skills].every(x => typeof x === "boolean"));
        if (history) ensure(config.plugins?.entries?.bighelp?.hooks?.allowConversationAccess === true);
        const created = await call("agents.create", { name: destination, agentId: destination, onboarding: false });
        ensure(created.ok && created.agentId === destination && typeof created.workspace === "string");
        if (skills) await copySkills(resolve(api.runtime.agent.resolveAgentWorkspaceDir(config, source)),
          resolve(created.workspace), current);
        if (credentials) await copyCredentials(sdk, config, source, destination, current);
        if (history) {
          let offset = 0;
          do {
            const page = await call("sessions.list", { agentId: source, offset, limit: 100 });
            for (const row of page.sessions) {
              if (row.agentId !== source || row.kind !== "direct" || row.incognito || row.spawnedBy ||
                  row.archivedAt || !(row.createdVia === "operator" || row.key.startsWith("agent:" + source + ":bighelp:"))) continue;
              await copy(row.key, row.sessionId, destination);
            }
            if (!page.hasMore) break;
            ensure(page.nextOffset > offset);
            offset = page.nextOffset;
          } while (true);
        }
        current();
        respond(true, { ok: true, agentId: destination, workspace: created.workspace, skills, credentials, history });
      } catch {
        respond(false, undefined, { code: "INVALID_REQUEST", message: "Agent copy could not be confirmed. Refresh before retrying." });
      }
    }, { scope });
  }
}
