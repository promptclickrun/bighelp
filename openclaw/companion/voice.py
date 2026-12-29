"""The calls this worker offered, and the spoken lines of each that its chat holds already.

The app sends a call's finished lines to ``voice/transcript``. The worker says which of them are new, and
the Gateway side writes those into the chat: OpenClaw owns the transcript. A line is claimed before it is
written and released only when the write fails, as the companion does on Hermes, so a repeated send never
doubles a line.

Only a call offered here is taken. A call the Gateway runs itself (native Talk) saves its own lines, and
the app can't tell this route which kind a call was.
"""
from __future__ import annotations

from contextlib import closing
import sqlite3
import time

from loopdy_plugin import voice_history


class UnknownCall(Exception):
    pass


class Calls:
    def __init__(self, path):
        self.path = path
        self.ledger = voice_history._Ledger(path)
        with self._db() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS offered(
                chat TEXT NOT NULL, voice TEXT NOT NULL, at REAL NOT NULL, PRIMARY KEY (chat, voice))""")

    def _db(self):
        db = sqlite3.connect(self.path, timeout=10)
        db.isolation_level = None
        return closing(db)

    def offered(self, chat, voice, now=None):
        now = now or time.time()
        with self._db() as db:
            db.execute("INSERT OR REPLACE INTO offered VALUES (?, ?, ?)", (chat, voice, now))
            db.execute("DELETE FROM offered WHERE at < ?", (now - voice_history.KEEP_SAVED_SECONDS,))

    def claim(self, chat, voice, items, now=None):
        """The lines to write now, each with the text and time the chat keeps, and the IDs it has already."""
        now = now or time.time()
        with self._db() as db:
            if not db.execute("SELECT 1 FROM offered WHERE chat = ? AND voice = ?", (chat, voice)).fetchone():
                raise UnknownCall()
        lines, known = [], []
        for item in items:
            text = voice_history._CONTROL.sub(" ", item["text"]).strip()
            if not text or not self.ledger.claim(chat, voice, item["id"], now):
                known.append(item["id"])
                continue
            if item["role"] == "assistant" and item.get("interrupted") and not text.endswith("…"):
                text += "…"  # The person cut the reply off here.
            at = item.get("at")
            said = min(now, max(now - voice_history.MAX_ITEM_AGE_SECONDS, float(at))) if isinstance(at, (int, float)) else now
            lines.append({"id": item["id"], "role": item["role"], "text": text, "at": said})
        self.ledger.prune(now)
        return lines, known

    def release(self, chat, voice, ids):
        for item in ids:
            self.ledger.release(chat, voice, item)
