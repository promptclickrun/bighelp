"""The worker's host shim. It replaces modules for the whole process, so each case runs in its own."""
import asyncio
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


def observed(names):
    """What the notifier is told for a failed and a stopped turn, and how it would title an alert."""
    from host import Host
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "workspace").mkdir()
        host = Host(root / "state", {"defaultProfile": "default", "profiles": {"default": str(root / "workspace")},
                                     "names": names})
        seen = []
        notifier = host.notifiers["default"]
        notifier.observe = lambda hook, **payload: seen.append(
            {key: payload.get(key) for key in ("turn_id", "failed", "interrupted", "completed", "error")} | {"hook": hook})

        async def run():
            chat = {"profile": "default", "sessionId": "chat1"}
            await host.dispatch({"op": "session", "id": "1", **chat})
            for name, run_id, text in (("start", "run1", "Hello"), ("error", "run1", ""),
                                       ("start", "run2", "Hello"), ("error", "run2", "The model refused."),
                                       ("start", "run3", "Hello"), ("cancel", "run3", "")):
                await host.dispatch({"op": "event", "id": "2", "name": name, "runId": run_id, "text": text, **chat})

        asyncio.run(run())
        host.close()
        from loopdy_plugin.adapter import profile_display_name
        return {"ends": [row for row in seen if row["hook"] == "on_session_end"],
                "names": [profile_display_name("default"), profile_display_name("night-shift")]}


class HostTests(unittest.TestCase):
    def run_case(self, names):
        result = subprocess.run([sys.executable, "-B", __file__, json.dumps(names)], capture_output=True, text=True,
                                timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])
        return json.loads(result.stdout.splitlines()[-1])

    def test_an_alert_is_titled_with_the_agents_own_name(self):
        # The primary agent's profile is always "default"; "Default" is nobody's name.
        self.assertEqual(self.run_case({"default": "Juniper"})["names"], ["Juniper", "Night Shift"])
        self.assertEqual(self.run_case({})["names"], ["Default", "Night Shift"])

    def test_a_stopped_turn_is_not_a_failed_one_and_a_failure_has_words(self):
        ends = self.run_case({})["ends"]
        self.assertEqual([(row["turn_id"], row["failed"], row["interrupted"], row["error"]) for row in ends], [
            ("run1", True, False, "The reply could not be finished."),
            ("run2", True, False, "The model refused."),
            ("run3", False, True, None),
        ])


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1].startswith("{"):
        print(json.dumps(observed(json.loads(sys.argv[1]))))
    else:
        unittest.main()
