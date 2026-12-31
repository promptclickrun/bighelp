"""Bind the companion to OpenClaw sessions, workspaces and per-agent stores.

This runs only in bridge.py's isolated process. The app connection is authenticated
by the Node parent. The ASGI transport never opens a network listener.
"""
from __future__ import annotations

import base64
from collections import OrderedDict, deque
from contextvars import ContextVar
from copy import copy
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import sys
from types import ModuleType, SimpleNamespace
from urllib.parse import parse_qs, urlsplit
import uuid

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from loopdy_plugin import native_context as context

PREFIX = "/api/plugins/loopdy"
SCOPE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}")
CALL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}")
HEADERS = frozenset({
    "if-match", "content-type", "accept-language", "x-loopdy-request-id", "x-bighelp-features",
    "x-loopdy-upload-id", "x-loopdy-upload-offset", "x-loopdy-chunk-sha256",
})


# The adapter reviews the API surface, not release numbers. Do not mount a
# newly added upstream endpoint (or method) just because it shares a prefix.
# Dynamic operation names are checked in http() before handing them to a router.
NATIVE_POST_ROUTES = frozenset({
    "/native/board/list", "/native/board/update", "/native/board/read",
    "/native/board/promote", "/native/board/accept", "/native/board/categories",
    "/native/board/media", "/native/board/activity", "/native/board/approvals", "/native/board/identity",
    "/native/cards/templates/list", "/native/cards/templates/install", "/native/cards/templates/remove",
    "/native/people/speaking", "/native/alerts/listen", "/native/alerts/stop", "/native/alerts/ack",
    "/native/notifications/quiet-hours", "/native/device-tools/{operation}",
    "/native/app-state/{operation}", "/native/my-templates/{operation}", "/native/html-apps/{operation}",
    "/native/image-actions/{operation}", "/native/image-drafts/{operation}",
    "/native/workspace-files/{operation}", "/native/attachments/{operation}", "/native/uploads/{operation}",
    "/native/voice/{operation}",
})
NATIVE_OPERATIONS = {
    "device-tools": {"connect", "poll", "result", "close"},
    "app-state": {"read", "write"},
    "my-templates": {"list", "save", "delete"},
    "html-apps": {"get", "data"},
    "image-actions": {"get", "save"},
    "image-drafts": {"states", "source", "claim", "finish", "discard", "reopen"},
    "workspace-files": {"scope", "list", "read", "recent"},
    "attachments": {"resolve", "fetch", "recent", "board"},
    "uploads": {"chunk", "start", "status", "finish", "discard"},
    "voice": {"status", "offer", "poll", "result", "close", "transcript"},
}
NOTIFICATION_ROUTES = {
    "/notifications/capabilities": {"GET"}, "/notifications/provider": {"GET"},
    "/notifications/enroll": {"POST"},
    "/notifications/enrollments/{grant_id}": {"GET", "DELETE"},
    "/notifications/enrollments/{grant_id}/recipient-key": {"PUT"},
    "/notifications/enrollments/{grant_id}/sessions": {"PUT"},
    "/notifications/enrollments/{grant_id}/preferences": {"GET", "PUT"},
    "/notifications/enrollments/{grant_id}/channels": {"GET"},
    "/notifications/enrollments/{grant_id}/work": {"POST"},
    "/notifications/enrollments/{grant_id}/events/{event_id}": {"GET"},
    "/notifications/enrollments/{grant_id}/live-activities/{activity_id}": {"PUT", "DELETE"},
    "/notifications/enrollments/{grant_id}/live-activities/{activity_id}/card-key": {"PUT"},
}


