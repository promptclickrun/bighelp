"""MEDIA: delivery for OpenClaw. The app supplies a message copy, never file authority."""
from collections import OrderedDict
import mimetypes
from pathlib import Path
import re
import threading
import uuid

from host import module
from loopdy_plugin import native_attachments, workspace_artifacts
from loopdy_plugin.native_context import NativeAPIError


TAG = re.compile(r"^MEDIA:(?P<path>/[^\r\n\0]{1,4096})$", re.M)
MAX_CACHE_BYTES = 128 * 1024 * 1024


class Media:
    def __init__(self, host):
        self.host = host
        self.lock = threading.Lock()
        self.cache = OrderedDict()
        self.size = 0
        base = module("gateway.platforms.base", BasePlatformAdapter=self, MEDIA_TAG_CLEANUP_RE=TAG,
                      _normalize_media_tag_path=str.strip, _path_under_denied_prefix=self.denied)
        module("gateway", platforms=module("gateway.platforms", base=base))
        native_attachments.emitted_by_session = self.emitted
        native_attachments.attachment_store = lambda: self
        native_attachments.recent = self.recent

    def denied(self, raw):
        # image_drafts also verifies the exact source in this conversation, before reading it.
        return not any(Path(raw).is_relative_to(home / "bighelp" / "phone-photos")
                       for home in self.host.homes.values())

    def emitted(self, database, stored, wanted):
        profile = self.host.profile_of(database.parent)
        chat = self.host.chats.get((profile, stored))
        if not chat:
            return set()
        return set(wanted).intersection(
            path for row in tuple(chat.history) if row["role"] == "assistant"
            for path in native_attachments._media_paths(row["text"]))

    @staticmethod
    def extract_media(text):
        return [(path.strip(), False) for path in TAG.findall(text)], TAG.sub("", text).strip()

    def validate_media_delivery_path(self, path):
        profile = self.host.profile_of(self.host.current.get())
        try:
            if Path(path).is_absolute() and TAG.fullmatch("MEDIA:" + path):
                # Check again at delivery, using descriptor-relative opens on every path component.
                workspace_artifacts.read_confined(profile, path, 50 * 1024 * 1024)
                return path
        except (NativeAPIError, OSError, ValueError):
            pass
        return None

    @staticmethod
    def filter_media_delivery_paths(paths):
        return paths

    def _cache(self, profile, path, limit):
        from loopdy_plugin.attachments import _safe_filename
        content, modified = workspace_artifacts.read_confined(profile, path, limit)
        name = _safe_filename(Path(path).name)
        mime = mimetypes.guess_type(name)[0] or "application/octet-stream"
        key = uuid.uuid4().hex
        with self.lock:
            self.size += len(content)
            self.cache[profile, key] = content, mime
            while self.size > MAX_CACHE_BYTES or len(self.cache) > 512:
                self.size -= len(self.cache.popitem(last=False)[1][0])
        return {"id": key, "name": name, "mime_type": mime, "size": len(content)}, modified

    def resolve(self, *, profile, session_id, items, max_bytes=None, stamp=""):
        from loopdy_plugin.attachments import MAX_ARTIFACT_BYTES, MAX_ATTACHMENTS_PER_ITEM
        result = []
        for item in items:
            media, cleaned = self.extract_media(item["text"])
            files, refused = [], []
            for path, _ in media[:MAX_ATTACHMENTS_PER_ITEM]:
                try:
                    entry, _ = self._cache(profile, native_attachments._canonical(path),
                                           max_bytes or MAX_ARTIFACT_BYTES)
                    files.append(entry)
                except (NativeAPIError, OSError, ValueError) as error:
                    code = "too_large" if getattr(error, "code", "") == "file_too_large" else "refused"
                    refused.append({"name": Path(path).name, "reason": code})
            result.append({"text": cleaned, "attachments": files, "unavailable": refused})
        return result

    def read(self, *, profile, attachment_id):
        with self.lock:
            content = self.cache.get((profile, attachment_id))
        if content is not None:
            return {"content": content[0], "mime_type": content[1]}
        return None

    def recent(self, body):
        from loopdy_plugin.attachments import MAX_ARTIFACT_BYTES
        seen, items = set(), []
        for (profile, session), chat in reversed(tuple(self.host.chats.items())):
            if profile != body.agentId:
                continue
            for row in reversed(tuple(chat.history)):
                if row["role"] != "assistant":
                    continue
                for path in native_attachments._media_paths(row["text"]):
                    if path in seen or not native_attachments._is_media(path):
                        continue
                    seen.add(path)
                    try:
                        entry, modified = self._cache(profile, path, MAX_ARTIFACT_BYTES)
                    except (NativeAPIError, OSError, ValueError):
                        continue
                    items.append({"id": entry["id"], "fileName": entry["name"], "mimeType": entry["mime_type"],
                                  "byteCount": entry["size"], "storedId": session, "createdAt": modified})
                    if len(items) == body.limit:
                        return {"items": items}
        return {"items": items}
