"""Adapt the companion's profile-bound tool factories to the OpenClaw plugin SDK."""
from __future__ import annotations

from collections import defaultdict
import json
import re

from loopdy_plugin import agent_board, device_tools, html_apps, image_drafts, notify_tool, people, tools
from loopdy_plugin.store import BighelpStore


class Registry:
    def __init__(self, profile, store=BighelpStore):
        self.profile_name = profile
        self.tools = {}
        self.handlers = {}
        self.hooks = defaultdict(list)
        # Description-only registration uses the class, so inspecting the plugin never creates a store.
        tools.register(self, profile=profile, store=store)
        for module in (agent_board, people, device_tools, html_apps, image_drafts, notify_tool):
            module.register(self)

    def register_tool(self, *, name, schema, handler, **kwargs):
        # Hermes-specific progressive disclosure isn't part of OpenClaw.
        description = re.sub(r"When Hermes has progressively disclosed .*?another tool\.", "",
                             schema["description"], flags=re.S)
        self.tools[name] = {**schema, "description": description.strip()}
        self.handlers[name] = handler

    def register_hook(self, name, observer):
        self.hooks[name].append(observer)

    def register_skill(self, *args, **kwargs):
        # OpenClaw discovers skills on disk, independently of the tool factories.
        pass

    def brief(self, session_id):
        notes = [
            "This conversation is in Bighelp on OpenClaw. Use Markdown. Return a card tool's "
            "display_markdown exactly once. Wait for form answers in the user's next message. "
            "Share a workspace file using MEDIA:/absolute/path on "
            "its own line. A line that starts with @file: in a message names a file the person sent, at "
            "that path on this computer: read it with your own tools. Use only tools available in this "
            "chat. Ask before making changes on a person's device. Never ask for passwords or keys in chat.",
            people.brief_line({"session_id": session_id, "profile_name": self.profile_name}),
        ]
        for observer in self.hooks["pre_llm_call"]:
            if observer.__module__ in (people.__name__, image_drafts.__name__):
                extra = observer(session_id=session_id, platform="bighelp")
                if extra:
                    notes.append(extra["context"])
        return "\n".join(notes)

    def invoke(self, name, args, session_id, turn_id, call_id):
        if name == "bighelp_board":
            # The upstream renderer reads a local image path directly. Only allow URL references.
            images = args.get("images")
            if images and (not isinstance(images, list) or not all(
                    isinstance(i, str) and i.startswith("https://") for i in images)):
                return json.dumps({"error": "Use HTTPS image URLs or attach workspace files."})
        return self.handlers[name](args, session_id=session_id, turn_id=turn_id, tool_call_id=call_id)