# What each event from the Gateway's hooks is to the companion's observers, by Hermes' hook names.
OBSERVED = {
    "start": ("pre_llm_call",), "end": ("post_llm_call", "on_session_end"),
    "error": ("on_session_end",), "cancel": ("on_session_end",),
    "tool_start": ("pre_tool_call",), "tool_end": ("post_tool_call",),
    "approval_request": ("pre_approval_request",), "approval_response": ("post_approval_response",),
    "helper_start": ("subagent_start",), "helper_end": ("subagent_stop",), "model": ("post_api_request",),
}
# OpenClaw's own tools under the names Hermes gives the same work: the card and the board word a step by those.
# The app's `OpenClawTool` does the same for a chat's steps. Any other tool keeps its name.
TOOL_NAMES = {
    "read": "read_file", "write": "write_file", "edit": "patch", "apply_patch": "patch", "ls": "search_files",
    "exec": "terminal", "web_fetch": "web_extract", "view_image": "vision_analyze", "tts": "text_to_speech",
    "sessions_search": "session_search", "sessions_list": "session_search", "sessions_history": "session_search",
    "sessions_spawn": "delegate_task", "conversations_send": "send_message", "conversations_turn": "send_message",
    "skills_read": "skill_view", "automations": "cronjob_manage", "ask_user": "clarify",
}
# OpenClaw's decisions, in the words the board's Approvals list keeps. No decision is a timeout.
APPROVAL_CHOICES = {"allow-once": "once", "allow-always": "always", "deny": "deny"}


def call_id(value):
    """A tool call's ID as the notifier takes it. OpenAI's Responses API gives OpenClaw "call_…|fc_…", and the
    notifier drops what a refused ID names: the approval's alert, the question's. One ID always gives the same name."""
    value = str(value or "")
    return value if not value or CALL.fullmatch(value) else "call." + hashlib.sha256(value.encode()).hexdigest()


def module(name, **members):
    """Provide only the storage contracts imported lazily by the companion."""
    service = ModuleType(name)
    vars(service).update(members)
    sys.modules[name] = service
    return service


@dataclass
class Chat:
    runtime: str
    history: deque = field(default_factory=lambda: deque(maxlen=50))
    turn: str = ""
    # A turn runs: it started here and nothing said it ended.
    running: bool = False
    # "cron" for a scheduled task's own run: nobody opens it as a chat.
    source: str = "bighelp"

    def append(self, role, text):
        if role in ("assistant", "user") and isinstance(text, str) and text:
            self.history.append({"role": role, "text": text[:16384]})


