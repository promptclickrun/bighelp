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
            "its own line. Use only tools available in this chat. Ask before making changes on a "
            "person's device. Never ask for passwords or keys in chat.",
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
    if len(text) > limit:
        return json.dumps({"error": f"This card is too large for this chat: its result is {len(text):,} "
                           f"characters and the model reads at most {limit:,} characters of one. Call the tool "
                           "again with a smaller card: fewer rows, points or elements, or shorter text."})
    return text


CARD_INSTRUCTION = (
    "Calling the renderer does not display the card. Include display_markdown exactly once in the "
    "assistant answer, unchanged. If this result was shortened (a notice says characters were left "
    "out), don't use it: call the tool again with a smaller card."
)
