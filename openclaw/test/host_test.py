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


def alerted(observes):
    """What an enrolled phone is queued, and what its Live Activity would show, as a turn asks, waits and delegates.

    The notification service is a stand-in that grants what the phone asked for; everything else is the
    companion's own notifier, fed through the worker's events as the Gateway's hooks feed them."""
    import sqlite3
    import time
    import uuid
    from cryptography.hazmat.primitives.asymmetric import ec
    from host import Host
    from loopdy_plugin.notification_crypto import b64url_encode, public_key_bytes
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "workspace").mkdir()
        host = Host(root / "state", {"defaultProfile": "default", "profiles": {"default": str(root / "workspace")},
                                     "names": {"default": "Juniper"}, "observes": observes})
        notifier = host.notifiers["default"]
        capabilities = notifier.capabilities()["producerCapabilities"]
        grant_id, now = str(uuid.uuid4()), int(time.time())
        grant = dict(grantId=grant_id, hostKeyId=notifier.key_id, hostPublicKey=notifier.public_key,
                     authorizationEpoch=1, profile="default", createdAt=now - 10, expiresAt=now + 3600, revision=1,
                     provider="buzzkit", subscriberScope="account", state="active",
                     eventTypes=["session.completed", "session.failed", "approval.required",
                                 "clarification.required", "subagent.completed", "subagent.failed",
                                 "scheduled.completed", "scheduled.failed"])
        notifier.transport = lambda method, path, raw, headers: {"version": 1, "grant": grant}
        chat = {"profile": "default", "sessionId": "chat1"}
        steps = {}

        def queued():
            with sqlite3.connect(notifier.db_path) as db:
                rows = [json.loads(row[0]) for row in db.execute(
                    "SELECT raw FROM pending WHERE grant_id=? AND path='/events' ORDER BY rowid", (grant_id,))]
            return [(row["eventType"], notifier.event(grant_id, row["eventId"])["event"]["content"]["text"])
                    for row in rows]

        def card():
            work = notifier.work_snapshot(grant_id, "default", "chat1")["work"]
            detail = next(value["detail"] for key, value in notifier._work.items() if key[2] == work["turnId"])
            return {"phase": work["phase"], "helpers": work["activeSubagentCount"], "ask": detail["ask"],
                    "question": detail["question"], "goals": list(detail["goals"].values()),
                    "model": detail["model"], "used": detail["used"], "window": detail["window"]}

        async def run():
            send = lambda name, **fields: host.dispatch({"op": "event", "id": "2", "name": name, **fields, **chat})
            await host.dispatch({"op": "session", "id": "1", **chat})
            notifier.enroll(grant_id, str(uuid.uuid4()))
            notifier.register_recipient(grant_id, b64url_encode(public_key_bytes(
                ec.generate_private_key(ec.SECP256R1()).public_key())))
            notifier.subscribe(grant_id, "default", "chat1", True)
            # A command that waits for a yes, as OpenClaw 2026.12.22 named it in the run's lifecycle.
            await send("start", runId="run1", text="Tidy the folder")
            await send("model", runId="run1", model="fake-model", window=120000)
            await send("tool_start", runId="run1", tool="exec", toolCallId="call_fake_5")
            await send("approval_request", runId="run1", toolCallId="call_fake_5", command="touch observed-approval.txt")
            steps["approval"] = card()
            await send("approval_response", runId="run1", toolCallId="call_fake_5",
                       command="touch observed-approval.txt", decision="allow-once")
            steps["approved"] = card()
            await send("tool_end", runId="run1", tool="exec", toolCallId="call_fake_5")
            # A question: OpenClaw's ask_user, with the words the person is asked.
            await send("tool_start", runId="run1", tool="ask_user", toolCallId="call_fake_8",
                       questions=["Which color should the report use?"])
            steps["question"] = card()
            await send("tool_end", runId="run1", tool="ask_user", toolCallId="call_fake_8", questions=[])
            steps["answered"] = card()
            # A helper that outlives the turn that started it.
            child = "agent:main:subagent:fc6758a1-5922-4b8c-a2ec-7f238e9498aa"
            await send("helper_start", runId="run1", child=child, goal="count the files")
            await send("model", runId="run1", model="fake-model", used=4200)
            await send("end", runId="run1", text="The helper is counting.")
            steps["delegating"] = card()
            await send("helper_end", runId="run1", child=child, status="completed")
            steps["done"] = card()
            # A scheduled task's run, in its own session. A phone that opens links is sent to the job.
            notifier.set_preferences(grant_id, peer_chats=False, scheduled_links=True)
            for run, failed, text in (("run-ok", False, "The evening news is in your Feed."),
                                      ("run-bad", True, "The model could not be reached.")):
                task = {"profile": "default", "sessionId": run, "source": "cron"}
                await host.dispatch({"op": "session", "id": "3", **task})
                await host.dispatch({"op": "event", "id": "4", "name": "scheduled", "runId": run, "jobId": "job-7",
                                     "failed": failed, "text": text, **task})
            from loopdy_plugin.managed_notifications import session_reference
            with sqlite3.connect(notifier.db_path) as db:
                steps["scheduled_links"] = [row[0] == session_reference("default", "scheduled.job.job-7")
                                            for row in db.execute(
                    "SELECT session_ref FROM pending WHERE grant_id=? AND path='/events' ORDER BY rowid DESC LIMIT 2",
                    (grant_id,))]
            steps["scheduled_is_no_chat"] = notifier._openable_chat("default", "run-ok")

        if observes:
            asyncio.run(run())
            steps["queued"] = queued()
            steps["approvals"] = [(row["command"], row["choice"]) for row in __import__("loopdy_plugin.agent_board", fromlist=["x"]).store_for_profile("default").approvals()]
        host.close()
        return {"capabilities": capabilities, **steps}


