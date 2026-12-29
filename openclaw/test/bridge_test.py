"""The worker's reader, with a host that takes its time."""
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

# bridge.serve() with a stand-in for the host: every request takes two seconds.
WORKER = """
import asyncio, sys
from pathlib import Path
from types import ModuleType, SimpleNamespace
async def dispatch(data):
    await asyncio.sleep(2 if data["op"] == "http" else 0)
    return data["op"]
sys.modules["host"] = ModuleType("host")
sys.modules["host"].Host = lambda root, config: SimpleNamespace(dispatch=dispatch, close=lambda: None)
import bridge
asyncio.run(bridge.serve(Path("."), sys.stdout.buffer))
"""


class BridgeTests(unittest.TestCase):
    def test_a_ping_is_answered_while_every_slot_is_taken(self):
        folder = Path(__file__).resolve().parent.parent / "companion"
        with subprocess.Popen([sys.executable, "-B", "-c", WORKER], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env={**os.environ, "PYTHONPATH": str(folder)}) as worker:
            # The Gateway side sends at most 64 requests at once, and asks a quiet worker whether it still answers.
            sent = [{"op": "init", "id": "init"}] + [{"op": "http", "id": str(i)} for i in range(64)] + [
                {"op": "ping", "id": "ping"}]
            worker.stdin.write(b"".join(json.dumps(line).encode() + b"\n" for line in sent))
            worker.stdin.flush()
            replies = [json.loads(worker.stdout.readline()) for _ in sent]
            worker.stdin.close()
        self.assertEqual([reply["id"] for reply in replies[:2]], ["init", "ping"])
        self.assertEqual({reply.get("result") for reply in replies[2:]}, {"http"})


if __name__ == "__main__":
    unittest.main()
