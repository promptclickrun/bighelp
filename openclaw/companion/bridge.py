"""Bounded JSON lines over private pipes. The parent authenticates the app and owns sessions."""
from __future__ import annotations

import asyncio
import json
import logging
import os
from pathlib import Path
import sys


MAX_LINE = 20 * 1024 * 1024
# A workspace read can return 25 MiB with two layers of base64.
MAX_RESPONSE = 48 * 1024 * 1024
MAX_PENDING = 64
# The one bighelp-plugin release this adapter and its tests were made for.
REQUIRED_PLUGIN = "3.59.0"


def note(what, name):
    """One line for the Gateway log: what failed and the error's class, never its message."""
    print("Bighelp companion " + what + ": " + name, file=sys.stderr, flush=True)


def encode(reply):
    return json.dumps(reply, separators=(",", ":"), allow_nan=False).encode("ascii") + b"\n"


async def serve(root, output):
    from host import Host

    host = None
    pending = {}
    gate = asyncio.Semaphore(MAX_PENDING)

    async def respond(data):
        try:
            async with asyncio.timeout(360):
                result = await host.dispatch(data)
            line = encode({"id": data["id"], "result": result})
            if len(line) > MAX_RESPONSE:
                raise ValueError()
        except Exception as error:
            note("request failed", str(data.get("op"))[:16] + " " + type(error).__name__)
            line = encode({"id": data["id"], "error": "companion_request_failed"})
        output.write(line)
        output.flush()

    def done(identifier):
        pending.pop(identifier, None)
        gate.release()

    try:
        while True:
            raw = await asyncio.to_thread(sys.stdin.buffer.readline, MAX_LINE + 1)
            if not raw or len(raw) > MAX_LINE or not raw.endswith(b"\n"):
                break
            data = json.loads(raw)
            if data["op"] == "cancel":
                if task := pending.get(data["id"]):
                    task.cancel()
                continue
            if host is None:
                if data.get("op") != "init":
                    break
                host = Host(root, data)
            if data["op"] == "ping":
                # Answered here, so it says whether the worker still answers and never waits for a free slot.
                output.write(encode({"id": data["id"], "result": True}))
                output.flush()
                continue
            await gate.acquire()
            task = asyncio.create_task(respond(data))
            pending[data["id"]] = task
            task.add_done_callback(lambda _, identifier=data["id"]: done(identifier))
    finally:
        for task in pending.values():
            task.cancel()
        await asyncio.gather(*pending.values(), return_exceptions=True)
        if host:
            host.close()


def main():
    plugin, state = sys.argv[1:]
    root = Path(plugin).resolve(strict=True)
    if not (root / "loopdy_plugin/version.py").is_file():
        raise ValueError()
    os.umask(0o077)
    output = sys.stdout.buffer
    sys.stdout = sys.stderr
    sys.path[:0] = [str(Path(__file__).resolve().parent), str(root)]
    from loopdy_plugin.version import PLUGIN_VERSION
    if PLUGIN_VERSION != REQUIRED_PLUGIN:
        # Its own line, so the Gateway log says which checkout to install.
        note("stopped", "needs bighelp-plugin " + REQUIRED_PLUGIN)
        sys.exit(1)
    from loopdy_plugin import host_telemetry
    host_telemetry.mute_process()
    if state == "--describe":
        from registry import Registry
        output.write(encode({"tools": list(Registry("default").tools.values())}))
        output.flush()
    else:
        asyncio.run(serve(Path(state), output))


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        main()
    except Exception as error:
        # No paths, request bodies, keys, or untrusted error text on either stream.
        note("stopped", type(error).__name__)
        sys.exit(1)