class HostTests(unittest.TestCase):
    def run_case(self, names):
        result = subprocess.run([sys.executable, "-B", __file__, json.dumps(names)], capture_output=True, text=True,
                                timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])
        return json.loads(result.stdout.splitlines()[-1])

    def test_a_waiting_approval_a_question_and_a_helper_reach_the_phone(self):
        seen = self.run_case({"alerted": True})
        self.assertEqual(seen["capabilities"], {
            "sessionCompletion": True, "sessionFailure": True, "richLiveActivity": True,
            "nativeApproval": True, "nativeClarification": True})
        # A short command is shown whole, so the island may take the answer ("c").
        self.assertEqual((seen["approval"]["phase"], seen["approval"]["ask"], seen["approval"]["question"]),
                         ("waiting", "c", "touch observed-approval.txt"))
        self.assertEqual((seen["approved"]["phase"], seen["approved"]["ask"]), ("using_tool", ""))
        self.assertEqual((seen["question"]["phase"], seen["question"]["ask"], seen["question"]["question"]),
                         ("waiting", "q", "Which color should the report use?"))
        self.assertEqual(seen["answered"]["phase"], "using_tool")
        self.assertEqual((seen["delegating"]["phase"], seen["delegating"]["helpers"], seen["delegating"]["goals"]),
                         ("delegating", 1, ["count the files"]))
        self.assertEqual((seen["done"]["phase"], seen["done"]["helpers"]), ("completed", 0))
        self.assertEqual((seen["done"]["model"], seen["done"]["used"], seen["done"]["window"]),
                         ("fake-model", 4200, 120000))
        self.assertEqual(seen["queued"], [
            ["approval.required", "touch observed-approval.txt"],
            ["clarification.required", "Which color should the report use?"],
            ["session.completed", "The helper is counting."],
            ["subagent.completed", "count the files — completed"],
            ["scheduled.completed", "The evening news is in your Feed."],
            ["scheduled.failed", "The model could not be reached."]])
        self.assertEqual(seen["scheduled_links"], [True, True])
        self.assertIsNot(seen["scheduled_is_no_chat"], True)
        # The bot page's Approvals list keeps the answer in the words it shows.
        self.assertEqual(seen["approvals"], [["touch observed-approval.txt", "once"]])

    def test_without_conversation_access_no_alert_is_promised(self):
        seen = self.run_case({"alerted": False})
        self.assertEqual({seen["capabilities"][key] for key in
                          ("sessionCompletion", "sessionFailure", "nativeApproval", "nativeClarification")}, {False})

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
        case = json.loads(sys.argv[1])
        print(json.dumps(alerted(case["alerted"]) if "alerted" in case else observed(case)))
    else:
        unittest.main()
