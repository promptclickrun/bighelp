// One worker at a time per Gateway service lifetime. Never start it during plugin inspection.
import { spawn } from "node:child_process";
import { isAbsolute } from "node:path";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";

const script = fileURLToPath(new URL("./bridge.py", import.meta.url));
const maxLine = 20 * 1024 * 1024;
const maxResponse = 48 * 1024 * 1024;
const unavailable = () => new Error("Bighelp companion unavailable");
// The worker's own words for a failure: a fixed phrase and a Python class name, never
// a path, a request or a message. Anything else on its stderr is dropped.
const note = /^Bighelp companion (?:stopped|request failed): [A-Za-z_][A-Za-z0-9_. -]{0,80}$/;
// A worker quiet for quietMs is asked whether it still answers, and replaced after pingMs without one.
export const timing = { quietMs: 10000, pingMs: 20000 };

export class Companion {
  #pending = new Map();
  #child;
  #pieces = [];
  #size = 0;
  #errors = "";
  #closed = false;
  #finished;
  heardAt = Date.now();

  constructor({ python = "python3", companionPath, liveVoice }, statePath, { onNote, onExit } = {}) {
    if (!companionPath || !isAbsolute(companionPath)) throw unavailable();
    const env = {};
    const names = ["PATH", "HOME", "LANG", "TZ", "SSL_CERT_FILE", "SSL_CERT_DIR",
      "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"];
    if (liveVoice) names.push("GEMINI_API_KEY", "GOOGLE_API_KEY", "OPENAI_API_KEY");
    for (const key of names) if (process.env[key]) env[key] = process.env[key];
    this.#child = spawn(python, ["-I", "-u", script, companionPath, statePath],
      { env, stdio: ["pipe", "pipe", "pipe"], shell: false });
    // "close" comes after the last of stderr, so the worker's own note is read first.
    this.#finished = new Promise(resolve => this.#child.once("close", (code, signal) => {
      // Only an exit nobody asked for is worth a line in the Gateway log.
      if (!this.#closed) onExit?.(signal ?? "exit " + code);
      this.close();
      resolve();
    }));
    this.#child.once("error", () => this.close());
    this.#child.stdin.on("error", () => this.close());
    this.#child.stdout.on("error", () => this.close());
    this.#child.stdout.setEncoding("utf8");
    this.#child.stdout.on("data", chunk => this.#receive(chunk));
    this.#child.stderr.on("error", () => {});
    this.#child.stderr.setEncoding("utf8");
    this.#child.stderr.on("data", chunk => {
      const lines = (this.#errors + chunk).split("\n");
      this.#errors = lines.pop().slice(-256);
      for (const line of lines) if (note.test(line)) onNote?.(line);
    });
  }

  get closed() {
    return this.#closed;
  }

  // A reply arrives in many pieces. Only the new piece can hold its line's end.
  #receive(chunk) {
    let start = 0;
    for (let end = chunk.indexOf("\n"); end >= 0; end = chunk.indexOf("\n", start)) {
      const line = this.#pieces.join("") + chunk.slice(start, end);
      this.#pieces = [];
      this.#size = 0;
      start = end + 1;
      if (line.length > maxResponse) return this.close();
      let reply;
      try {
        reply = JSON.parse(line);
      } catch {
        return this.close();
      }
      this.heardAt = Date.now();
      const pending = this.#pending.get(reply.id);
      if (!pending) continue;
      this.#pending.delete(reply.id);
      clearTimeout(pending.timeout);
      // The worker is running and refused this one request.
      if (reply.error) pending.reject(new Error("Bighelp could not complete this request"));
      else pending.resolve(reply.result);
    }
    if (start < chunk.length) {
      this.#pieces.push(start ? chunk.slice(start) : chunk);
      this.#size += chunk.length - start;
      if (this.#size > maxResponse) this.close();
    }
  }

  async call(message, timeoutMs = 65000, signal) {
    signal?.throwIfAborted();
    // A full queue is no answer to "are you still there".
    if (this.#closed || (this.#pending.size >= 64 && message.op !== "ping")) throw unavailable();
    const id = randomUUID();
    const line = JSON.stringify({ ...message, id }) + "\n";
    if (Buffer.byteLength(line) > maxLine) throw unavailable();
    let cancel;
    try {
      return await new Promise((resolve, reject) => {
        cancel = () => {
          if (!this.#pending.delete(id)) return;
          clearTimeout(timeout);
          this.#child.stdin.write(JSON.stringify({ op: "cancel", id }) + "\n");
          reject(signal?.reason ?? unavailable());
        };
        const timeout = setTimeout(cancel, timeoutMs);
        this.#pending.set(id, { resolve, reject, timeout });
        signal?.addEventListener("abort", cancel, { once: true });
        this.#child.stdin.write(line);
      });
    } finally {
      signal?.removeEventListener("abort", cancel);
    }
  }

  // A worker that stopped answering doesn't read the end of its input either.
  close(now = false) {
    if (this.#closed) return this.#finished;
    this.#closed = true;
    for (const { reject, timeout } of this.#pending.values()) {
      clearTimeout(timeout);
      reject(unavailable());
    }
    this.#pending.clear();
    this.#child.stdin.end();
    if (now) this.#child.kill("SIGKILL");
    const timer = setTimeout(() => this.#child.kill("SIGKILL"), 2000);
    timer.unref();
    this.#finished.then(() => clearTimeout(timer));
    return this.#finished;
  }
}

// Keeps one started worker. A worker that exited or stopped answering is replaced
// by the next request, so the extras come back without a Gateway restart.
export class Worker {
  #options;
  #statePath;
  #init;
  #accept;
  #log;
  // The newest worker: starting, running, or ended and not yet replaced.
  #child;
  #starting;
  #pinging;
  #failures = 0;
  #failedAt = 0;
  #stopped = false;

  constructor(options, statePath, init, accept, log) {
    if (!options || (!options.prepare && (!options.companionPath || !isAbsolute(options.companionPath)))) throw unavailable();
    this.#options = options;
    this.#statePath = statePath;
    this.#init = init;
    this.#accept = accept;
    // A worker that fails every request must not fill the Gateway log.
    let lines = 0;
    let since = 0;
    this.#log = line => {
      if (Date.now() - since > 60000) [lines, since] = [0, Date.now()];
      if (++lines <= 12) log(line);
    };
  }

  ready() {
    if (this.#stopped) return Promise.reject(unavailable());
    if (this.#starting) return this.#starting;
    if (this.#child && !this.#child.closed) return Promise.resolve(this.#child);
    // A worker that can't start isn't started again for every request.
    const wait = [0, 1000, 5000][this.#failures] ?? 30000;
    if (Date.now() - this.#failedAt < wait) return Promise.reject(unavailable());
    return this.#starting = this.#start().finally(() => this.#starting = undefined);
  }

  async #start() {
    // A worker takes its agents' sender locks as it starts, and tries each only once. The one
    // before it holds them until its process has ended. One that can't be killed isn't waited for.
    await Promise.race([this.#child?.close(), new Promise(resolve => setTimeout(resolve, 10000).unref())]);
    if (this.#stopped) throw unavailable();
    let ended;
    let running = false;
    const prepared = this.#options.prepare ? await this.#options.prepare() : this.#options;
    if (this.#stopped) throw unavailable();
    const child = this.#child = new Companion(prepared, this.#statePath, {
      onNote: line => this.#log(line),
      onExit: how => {
        ended = how;
        if (running) this.#log("Bighelp companion worker exited (" + how + "). The next request starts it again.");
      },
    });
    try {
      this.#accept(await child.call(this.#init));
    } catch {
      child.close();
      if (!this.#stopped) {
        ++this.#failures;
        this.#failedAt = Date.now();
        this.#log("Bighelp companion worker did not start" + (ended ? " (" + ended + ")." : "."));
      }
      throw unavailable();
    }
    running = true;
    this.#failures = 0;
    return child;
  }

  async call(message, timeoutMs, signal) {
    const child = await this.ready();
    if (!this.#pinging && Date.now() - child.heardAt >= timing.quietMs) {
      this.#pinging = child.call({ op: "ping" }, timing.pingMs).catch(() => {
        if (child.closed) return;
        this.#log("Bighelp companion worker stopped answering. The next request starts it again.");
        child.close(true);
      }).finally(() => this.#pinging = undefined);
    }
    return child.call(message, timeoutMs, signal);
  }

  // Resolves when the process has ended, whether it was running or still starting.
  close() {
    this.#stopped = true;
    return this.#child?.close();
  }
}
