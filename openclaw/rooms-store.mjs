// Durable room authority. Keep the event journal, its high-water mark, outstanding
// attempts and receipts in the same transaction. No provider calls inside it.
import { randomUUID } from "node:crypto";
import { lstatSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { isDeepStrictEqual } from "node:util";

export function requireRoom(condition) {
  if (!condition) throw new Error("Invalid or stale group operation");
}

export function identifier(value) {
  requireRoom(typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/.test(value));
  return value;
}

export function label(value) {
  requireRoom(typeof value === "string" && value.trim() && [...value].length <= 200 && !/\p{Cc}/u.test(value));
  return value;
}

export function message(text) {
  requireRoom(typeof text === "string" && text.trim() && Buffer.byteLength(text) <= 65536 &&
    !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/u.test(text));
  return text;
}

const limit = (value, max) => Number.isSafeInteger(value) && value >= 0 && value <= max;
const now = () => Date.now() / 1000;

export class RoomStore {
  constructor(directory, assertCurrent) {
    this.assertCurrent = assertCurrent;
    mkdirSync(directory, { mode: 0o700, recursive: true });
    const info = lstatSync(directory);
    requireRoom(info.isDirectory() && info.uid === process.getuid() && !(info.mode & 0o077));
    const file = join(directory, "rooms.sqlite3");
    const existing = lstatSync(file, { throwIfNoEntry: false });
    requireRoom(!existing || (existing.isFile() && existing.nlink === 1 && existing.uid === process.getuid()));
    this.db = new DatabaseSync(file);
    try {
      this.db.exec(`
        PRAGMA busy_timeout = 500;
        PRAGMA trusted_schema = OFF;
        CREATE TABLE IF NOT EXISTS authority (id INTEGER PRIMARY KEY, gateway TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS rooms (
          id TEXT PRIMARY KEY, revision INTEGER NOT NULL, updated REAL NOT NULL,
          disbanded INTEGER NOT NULL, document TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS journal (
          room TEXT NOT NULL, seq INTEGER NOT NULL, event_id TEXT NOT NULL, kind TEXT NOT NULL,
          event TEXT NOT NULL, PRIMARY KEY (room,seq), UNIQUE (room,event_id));
        CREATE TABLE IF NOT EXISTS receipts (
          room TEXT NOT NULL, nonce TEXT NOT NULL, fingerprint TEXT NOT NULL, result TEXT NOT NULL,
          PRIMARY KEY (room,nonce));
      `);
      this.db.prepare("INSERT OR IGNORE INTO authority VALUES (1,?)").run("openclaw:" + randomUUID());
      this.authority = this.db.prepare("SELECT gateway FROM authority WHERE id=1").get().gateway;
    } catch (error) {
      this.close();
      throw error;
    }
  }

  close() { this.db.close(); }

  read(id, includeDisbanded = false) {
    const row = this.db.prepare("SELECT document, disbanded FROM rooms WHERE id=?").get(identifier(id));
    requireRoom(row && (!row.disbanded || includeDisbanded));
    return JSON.parse(row.document);
  }

  list({ limit: count = 100, offset = 0, include_disbanded = false }) {
    requireRoom(limit(count, 500) && count > 0 && limit(offset, 1e7) && typeof include_disbanded === "boolean");
    const rows = this.db.prepare("SELECT document FROM rooms WHERE disbanded<=? ORDER BY rowid LIMIT ? OFFSET ?")
      .all(Number(include_disbanded), count + 1, offset);
    return { rooms: rows.slice(0, count).map(row => JSON.parse(row.document).room),
      next_offset: rows.length > count ? offset + count : null };
  }

  create({ room_id: id, name, members }, profiles) {
    identifier(id);
    label(name);
    requireRoom(Array.isArray(members) && members.length >= 2 && members.length <= 6);
    const normalized = members.map(row => {
      const { member_id, handle, profile, display_name, target } = row;
      requireRoom(profiles.has(profile) && target?.kind === "local" && target.profile === profile);
      const member = { member_id: identifier(member_id), handle: identifier(handle), profile,
        target: { kind: "local", profile } };
      if (display_name != null) member.display_name = label(display_name);
      return member;
    });
    for (const field of ["member_id", "handle", "profile"]) {
      requireRoom(new Set(normalized.map(member => member[field].toLowerCase())).size === members.length);
    }
    const created = now();
    const room = { room_id: id, name, members: normalized, authority_gateway_id: this.authority,
      authority_epoch: 1, revision: 1, latest_seq: 0, created_at: created, updated_at: created };
    const data = { room, originalName: name, context: { purpose: "", notes: "", routing: "everyone" }, tasks: [] };
    this.assertCurrent();
    this.db.prepare("INSERT OR IGNORE INTO rooms VALUES (?,1,?,0,?)").run(id, created, JSON.stringify(data));
    const current = this.read(id);
    requireRoom(current.originalName === name && isDeepStrictEqual(current.room.members, normalized));
    return current;
  }

  // Optimistic fence covers a service reload or another Gateway writer. A
  // late result cannot settle a different generation of the same attempt.
  write(data, change) {
    const room = data.room;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      this.assertCurrent();
      const revision = room.revision;
      const result = change();
      room.updated_at = Math.max(now(), room.updated_at);
      room.revision++;
      const saved = this.db.prepare("UPDATE rooms SET revision=?,updated=?,disbanded=?,document=? WHERE id=? AND revision=?")
        .run(room.revision, room.updated_at, Number(Boolean(room.disbanded_at)), JSON.stringify(data), room.room_id, revision);
      requireRoom(saved.changes === 1);
      this.db.exec("COMMIT");
      return result;
    } catch (error) {
      this.db.exec("ROLLBACK");
      throw error;
    }
  }

  event(data, kind, payload, { actor, id = randomUUID() } = {}) {
    const { room } = data;
    const event = { room_id: room.room_id, event_id: identifier(id), seq: ++room.latest_seq, kind,
      actor: actor ?? { kind: "gateway", id: this.authority }, authority_epoch: 1, created_at: now(), payload };
    this.db.prepare("INSERT INTO journal VALUES (?,?,?,?,?)")
      .run(room.room_id, event.seq, id, kind, JSON.stringify(event));
    return event;
  }

  receipt(id, nonce, fingerprint, result) {
    if (result) {
      this.db.prepare("INSERT INTO receipts VALUES (?,?,?,?)").run(id, nonce, fingerprint, JSON.stringify(result));
      return result;
    }
    const row = this.db.prepare("SELECT fingerprint,result FROM receipts WHERE room=? AND nonce=?").get(id, nonce);
    if (!row) return;
    requireRoom(row.fingerprint === fingerprint);
    return JSON.parse(row.result);
  }

  log({ room }, { since_seq: since = 0, limit: count = 16 }) {
    requireRoom(limit(since, room.latest_seq) && limit(count, 500) && count > 0);
    const events = [];
    let bytes = 0;
    const query = this.db.prepare("SELECT event FROM journal WHERE room=? AND seq>? AND seq<=? ORDER BY seq LIMIT ?");
    for (const row of query.iterate(room.room_id, since, room.latest_seq, count)) {
      bytes += Buffer.byteLength(row.event);
      if (bytes > 1024 * 1024 && events.length) break;
      events.push(JSON.parse(row.event));
    }
    const cursor = since + events.length;
    return { authority: { gateway_id: this.authority, epoch: 1 }, events, cursor,
      has_more: cursor < room.latest_seq, latest_seq: room.latest_seq };
  }

  // The initiating message is always included. Older context is confined to
  // this room, bounded by both the row count and a UTF-8 byte budget.
  history(id, seq) {
    const query = this.db.prepare("SELECT event FROM journal WHERE room=? AND seq<=? AND kind IN ('message.user','message.member') ORDER BY seq DESC LIMIT 32");
    const messages = [];
    let bytes = 0;
    for (const row of query.iterate(id, seq)) {
      bytes += Buffer.byteLength(row.event);
      if (messages.length && bytes > 65536) break;
      const { actor, payload } = JSON.parse(row.event);
      messages.push({ kind: actor.kind, speaker: actor.id, text: payload.text });
    }
    return messages.reverse();
  }
}
