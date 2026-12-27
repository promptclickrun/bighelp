import { registerSubscriptions } from "./subscriptions.mjs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { constants } from "node:fs";
import { basename, dirname, join } from "node:path";
import { createHash } from "node:crypto";

// Archives are restricted to siblings of the active, Gateway-selected rolling
// file. No client-supplied path is ever opened. Every page checks the inode.
const family = /^openclaw-\d{4}-\d{2}-\d{2}\.log$/;
function requireValue(condition) { if (!condition) throw new Error("invalid request"); }

export async function archives(params, { activePath, current, redact }) {
  const root = await realpath(dirname(activePath));
  requireValue(family.test(basename(activePath)) && root === dirname(activePath));
  const files = [];
  for (const name of (await readdir(root)).filter(name => family.test(name)).sort().reverse()) {
    current();
    if (files.length >= 366) break;
    const info = await lstat(join(root, name));
    if (!info.isFile() || info.nlink !== 1 || info.uid !== process.getuid?.()) continue;
    files.push({ name, size: info.size, id: createHash("sha256").update(name + ":" + info.dev + ":" + info.ino).digest("hex") });
  }
  if (params.action === "list") return { files };
  const selected = files.find(row => row.id === params.id);
  requireValue(params.action === "read" && selected && Number.isSafeInteger(params.offset) &&
    params.offset >= 0 && params.offset <= selected.size);
  const file = await open(join(root, selected.name), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = await file.stat();
    const digest = createHash("sha256").update(selected.name + ":" + info.dev + ":" + info.ino).digest("hex");
    requireValue(digest === selected.id && info.isFile() && info.nlink === 1 && info.size >= selected.size);
    const count = Math.min(196608, selected.size - params.offset);
    const buffer = Buffer.alloc(count + (params.offset ? 1 : 0));
    const result = await file.read(buffer, 0, buffer.length, params.offset ? params.offset - 1 : 0);
    requireValue(result.bytesRead === buffer.length && (!params.offset || buffer[0] === 10 || count === 0));
    const page = params.offset ? buffer.subarray(1) : buffer;
    const end = page.lastIndexOf(10) + 1;
    requireValue(end > 0 || count === 0 || selected.size === count + params.offset);
    const lines = [];
    let consumed = 0;
    // Only structured log fields reach the wire. Never forward raw context,
    // attachments, request bodies, multiline dumps or uninterpreted log lines.
    for (const line of page.toString("utf8", 0, end).split("\n")) {
      if (consumed >= end || lines.length >= 500) break;
      consumed += Buffer.byteLength(line) + 1;
      if (line.length > 32768) continue;
      let record;
      try { record = JSON.parse(line); } catch { continue; }
      const meta = record?._meta;
      const time = record?.time ?? meta?.date;
      const level = meta?.logLevelName ?? record?.level;
      const text = record?.message ?? record?.[1] ?? record?.[0];
      if (typeof text !== "string" || typeof time !== "string" || !Number.isFinite(Date.parse(time)) ||
          !/^(trace|debug|info|warn|warning|error|fatal|critical)$/i.test(level)) continue;
      let name = meta?.name;
      if (typeof name === "string" && name.startsWith("{")) {
        try { const n = JSON.parse(name); name = n.subsystem ?? n.module; } catch { name = undefined; }
      }
      if (!/^[A-Za-z0-9_./-]{1,128}$/.test(name ?? "")) name = "openclaw";
      if (/-----BEGIN|-----END|\r|\n|^\s*[{[]/.test(text)) continue;
      lines.push(JSON.stringify({ time: new Date(time).toISOString(), message: redact(text),
        _meta: { name: redact(name), logLevelName: level.toUpperCase() } }));
    }
    current();
    return { id: selected.id, offset: params.offset, next: params.offset + consumed,
      end: params.offset + consumed >= selected.size || !consumed, lines };
  } finally { await file.close(); }
}

export function registerAdministration(api, sdk) {
  registerSubscriptions(api, sdk);
  api.registerGatewayMethod("bighelp.logs", async ({ client, params, respond }) => {
    const auth = sdk.authority();
    try {
      requireValue(client?.connId && !client.internal?.syntheticClient && client.connect?.role === "operator" &&
        auth?.scopes?.includes("operator.admin") && !auth.personProfileId && !auth.requiredGrantPluginId &&
        auth.attributionProfileId === "gateway-owner" && api.config.gateway?.auth?.mode === "token");
      await auth.revalidate();
      const active = await sdk.dispatch("logs.tail", { limit: 1, maxBytes: 4096 });
      requireValue(active?.ok);
      const log = sdk.redact ?? (await import("openclaw/plugin-sdk/logging-core")).redactSensitiveText;
      const page = await archives(params, { activePath: active.payload.file, current: () => auth.assertCurrent(),
        redact: text => log(text, { mode: "tools" }) });
      auth.assertCurrent();
      return respond(true, page);
    } catch {
      return respond(false, undefined, { code: "UNAVAILABLE", message: "Reopen the Gateway logs." });
    }
  }, { scope: "operator.admin" });
}
