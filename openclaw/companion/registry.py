"""Adapt the companion's profile-bound tool factories to the OpenClaw plugin SDK."""
from __future__ import annotations

from collections import defaultdict
import json
from pathlib import Path
import re

from loopdy_plugin import (agent_board, device_tools, html_apps, image_drafts, notify_tool, people,
                           template_tools, tools)
from loopdy_plugin.store import BighelpStore


# Only tools reviewed for this Gateway may be registered, regardless of how
# many new tools the reusable library adds in future releases.
EXPOSED_TOOLS = frozenset(json.loads(
    (Path(__file__).resolve().parent.parent / "openclaw.plugin.json").read_text(encoding="utf-8")
)["contracts"]["tools"])


# How Hermes reaches a tool it disclosed late, and a Hermes skill. OpenClaw's own
# Tool Search is described once, in the plugin's prompt guidance.
HERMES_WORDING = (
    r"When Hermes has progressively disclosed .*?another tool\.",
    r"(?:When Hermes has progressively disclosed this tool|When progressively disclosed|"
    r"If Hermes has progressively disclosed this tool), (?:use|run it through) tool_search, "
    r"tool_describe,? and tool_call[^.]*\.",
    r"Call this tool directly; it must not be routed through[^.]*\.",
    r"Call it directly when it is in your tool list; when Hermes has hidden it, use tool_search, "
    r"tool_describe and tool_call[^.]*\.",
    r"; see the bighelp-feed-and-ideas skill",
)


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
        # The Template Catalog, to search, read and fill. Making an agent from a template is done in
        # the app: the tool for it creates a Hermes profile behind Hermes' own approval prompt.
        template_tools.register(self, tools=template_tools.TemplateTools(
            catalog=lambda: template_tools.catalog_client().catalog(), allowed=lambda: False,
            approve=lambda *_: {"approved": False}, unattended=lambda: "approvals_unavailable", profiles=None))

    def register_tool(self, *, name, schema, handler, **kwargs):
        if name not in EXPOSED_TOOLS:
            return
        description = schema["description"]
        for pattern in HERMES_WORDING:
            description = re.sub(pattern, "", description, flags=re.S)
        tool = {**schema, "description": re.sub(r"  +", " ", description).strip()}
        if name == "bighelp_board":
            # invoke() refuses a local path here, so the tool must not offer one.
            tool = json.loads(json.dumps(tool))
            tool["parameters"]["properties"]["images"]["description"] = "https URLs of pictures."
        self.tools[name] = tool
        self.handlers[name] = handler

    def register_hook(self, name, observer):
        self.hooks[name].append(observer)

    def register_skill(self, *args, **kwargs):
        # OpenClaw discovers skills on disk, independently of the tool factories.
        pass

    def brief(self, session_id):
        # What holds with or without the tools. The tools' own guidance is in the system
        # prompt (brief.mjs), only for a run that can call them.
        notes = [
            "This conversation is in Bighelp on OpenClaw. Use Markdown. Share a workspace file using "
            "MEDIA:/absolute/path on its own line. A line that starts with @file: in a message "
            "names a file the person sent, at that path on this computer: read it with your own tools. "
            "Never ask for passwords or keys in chat.",
            people.brief_line({"session_id": session_id, "profile_name": self.profile_name}),
        ]
        for observer in self.hooks["pre_llm_call"]:
            if observer.__module__ in (people.__name__, image_drafts.__name__):
                extra = observer(session_id=session_id, platform="bighelp")
                if extra:
                    notes.append(extra["context"])
        return "\n".join(notes)

    def invoke(self, name, args, session_id, turn_id, call_id, limit=None):
        if name == "bighelp_board":
            # The upstream renderer reads a local image path directly. Only allow URL references.
            images = args.get("images")
            if images and (not isinstance(images, list) or not all(
                    isinstance(i, str) and i.startswith("https://") for i in images)):
                return json.dumps({"error": "Use HTTPS image URLs or attach workspace files."})
        try:
            result = self.handlers[name](args, session_id=session_id, turn_id=turn_id, tool_call_id=call_id)
        except ValueError as error:
            # The renderers refuse with words written for the model. Hermes returns them
            # as the tool's result, so the model can correct its call.
            return failure(type(error).__name__ + ": " + str(error)[:2000])
        except Exception as error:
            # Anything else can name a path or a stored value.
            return failure(type(error).__name__)
        return delivery(result, limit)


# OpenClaw never gives a model more of one tool result than this, and less for a
# model with a smaller context window. It cuts the middle out of a longer result.
RESULT_LIMIT = 64_000


def failure(reason):
    return json.dumps({"error": "Tool execution failed: " + reason}, ensure_ascii=False)


def delivery(result, limit):
    """A renderer's result with one copy of the card, or a refusal when the model can't read all of it."""
    try:
        value = json.loads(result) if isinstance(result, str) else None
    except ValueError:
        return result
    if not isinstance(value, dict) or not isinstance(value.get("display_markdown"), str) or "card" not in value:
        return result
    # The instruction goes first: a model still reads it in a result OpenClaw shortened.
    rest = {key: item for key, item in value.items() if key not in ("card", "display_markdown", "instruction")}
    text = json.dumps({"instruction": CARD_INSTRUCTION, **rest, "display_markdown": value["display_markdown"]},
                      ensure_ascii=False, separators=(",", ":"))
    limit = min(limit, RESULT_LIMIT) if isinstance(limit, int) and limit > 0 else RESULT_LIMIT
    if len(text) >= limit:
        return json.dumps({"error": f"This card is too large for this chat: its result is {len(text):,} "
                           f"characters and the model reads at most {limit:,} characters of one. Call the tool "
                           "again with a smaller card: fewer rows, points or elements, or shorter text."})
    return text


CARD_INSTRUCTION = (
    "Calling the renderer does not display the card. Include display_markdown exactly once in the "
    "assistant answer, unchanged. If this result was shortened (a notice says characters were left "
    "out), don't use it: call the tool again with a smaller card."
)
