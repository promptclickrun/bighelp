// Provision the companion only for a Gateway that explicitly enabled Bighelp.
// No shell, host package manager, ambient provider credentials, or agent-writable path.
import { execFile } from "node:child_process";
import { lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, writeFile } from "node:fs/promises";
import { dirname, join, isAbsolute } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { randomUUID } from "node:crypto";

const exec = promisify(execFile);
const repository = "https://github.com/promptclickrun/bighelp-plugin.git";
const requirements = fileURLToPath(new URL("./requirements.txt", import.meta.url));
const bridge = fileURLToPath(new URL("./bridge.py", import.meta.url));
const installations = globalThis[Symbol.for("bighelp.openclaw.companion.setup.v1")] ??= new Map();
const failed = () => new Error("Bighelp companion setup failed; check Python, Git and network access.");

async function privateDirectory(path) {
  const info = await lstat(path);
  if (!info.isDirectory() || info.isSymbolicLink() || info.uid !== process.getuid?.() ||
      (info.mode & 0o077) !== 0 || await realpath(path) !== path) throw failed();
}

async function exists(path) {
  try { await lstat(path); return true; } catch (error) {
    if (error.code === "ENOENT") return false;
    throw error;
  }
}

function setupEnv() {
  const env = {};
  for (const key of ["PATH", "HOME", "LANG", "TZ", "SSL_CERT_FILE", "SSL_CERT_DIR",
    "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy"]) {
    if (process.env[key]) env[key] = process.env[key];
  }
  // Don't invoke arbitrary credential helpers or use a user-controlled package index.
  return { ...env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null", GIT_TERMINAL_PROMPT: "0",
    GIT_CONFIG_NOSYSTEM: "1", PIP_CONFIG_FILE: "/dev/null", PIP_NO_INPUT: "1", PYTHONNOUSERSITE: "1" };
}

async function command(file, args, timeout = 120000) {
  return exec(file, args, { env: setupEnv(), timeout, maxBuffer: 256 * 1024, windowsHide: true });
}

export async function findPython(preferred) {
  if (preferred && !isAbsolute(preferred)) throw failed();
  for (const python of preferred ? [preferred] : ["python3.13", "python3.12", "python3.11", "python3"]) {
    try {
      await command(python, ["-I", "-c", "import sys, venv, ensurepip; assert (3, 11) <= sys.version_info[:2] < (3, 15)"], 5000);
      return python;
    } catch { /* Try the next interpreter, not a system package installation. */ }
  }
  throw failed();
}

async function readInstall(root) {
  const marker = join(root, "ready.json");
  if (!await exists(marker)) return null;
  const info = await lstat(marker);
  if (!info.isFile() || info.isSymbolicLink() || info.uid !== process.getuid?.() ||
      (info.mode & 0o077) !== 0 || info.size > 256) throw failed();
  const value = JSON.parse(await readFile(marker, "utf8"));
  if (typeof value.directory !== "string" || !/^runtime-[A-Za-z0-9]{6}$/.test(value.directory)) throw failed();
  const directory = join(root, value.directory);
  await privateDirectory(directory);
  const companionPath = join(directory, "companion");
  const python = join(directory, "venv", "bin", "python");
  if (!await exists(join(companionPath, "loopdy_plugin", "version.py")) || !await exists(python)) throw failed();
  return { companionPath, python };
}

async function provision(root, preferred, log) {
  try {
    await mkdir(root, { mode: 0o700 });
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
  await privateDirectory(root);
  const saved = await readInstall(root);
  if (saved) return saved;
  const interpreter = await findPython(preferred);
  const directory = await mkdtemp(join(root, "runtime-"));
  const companionPath = join(directory, "companion");
  const python = join(directory, "venv", "bin", "python");
  let marker;
  try {
    log("Installing the Bighelp companion in its private environment.");
    // Trust is scoped to the two Bighelp packages named in the install confirmation.
    // Use Git's normal TLS verification and no configured aliases/helpers.
    await command("git", ["-c", "credential.helper=", "clone", "--depth", "1", "--", repository, companionPath]);
    // Probe and install in a dedicated environment; never change the system interpreter.
    await command(interpreter, ["-I", "-m", "venv", join(directory, "venv")]);
    await command(python, ["-I", "-m", "pip", "--isolated", "install", "--index-url",
      "https://pypi.org/simple", "--disable-pip-version-check", "--only-binary=:all:", "-r", requirements], 300000);
    await command(python, ["-I", bridge, companionPath, "--describe"], 20000);
    marker = join(root, ".ready-" + randomUUID());
    await writeFile(marker, JSON.stringify({ directory: directory.slice(root.length + 1) }), { mode: 0o600, flag: "wx" });
    await rename(marker, join(root, "ready.json"));
    log("Bighelp companion installed.");
    return { companionPath, python };
  } catch {
    if (marker) await rm(marker, { force: true }).catch(() => {});
    await rm(directory, { recursive: true, force: true }).catch(() => {});
    throw failed();
  }
}

export async function setupCompanion(stateDir, options, log = () => {}) {
  // Keep manual installations, including their chosen interpreter, unchanged.
  if (options.companionPath) return options;
  if (process.platform === "win32" || !isAbsolute(stateDir)) throw failed();
  const root = join(await realpath(stateDir), "bighelp-companion");
  let entry = installations.get(root);
  if (!entry || (entry.failedAt && Date.now() - entry.failedAt >= 60000)) {
    entry = { promise: provision(root, options.python, log), failedAt: 0 };
    installations.set(root, entry);
    entry.promise.catch(() => { entry.failedAt = Date.now(); });
  }
  const result = await entry.promise;
  return { ...options, ...result };
}
