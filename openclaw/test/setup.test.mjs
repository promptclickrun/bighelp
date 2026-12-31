import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, realpath, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { findPython, setupCompanion } from "../companion/setup.mjs";

test("a configured companion remains untouched", async () => {
  const manual = { companionPath: "/existing/library", python: "/existing/python", liveVoice: true };
  assert.equal(await setupCompanion("/never-created", manual), manual);
});

test("managed setup reuses a private completed environment without downloading again", async t => {
  const state = await realpath(await mkdtemp(join(tmpdir(), "bighelp-setup-")));
  t.after(() => rm(state, { recursive: true, force: true }));
  const root = join(state, "bighelp-companion"), runtime = join(root, "runtime-abcdef");
  await mkdir(root, { mode: 0o700 });
  await mkdir(runtime, { mode: 0o700 });
  await mkdir(join(runtime, "companion", "loopdy_plugin"), { recursive: true });
  await writeFile(join(runtime, "companion", "loopdy_plugin", "version.py"), "");
  await mkdir(join(runtime, "venv", "bin"), { recursive: true });
  await writeFile(join(runtime, "venv", "bin", "python"), "");
  await writeFile(join(root, "ready.json"), '{"directory":"runtime-abcdef"}', { mode: 0o600 });
  const logs = [];
  const result = await setupCompanion(state, { liveVoice: true }, text => logs.push(text));
  assert.deepEqual(result, { companionPath: join(runtime, "companion"), python: join(runtime, "venv", "bin", "python"), liveVoice: true });
  assert.deepEqual(logs, []);
});

test("managed setup refuses a symlink in place of its private root", async t => {
  const state = await realpath(await mkdtemp(join(tmpdir(), "bighelp-setup-")));
  t.after(() => rm(state, { recursive: true, force: true }));
  const elsewhere = join(state, "elsewhere");
  await mkdir(elsewhere, { mode: 0o700 });
  await symlink(elsewhere, join(state, "bighelp-companion"));
  await assert.rejects(setupCompanion(state, {}));
});

test("managed setup skips a Python with venv but no ensurepip and respects a pinned interpreter", async t => {
  const bin = await realpath(await mkdtemp(join(tmpdir(), "bighelp-python-")));
  const original = process.env.PATH;
  t.after(async () => {
    process.env.PATH = original;
    await rm(bin, { recursive: true, force: true });
  });
  // Debian can provide importable venv without the module it uses to seed pip.
  const incomplete = join(bin, "python3.13");
  await writeFile(incomplete, '#!/bin/sh\ncase "$3" in *ensurepip*) exit 1;; esac\nexit 0\n', { mode: 0o700 });
  await writeFile(join(bin, "python3.12"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  process.env.PATH = bin;
  assert.equal(await findPython(), "python3.12");
  await assert.rejects(findPython(incomplete));
});
