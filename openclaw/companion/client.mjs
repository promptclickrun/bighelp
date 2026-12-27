// One worker per Gateway service lifetime. Never start it during plugin inspection.
import { spawn } from "node:child_process";
import { isAbsolute } from "node:path";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";

const script = fileURLToPath(new URL("./bridge.py", import.meta.url));
const maxLine = 20 * 1024 * 1024;
const maxResponse = 48 * 1024 * 1024;
const unavailable = () => new Error("Bighelp companion unavailable");

export class Companion {
  #pending = new Map();
  #child;
  #buffer = "";
  #closed = false;
  #finished;

  constructor({ python = "python3", companionPath, liveVoice }, statePath) {
    if (!companionPath || !isAbsolute(companionPath)) throw unavailable();
    const env = {};
    const names = ["PATH", "HOME", "LANG", "TZ", "SSL_CERT_FILE", "SSL_CERT_DIR",
      "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"];
    if (liveVoice) names.push("GEMINI_API_KEY", "GOOGLE_API_KEY", "OPENAI_API_KEY");
    for (const key of names) if (process.env[key]) env[key] = process.env[key];
    this.#child = spawn(python, ["-I", "-u", script, companionPath, statePath],
      { env, stdio: ["pipe", "pipe", "ignore"], shell: false });
    this.#finished = new Promise(resolve => this.#child.once("close", resolve));
    this.#child.once("error", () => this.close());
    this.#child.once("exit", () => this.close());
    this.#child.stdin.on("error", () => this.close());
    this.#child.stdout.on("error", () => this.close());
    this.#child.stdout.setEncoding("utf8");
    this.#child.stdout.on("data", chunk => this.#receive(chunk));
  }

  #receive(chunk) {
    this.#buffer += chunk;
    if (this.#buffer.length > maxResponse * 2) return this.close();
    while (this.#buffer.includes("\n")) {
      const index = this.#buffer.indexOf("\n");
      if (index > maxResponse) return this.close();
      let reply;
      try {
        reply = JSON.parse(this.#buffer.slice(0, index));
      } catch {
        return this.close();
      }
      this.#buffer = this.#buffer.slice(index + 1);
      const pending = this.#pending.get(reply.id);
      if (!pending) continue;
      this.#pending.delete(reply.id);
      clearTimeout(pending.timeout);
      if (reply.error) pending.reject(unavailable());
      else pending.resolve(reply.result);
    }
  }

  async call(message, timeoutMs = 65000, signal) {
    signal?.throwIfAborted();
    if (this.#closed || this.#pending.size >= 64) throw unavailable();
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

  close() {
    if (this.#closed) return this.#finished;
    this.#closed = true;
    for (const { reject, timeout } of this.#pending.values()) {
      clearTimeout(timeout);
      reject(unavailable());
    }
    this.#pending.clear();
    this.#child.stdin.end();
    const timer = setTimeout(() => this.#child.kill("SIGKILL"), 2000);
    timer.unref();
    this.#finished.then(() => clearTimeout(timer));
    return this.#finished;
  }
}
