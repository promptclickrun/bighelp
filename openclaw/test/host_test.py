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


# What a model's tool calls are named. Through OpenAI's Responses API, OpenClaw 2026.12.22 joins the call's ID
# and its item's ID with a bar.
CALLS = {"completions": ("call_fake_5", "call_fake_8"),
         "responses": ("call_Zk3x9QpT2|fc_0a1b2c3d4e5f2", "call_Zk3x9QpT4|fc_0a1b2c3d4e5f4")}


def alerted(observes, calls="completions"):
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
        command, question = CALLS[calls]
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
                    "model": detail["model"], "used": detail["used"], "window": detail["window"],
                    "tool": detail["tool"], "trail": [(step["t"], step["c"]) for step in detail["trail"]]}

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
            await send("tool_start", runId="run1", tool="exec", toolCallId=command)
            await send("approval_request", runId="run1", toolCallId=command, command="touch observed-approval.txt")
            steps["approval"] = card()
            await send("approval_response", runId="run1", toolCallId=command,
                       command="touch observed-approval.txt", decision="allow-once")
            steps["approved"] = card()
            await send("tool_end", runId="run1", tool="exec", toolCallId=command)
            # A question: OpenClaw's ask_user, with the words the person is asked.
            await send("tool_start", runId="run1", tool="ask_user", toolCallId=question,
                       questions=["Which color should the report use?"])
            steps["question"] = card()
            await send("tool_end", runId="run1", tool="ask_user", toolCallId=question, questions=[])
            steps["answered"] = card()
            # OpenClaw's own tools, one with no equal on Hermes and one of an MCP server.
            for tool in ("read", "read", "memory_search", "notes__read"):
                await send("tool_start", runId="run1", tool=tool, toolCallId="call_steps")
                await send("tool_end", runId="run1", tool=tool, toolCallId="call_steps")
            await send("tool_start", runId="run1", tool="exec", toolCallId="call_last")
            steps["working"] = card()
            await send("tool_end", runId="run1", tool="exec", toolCallId="call_last")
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


def called():
    """A Gemini call offered through the worker: what the voice model is told, and which lines its chat takes.

    Google's token mint is a stand-in that keeps the instructions it was given. The brief, the chat's
    history and the ledger are the companion's own."""
    import base64
    import os
    import uuid
    os.environ["GEMINI_API_KEY"] = "local-test-only"
    from host import Host, PREFIX
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "workspace").mkdir()
        host = Host(root / "state", {"defaultProfile": "default", "profiles": {"default": str(root / "workspace")},
                                     "names": {"default": "Juniper"}, "observes": True})
        # The host binds the routes' owner as it loads them, so the companion's modules come after it.
        from loopdy_plugin import native_voice
        minted = {}

        async def mint(instructions, voice, *, key):
            minted.update(instructions=instructions, voice=voice)
            return {"token": "single-use", "model": "gemini-live"}

        native_voice._HUB.gemini_mint, native_voice._HUB.gemini_key = mint, lambda: "local-test-only"
        chat = {"profile": "default", "sessionId": "chat1"}
        seen = {"features": [name for name in host.features if name.startswith("native-voice")]}

        async def run():
            context = await host.http({"method": "GET", "path": PREFIX + "/native/context", "headers": {}})

            async def post(path, body):
                reply = await host.http({"method": "POST", "path": PREFIX + "/native/voice/" + path, "headers": {
                    "if-match": context["headers"]["etag"], "x-loopdy-request-id": str(uuid.uuid4()),
                    "content-type": "application/json", "accept-language": "en"},
                    "body": base64.b64encode(json.dumps({"agentId": "default", "sessionId": "chat1", **body}).encode()).decode()})
                return reply["status"], json.loads(base64.b64decode(reply["body"]) or b"{}")

            # The chat as the Gateway side hands it over with an offer, with a turn still running.
            await host.dispatch({"op": "session", "id": "1", **chat})
            await host.dispatch({"op": "event", "id": "2", "name": "start", "runId": "run1", "text": "Book the hotel", **chat})
            await host.dispatch({"op": "session", "id": "3", **chat, "history": [
                {"role": "user", "content": "Plan a trip to Lisbon"}, {"role": "assistant", "content": "Three days is enough."},
                {"role": "user", "content": "Book the hotel"}]})
            call = {"voiceId": "call-1", "provider": "gemini", "voice": "Puck", "agentName": "Juniper",
                    "personName": "Sam", "place": "Lisbon, Portugal", "timeZone": "Europe/Lisbon"}
            lines = [{"id": "u1", "role": "user", "text": "What about the weather?", "interrupted": False, "at": 1.0},
                     {"id": "a2", "role": "assistant", "text": "Sunny and", "interrupted": True},
                     {"id": "u3", "role": "user", "text": "\u0000 ", "interrupted": False}]
            seen["before_offer"] = await post("transcript", {"voiceId": "call-1", "items": lines})
            seen["offer"] = await post("offer", call)
            seen["first"] = await post("transcript", {"voiceId": "call-1", "items": lines})
            seen["again"] = await post("transcript", {"voiceId": "call-1", "items": lines})
            seen["other_call"] = await post("transcript", {"voiceId": "call-2", "items": lines})
            await host.dispatch({"op": "voice_release", "id": "4", "voiceId": "call-1", "ids": ["a2"], **chat})
            seen["after_release"] = await post("transcript", {"voiceId": "call-1", "items": lines})

        asyncio.run(run())
        host.close()
        return {**seen, "instructions": minted.get("instructions", "")}


