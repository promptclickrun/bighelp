import { DatabaseSync } from "node:sqlite";
import { lstatSync, mkdirSync, realpathSync } from "node:fs";
import { join, resolve } from "node:path";

const capacities = new Map([
  ["display", 96 * 1024], ["avatar", 2800000], ["personalities", 1048576],
  ["projects", 1048576], ["voice", 8192],
]);

// Store only Bighelp preferences, outside all model-readable workspaces. The
// revision belongs to the Gateway, so a stale device can't overwrite a save.
export function preferences(directory, { agent, item, revision, value }) {
  if (!capacities.has(item) || !/^[a-z0-9][a-z0-9_-]{0,63}$/.test(agent)) throw Error();
  mkdirSync(directory, { mode: 0o700, recursive: true });
  const dir = lstatSync(directory);
  if (!dir.isDirectory() || dir.uid !== process.getuid() || dir.mode & 0o077) throw Error();
  const file = join(directory, "preferences.sqlite");
  const existing = lstatSync(file, { throwIfNoEntry: false });
  if (existing && (!existing.isFile() || existing.nlink !== 1 || existing.uid !== process.getuid())) throw Error();
  const db = new DatabaseSync(file);
  try {
    db.exec(`PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 1000;
      CREATE TABLE IF NOT EXISTS items (agent TEXT, item TEXT, revision INTEGER, data TEXT,
        PRIMARY KEY (agent,item)); BEGIN IMMEDIATE`);
    const get = db.prepare("SELECT revision,data FROM items WHERE agent=? AND item=?");
    const row = get.get(agent, item);
    const current = row?.revision ?? 0;
    if (value !== undefined) {
      if (!value || Object.getPrototypeOf(value) !== Object.prototype && Object.getPrototypeOf(value) !== null ||
          !Number.isSafeInteger(revision) || revision < 0) throw Error();
      if (current !== revision) return { conflict: true };
      const data = JSON.stringify(value);
      if (Buffer.byteLength(data) > capacities.get(item)) throw Error();
      db.prepare("INSERT OR REPLACE INTO items VALUES (?,?,?,?)").run(agent, item, current + 1, data);
      db.exec("COMMIT");
      return { revision: current + 1 };
    }
    const result = { revision: current, value: row ? JSON.parse(row.data) : null };
    if (item === "display") {
      const avatar = get.get(agent, "avatar");
      if (avatar) result.hasAvatar = JSON.parse(avatar.data).found === true;
    }
    return result;
  } finally { db.close(); }
}

export function registerPreferences(api, sdk) {
  api.registerGatewayMethod("bighelp.preferences", async ({ client, params, respond }) => {
    try {
      const auth = sdk.authority();
      if (!client?.connId || client.internal?.syntheticClient || client.connect?.role !== "operator" ||
          auth?.personProfileId || auth?.requiredGrantPluginId || auth?.attributionProfileId !== "gateway-owner" ||
          api.config.gateway?.auth?.mode !== "token" || !auth.scopes.includes("operator.admin") &&
          !(auth.scopes.includes("operator.read") && auth.scopes.includes("operator.write"))) throw Error();
      const roster = await sdk.dispatch("agents.list", {});
      if (!roster?.ok || !roster.payload.agents.some(row => row.id === params.agent)) throw Error();
      const directory = join(realpathSync(api.runtime.state.resolveStateDir(process.env)), "bighelp-preferences");
      for (const { id } of roster.payload.agents) {
        const path = resolve(api.runtime.agent.resolveAgentWorkspaceDir(api.config, id));
        let workspace;
        try { workspace = realpathSync(path); } catch (error) {
          if (error.code !== "ENOENT") throw error;
          workspace = path;
        }
        if (workspace === "/" || workspace === directory || directory.startsWith(workspace + "/") ||
            workspace.startsWith(directory + "/")) throw Error();
      }
      await auth.revalidate();
      auth.assertCurrent();
      respond(true, preferences(directory, params));
    } catch {
      respond(false, undefined, { code: "INVALID_REQUEST", message: "Cannot access this agent’s preferences." });
    }
  }, { scope: "operator.write" });
}