class Host:
    def __init__(self, root, config):
        self.default = config["defaultProfile"]
        self.allow_writes = config.get("allowWorkspaceWrites") is True
        # Profiles whose agent the Gateway lets have the tools. An older parent sends none.
        self.tool_profiles = set(config.get("toolProfiles", config["profiles"]))
        names = config.get("names", {})
        self.names = {profile: name for profile, name in names.items()
                      if isinstance(name, str) and 0 < len(name) <= 80}
        if self.default not in config["profiles"] or len(config["profiles"]) > 128:
            raise ValueError()
        if not root.is_absolute() or root.is_symlink() or os.name != "posix":
            raise ValueError()
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.root = root.resolve(strict=True)
        if self.root.stat().st_uid != os.getuid() or self.root.stat().st_mode & 0o077:
            raise ValueError()
        self.homes = {}
        self.workspaces = {}
        for profile, raw in config["profiles"].items():
            if not context.PROFILE_ID.fullmatch(profile) or not Path(raw).is_absolute():
                raise ValueError()
            workspace = Path(raw).resolve()
            if (workspace.parent == workspace or workspace == Path.home()
                    or self.root.is_relative_to(workspace) or workspace.is_relative_to(self.root)):
                raise ValueError()
            home = self.root / profile
            home.mkdir(exist_ok=True, mode=0o700)
            if home.is_symlink():
                raise ValueError()
            self.homes[profile] = home
            self.workspaces[profile] = workspace

        self.current = ContextVar("home", default=self.homes[self.default])
        self.job = ContextVar("job", default=None)
        self.chats = OrderedDict()
        self.registries = {}
        self.notifiers = {}
        # An older parent says nothing, and it called the hooks whenever it started the worker.
        self.observes = config.get("observes", True) is True
        self._install_services(self.observes)
        from project_git import ProjectGit
        from voice import Calls
        self.project_git = ProjectGit(config.get("gitRoots", []), config.get("gitPushTargets", []))
        self.calls = Calls(self.root / "voice.sqlite3")
        self._install_api()

    def _install_services(self, observes):
        # Imports in the plugin ask for homes, never a caller-selected file path.
        module("hermes_constants", get_hermes_home=self.current.get,
               get_default_hermes_root=lambda: self.root,
               get_process_hermes_home=lambda: self.homes[self.default],
               set_hermes_home_override=self.current.set, reset_hermes_home_override=self.current.reset,
               profile_name_for_home=lambda home: self.profile_of(home))
        profiles = module("hermes_cli.profiles", profile_exists=self.homes.__contains__,
                          get_profile_dir=self.homes.__getitem__)
        module("hermes_cli", profiles=profiles)
        module("cron", execution_identity=module("cron.execution_identity", current_cron_execution=self.job.get))
        from loopdy_plugin.store import BighelpStore
        self.store = BighelpStore(self.root / "cards.sqlite3")
        module("loopdy_plugin.adapter", get_service=lambda: SimpleNamespace(store=self.store),
               data_path=lambda: self.root / "cards.sqlite3",
               profile_display_name=lambda name: self.names.get(name) or name.replace("-", " ").title())
        # Bind the HTTP owner before loading any of the plugin's route handlers.
        context.native_context = lambda request: self.owner

        from loopdy_plugin import (agent_board, core_files, managed_notifications, native_device_tools,
                                   native_voice, voice_brief, workspace_root)
        from media import Media

        self.device = native_device_tools
        self.device._HUB.profile_validator = self.homes.__contains__
        self.device._HUB.profile_session_validator = self.owns_session
        self.device._live_sessions_snapshot = self.sessions_snapshot
        self.device._set_registered(True, self.default)
        workspace_root.resolve = self.workspace
        workspace_root.available = lambda: True
        original_secret = workspace_root.is_secret_name
        workspace_root.is_secret_name = lambda name: name.startswith(".") or original_secret(name) or (
            name.lower() in {"openclaw.json", "auth-profiles.json", "credentials.json", "secrets.json"})
        self.media = Media(self)
        core_files._locations = self.locations
        agent_board.identity = self.identity
        voice_brief.read_soul = lambda profile: core_files.read(profile, "soul")["text"][:4096]
        native_voice._HUB.history = self.voice_history

        for profile, home in self.homes.items():
            token = self.current.set(home)
            try:
                notifier = managed_notifications.get_managed_notifications()
                notifier.session_opener = self.open_sessions
                # Without conversation access the Gateway calls none of the plugin's hooks.
                if observes:
                    notifier.producer_loaded(profile, approval_hooks_loaded=True, clarification_producer_loaded=True)
                self.notifiers[profile] = notifier
            finally:
                self.current.reset(token)

    def _install_api(self):
        from loopdy_plugin import html_apps, managed_notifications_api, native_api
        device = self.device
        features = [
            "native-context-v1", "serving-profile-v1", "native-card-templates-v1",
            "native-wiki-v1", "native-wiki-disconnect-v1",
            "bighelp-openclaw-cards-v1", "bighelp-openclaw-notifications-v1", "bighelp-openclaw-main-v1",
            "native-agent-board-v1", "native-agent-board-feedback-v1", "native-agent-board-answers-v1",
            "native-goal-categories-v1", "native-agent-board-goal-categories-v1",
            "native-agent-board-files-v1", "native-people-v1", "native-card-objects-v1",
            "native-app-state-v1", "native-my-templates-v1", "native-html-apps-v1",
            "native-image-drafts-v1", "native-live-alerts-v1", "native-notification-quiet-hours-v1",
            "native-workspace-files-v1", "native-workspace-files-agents-v1", "native-workspace-recent-v1",
            "native-agent-attachments-v1", "native-agent-media-v1",
            device.CAPABILITY, device.LOCATION_CAPABILITY, device.APPEARANCE_CAPABILITY,
            device.AGENTS_CAPABILITY, device.WAIT_CAPABILITY, device.PERMISSION_REQUEST_CAPABILITY,
            *device.KIND_CAPABILITIES.values(),
        ]
        # The older library can still render HTML apps, but not product rows.
        if getattr(html_apps, "PRODUCTS_CAPABILITY", None) == "native-html-products-v1":
            features.append("native-html-products-v1")
        if self.allow_writes:
            features.extend(("native-uploads-v1", "native-uploads-small-pieces-v1"))
        if os.environ.get("OPENAI_API_KEY") or os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY"):
            features.extend(("native-voice-v1", "native-voice-context-v1"))
            if os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY"):
                features.append("native-voice-gemini-v1")
            # A call's lines go into its chat only where the plugin may read and write conversations.
            if self.observes:
                features.append("native-voice-history-v1")
        if self.project_git.enabled:
            features.append("bighelp-openclaw-git-v1")
        self.features = tuple(features)
        self.owner = self.native_context()
        # Include an explicit subset of the stock plugin. Never mount host administration,
        # process restart, sign-in, or installation routes from the Hermes dashboard.
        app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

        @app.get(PREFIX + "/native/context")
        async def read_context(request: Request):
            if request.query_params or await request.body():
                return JSONResponse({"error": {"code": "invalid_request"}}, 422)
            return native_api._response(self.owner.payload(full=context.wants_every_feature(request.headers)),
                                        self.owner)

        # Only the explicit form endpoints use the companion's dashboard contract.
        # Never mount that router or its other (administrative) endpoints.
        from dashboard.plugin_api import form_status, submit_form
        forms = PREFIX + "/generative-ui/v2/forms/{request_id}"
        app.add_api_route(forms + "/status", form_status, methods=["GET"])
        app.add_api_route(forms + "/submit", submit_form, methods=["POST"])

        async def voice(operation: str, request: Request):
            from loopdy_plugin import native_voice
            if operation in ("status", "offer", "transcript"):
                request_id = native_api._precondition(request, self.owner)
                await request.body()  # Cache for the upstream route's second validation.
                model = {"status": native_voice._Status, "offer": native_voice._Offer}.get(operation, native_voice._Transcript)
                fields = await native_api._body(request, model)
                if fields.agentId not in self.homes:
                    raise native_voice._reject("profile_not_found", 404)
                if operation == "transcript":
                    return native_api._response(self.spoken(fields), self.owner, request_id)
                if fields.provider == "codex_subscription":
                    if operation == "offer":
                        raise native_voice._reject("voice_provider_unavailable", 409)
                    value = {"available": False, "enabled": False, "provider": fields.provider,
                             "interruptSupported": False}
                    return native_api._response(value, self.owner, request_id)
            response = await native_voice.request(operation, request)
            if operation == "offer":
                self.calls.offered(fields.agentId + ":" + fields.sessionId, fields.voiceId)
            return response

        for route in native_api.router.routes:
            if route.path == "/native/voice/{operation}" and "native-voice-v1" not in self.features:
                continue
            if route.path in NATIVE_POST_ROUTES and "POST" in route.methods:
                endpoint = voice if route.path == "/native/voice/{operation}" else route.endpoint
                app.router.add_api_route(PREFIX + route.path, endpoint, methods=["POST"],
                                         response_model=None, route_class_override=native_api._NativeRoute)
        import wiki
        wiki.mount(app, PREFIX, self)
        # Preserve upstream response models, dependencies and validation on
        # reviewed notification routes, without inheriting new routes/methods.
        notifications = copy(managed_notifications_api.router)
        notifications.routes = []
        for route in managed_notifications_api.router.routes:
            methods = NOTIFICATION_ROUTES.get(route.path, set()) & route.methods
            if methods:
                reviewed = copy(route)
                reviewed.methods = methods
                notifications.routes.append(reviewed)
        app.include_router(notifications, prefix=PREFIX)
        self.project_git.mount(app, PREFIX, self)
        self.app = app

    def native_context(self):
        # The routes work without the tools, so the app needs its own word for "the bot
        # can call them": the Gateway offers them only to an agent its tool lists name.
        tools = "bighelp-openclaw-tools-v1"
        if self.default in self.tool_profiles:
            return context.NativeContext(None, None, None, self.default, (*self.features, tools),
                                         context.RUNTIME_ID)
        return context.NativeContext(None, None, None, self.default, self.features, context.RUNTIME_ID,
                                     ((tools, "tools_not_allowed"),))

    def profile_of(self, home):
        return next((p for p, path in self.homes.items() if home == path), None)

    def workspace(self, profile):
        from loopdy_plugin.workspace_root import Workspace
        path = self.workspaces.get(profile)
        if path is None or not path.is_dir() or path.resolve() != path:
            raise context.NativeAPIError(409, "workspace_unavailable", "The workspace is unavailable.")
        return Workspace(path, "config", in_hermes_folder=True)

    def locations(self, profile, session=None):
        from loopdy_plugin import core_files
        if profile not in self.homes or (session and not self.owns_session(profile, session)):
            raise core_files.CoreFileError("not_found")
        root = self.workspace(profile).root
        return {kind: (root / name, root.name if kind == "agents" else None)
                for kind, name in core_files.NAMES.items()}

    def identity(self, profile):
        from loopdy_plugin import core_files
        return {kind: {key: row.get(key, 0) for key in ("text", "truncated", "updatedAt")}
                for kind in ("soul", "memory", "user") for row in [core_files.read(profile, kind)]}

    def sessions_snapshot(self):
        return {chat.runtime: {"session_key": session, "profile_home": str(self.homes[profile])}
                for (profile, session), chat in tuple(self.chats.items())}

    def owns_session(self, profile, session):
        return (profile, session) in self.chats or any(
            p == profile and chat.runtime == session for (p, _), chat in tuple(self.chats.items()))

    def open_sessions(self, profile, callback, *, read_only):
        if not read_only or profile not in self.homes:
            raise LookupError()

        def get_session(session):
            chat = self.chats.get((profile, session))
            return {"id": session, "profile_name": profile, "source": chat.source} if chat else None

        return callback(SimpleNamespace(get_session=get_session))

    def voice_history(self, profile, session):
        from loopdy_plugin import voice_history
        chat = self.chats.get((profile, session))
        if not chat:
            return voice_history.Snapshot()
        rows = tuple(chat.history)
        # The request a turn still works on, so the voice model knows not to ask for it again.
        working = rows[-1]["text"] if chat.running and rows and rows[-1]["role"] == "user" else ""
        return voice_history.Snapshot(voice_history.fit(reversed(rows)),
                                      working=" ".join(working.split())[:voice_history.MAX_WORKING_CHARS])

    def spoken(self, fields):
        """Which of a call's finished lines its chat takes now. The Gateway side writes them: "lines" is for it."""
        from loopdy_plugin import native_voice, voice_history
        from voice import UnknownCall
        if voice_history.CAPABILITY not in self.features:
            raise native_voice._reject("voice_history_unavailable", 503)
        if not self.owns_session(fields.agentId, fields.sessionId):
            raise context.NativeAPIError(409, "voice_chat_unavailable", "The chat can't take the call's words right now.")
        try:
            lines, known = self.calls.claim(fields.agentId + ":" + fields.sessionId, fields.voiceId,
                                            [item.model_dump() for item in fields.items])
        except UnknownCall:
            # A call the Gateway runs itself keeps its own words.
            raise context.NativeAPIError(409, "voice_call_unknown", "This call's words aren't saved here.") from None
        return {"voiceId": fields.voiceId, "saved": [line["id"] for line in lines], "known": known, "lines": lines}

    def registry(self, profile):
        from registry import Registry
        if profile not in self.registries:
            self.registries[profile] = Registry(profile, self.store)
        return self.registries[profile]

    async def http(self, data):
        parts = urlsplit(data["path"])
        path = parts.path
        if (parts.netloc or parts.scheme or parts.fragment or not path.startswith(PREFIX + "/")
                or not re.fullmatch(r"[/A-Za-z0-9._-]+", path) or ".." in path):
            raise ValueError()
        segments = path.removeprefix(PREFIX + "/native/").split("/")
        if len(segments) == 2 and segments[0] in NATIVE_OPERATIONS and segments[1] not in NATIVE_OPERATIONS[segments[0]]:
            return {"status": 404, "headers": {"content-type": "application/json"},
                    "body": base64.b64encode(b'{"error":{"code":"operation_not_found","message":"The operation is not supported."}}').decode("ascii")}
        query = parse_qs(parts.query, keep_blank_values=True, max_num_fields=8)
        profile = self.default
        if path.startswith(PREFIX + "/notifications/") and query:
            if set(query) != {"profile"} or len(query["profile"]) != 1:
                raise ValueError()
            profile = query["profile"][0]
        if profile not in self.homes:
            return {"status": 404, "headers": {}, "body": ""}
        body = base64.b64decode(data.get("body", ""), validate=True)
        if len(body) > 4 * 1024 * 1024:
            return {"status": 413, "headers": {}, "body": ""}
        headers = {key.lower(): value for key, value in data.get("headers", {}).items() if key.lower() in HEADERS}
        token = self.current.set(self.homes[profile])
        try:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=self.app),
                                         base_url="http://bighelp.invalid") as client:
                response = await client.request(data["method"], data["path"], headers=headers, content=body)
            if response.status_code == 422 and not path.startswith(PREFIX + "/native/"):
                # FastAPI's default validation error includes the submitted values.
                return {"status": 422, "headers": {}, "body": ""}
            return {"status": response.status_code, "headers": dict(response.headers),
                    "body": base64.b64encode(response.content).decode("ascii")}
        finally:
            self.current.reset(token)

    async def dispatch(self, data):
        import asyncio
        op = data["op"]
        if op == "init":
            return {"tools": list(self.registry(self.default).tools.values()),
                    "capabilities": self.owner.payload()["features"]}
        if op == "http":
            return await self.http(data)
        if op == "tools":
            self.tool_profiles = set(data["profiles"]) & set(self.homes)
            self.owner = self.native_context()
            return True
        profile, session = data["profile"], data["sessionId"]
        if profile not in self.homes or not SCOPE.fullmatch(session):
            raise ValueError()
        key = (profile, session)
        if op == "session":
            runtime = data.get("runtimeId") or session
            if not SCOPE.fullmatch(runtime):
                raise ValueError()
            chat = self.chats.setdefault(key, Chat(runtime))
            chat.runtime = runtime
            chat.source = "cron" if data.get("source") == "cron" else "bighelp"
            self.chats.move_to_end(key)
            if "history" in data:
                chat.history.clear()
                for message in data["history"][-50:]:
                    chat.append(message.get("role"), message.get("content"))
            if len(self.chats) > 256:
                self.chats.popitem(last=False)
            return True
        if op == "voice_release":
            # The Gateway could not write these lines: the app's next send may claim them again.
            self.calls.release(profile + ":" + session, data["voiceId"], [str(item) for item in data["ids"]][:32])
            return True
        chat = self.chats[key]
        self.chats.move_to_end(key)
        token = self.current.set(self.homes[profile])
        try:
            registry = self.registry(profile)
            if op == "event":
                return await asyncio.to_thread(self.event, data, chat, registry)
            if op != "tool":
                raise ValueError()
            name, args = data["name"], data["args"]
            turn = data.get("runId") or chat.turn or session
            call = data.get("toolCallId") or str(data["id"])
            if name.startswith("iphone_"):
                try:
                    operation, arguments = self.device._operation_for_tool(name, args)
                    result = await self.device._HUB.execute(profile=profile, session_id=session, turn_id=turn,
                                                            tool_call_id=call, operation=operation,
                                                            arguments=arguments)
                except self.device.NativeDeviceToolError as error:
                    result = self.device._failed_result(None, error.code)
                return json.dumps(result, separators=(",", ":"))
            return await asyncio.to_thread(registry.invoke, name, args, session, turn, call,
                                           data.get("resultLimit"))
        finally:
            self.current.reset(token)

    def event(self, data, chat, registry):
        name, session = data["name"], data["sessionId"]
        if name == "brief":
            return registry.brief(session)
        profile = data["profile"]
        text = data.get("text", "")
        if name == "start":
            chat.turn = data.get("runId") or str(uuid.uuid4())
            chat.append("user", text)
        elif name == "end":
            chat.append("assistant", text)
        if name in ("start", "end", "error", "cancel"):
            chat.running = name == "start"
        turn = data.get("runId") or chat.turn
        payload = dict(platform="bighelp", profile_name=profile, session_id=session, turn_id=turn)
        hooks = OBSERVED.get(name, ())
        if name in ("start", "end", "error", "cancel"):
            payload.update(user_message=text if name == "start" else "", assistant_response=text if name == "end" else "",
                           completed=name == "end", interrupted=name == "cancel", failed=name == "error")
            if name == "error":
                # The notifier skips a failure that has no words.
                payload["error"] = text or "The reply could not be finished."
        elif name in ("tool_start", "tool_end"):
            tool = data.get("tool", "")
            payload.update(tool_name=TOOL_NAMES.get(tool, tool), tool_call_id=call_id(data.get("toolCallId")), args={})
            if tool == "ask_user":
                # The words the person is asked, for the alert and the card.
                payload["args"] = {"questions": [
                    {"question": row} for row in data.get("questions", ())[:8] if isinstance(row, str)]}
        elif name in ("approval_request", "approval_response"):
            # OpenClaw's own approval wait for a command on the Gateway's host: one request, never coalesced.
            payload.update(tool_call_id=call_id(data.get("toolCallId")), surface="gateway", coalesced=False,
                           command=str(data.get("command") or "")[:2000], description="")
            if name == "approval_response":
                payload["choice"] = APPROVAL_CHOICES.get(data.get("decision"), "timeout")
        elif name in ("helper_start", "helper_end"):
            # A helper is told for the chat and the turn that asked for it.
            payload = dict(platform="bighelp", profile_name=profile, parent_session_id=session, parent_turn_id=turn,
                           child_session_id=data.get("child", ""), child_goal=str(data.get("goal") or "")[:400],
                           child_status=data.get("status", ""))
        elif name == "model":
            payload.update(model=data.get("model", ""), context_length=data.get("window"),
                           usage={"prompt_tokens": data.get("used")})
        elif name == "scheduled":
            # A scheduled task's run, told once when it ends: its reply, or why it failed.
            failed = data.get("failed") is True
            payload.update(platform="cron", user_message="", assistant_response="" if failed else text,
                           completed=not failed, interrupted=False, failed=failed)
            if failed:
                payload["error"] = text or "The scheduled task could not finish."
            hooks = ("on_session_end",) if failed else ("post_llm_call", "on_session_end")
            job = data.get("jobId")
            # The alert's link names the job: the notifier asks which job this run is of.
            self.job.set(SimpleNamespace(job_id=job, profile=profile) if isinstance(job, str) else None)
        for hook in hooks:
            for observe in registry.hooks[hook]:
                if observe.__module__ == "loopdy_plugin.agent_board":
                    observe(**payload)
            self.notifiers[profile].observe(hook, profile=profile, **payload)
        return ""

    def close(self):
        self.device._HUB.close_all()
        self.device._set_registered(False)
        for service in self.notifiers.values():
            service.close()