def templated():
    """The Template Catalog tools with a stand-in for the catalog's web address, which answers the
    made-up catalog bighelp-plugin's own tests use."""
    from host import Host
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "workspace").mkdir()
        host = Host(root / "state", {"defaultProfile": "default", "profiles": {"default": str(root / "workspace")}})
        from loopdy_plugin import template_catalog, template_tools
        document = {"schemaVersion": 1, "revision": "rev-1", "agents": [{
            "id": "anchor", "name": "Anchor", "role": "Steady daily planner", "vibe": "Grounded",
            "instructions": "You are {{agent_name}}. Help with {{focus_area}} every morning.",
            "category": "productivity", "source": "bighelp", "updatedAt": "2026-06-01T00:00:00Z"}],
            "blueprints": [{"id": "feed-productivity-1", "board": "feed", "category": "productivity", "source": "bighelp",
                            "text": "Every Monday, list the three [projects] that need me most.",
                            "updatedAt": "2026-08-15T00:00:00Z"}]}
        token = host.current.set(host.homes["default"])
        template_tools.catalog_client()._fetch = lambda url, headers, **limits: template_catalog.Response(
            status=200, headers={"etag": '"rev-1"'}, body=json.dumps(document).encode(), url=url)
        host.current.reset(token)

        async def run():
            chat = {"profile": "default", "sessionId": "chat1"}
            await host.dispatch({"op": "session", "id": "1", **chat})
            call = lambda name, args: host.dispatch({"op": "tool", "id": "2", "name": name, "args": args, **chat})
            return {"names": sorted(name for name in host.registry("default").tools if name.startswith("bighelp_templates_")),
                    "search": json.loads(await call("bighelp_templates_search", {"query": "monday", "kind": "blueprint"})),
                    "get": json.loads(await call("bighelp_templates_get", {"id": "anchor"})),
                    "fill": json.loads(await call("bighelp_templates_fill", {
                        "id": "anchor", "agent_name": "Juniper", "values": {"focus_area": "the garden"}}))}

        seen = asyncio.run(run())
        host.close()
        return seen


class HostTests(unittest.TestCase):
    def run_case(self, names):
        result = subprocess.run([sys.executable, "-B", __file__, json.dumps(names)], capture_output=True, text=True,
                                timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])
        return json.loads(result.stdout.splitlines()[-1])

    def test_a_waiting_approval_a_question_and_a_helper_reach_the_phone(self):
        self.reach_the_phone(self.run_case({"alerted": True}))

    def test_they_reach_it_from_a_model_on_the_responses_api_too(self):
        self.reach_the_phone(self.run_case({"alerted": True, "calls": "responses"}))

    def reach_the_phone(self, seen):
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
        # The phone words a step by Hermes' names. A tool Hermes doesn't have keeps its own.
        self.assertEqual(seen["working"]["tool"], "terminal")
        self.assertEqual(seen["working"]["trail"][:3], [["notes__read", 1], ["memory_search", 1], ["read_file", 2]])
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

    def test_a_call_continues_its_chat_and_its_lines_are_claimed_once(self):
        seen = self.run_case({"called": True})
        self.assertEqual(seen["features"], ["native-voice-v1", "native-voice-context-v1", "native-voice-gemini-v1",
                                            "native-voice-history-v1"])
        # A call nobody offered here keeps its own words: native Talk writes them itself.
        self.assertEqual((seen["before_offer"][0], seen["before_offer"][1]["error"]["code"]), (409, "voice_call_unknown"))
        self.assertEqual(seen["offer"], [200, {"voiceId": "call-1", "token": "single-use", "model": "gemini-live"}])
        # The voice model knows the chat, the request still running, and who is talking and where.
        for words in ("Three days is enough.", "Book the hotel", "Juniper", "Sam", "Lisbon, Portugal", "Europe/Lisbon"):
            self.assertIn(words, seen["instructions"])
        status, first = seen["first"]
        self.assertEqual((status, first["saved"], first["known"]), (200, ["u1", "a2"], ["u3"]))
        self.assertEqual([(line["role"], line["text"]) for line in first["lines"]],
                         [("user", "What about the weather?"), ("assistant", "Sunny and…")])
        self.assertEqual((seen["again"][1]["saved"], seen["again"][1]["known"], seen["again"][1]["lines"]),
                         ([], ["u1", "a2", "u3"], []))
        self.assertEqual(seen["other_call"][1]["error"]["code"], "voice_call_unknown")
        # A line the Gateway could not write is given back, and taken at the next send.
        self.assertEqual(seen["after_release"][1]["saved"], ["a2"])

    def test_a_bot_can_search_read_and_fill_catalog_templates_but_not_make_an_agent(self):
        seen = self.run_case({"templated": True})
        self.assertEqual(seen["names"], ["bighelp_templates_fill", "bighelp_templates_get", "bighelp_templates_search"])
        self.assertEqual([row["id"] for row in seen["search"]["templates"]], ["feed-productivity-1"])
        self.assertEqual(seen["get"]["template"]["id"], "anchor")
        self.assertIn("You are Juniper. Help with the garden every morning.", json.dumps(seen["fill"]))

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
        print(json.dumps(templated() if "templated" in case else called() if "called" in case
                         else alerted(case["alerted"], case.get("calls", "completions")) if "alerted" in case else observed(case)))
    else:
        unittest.main()
