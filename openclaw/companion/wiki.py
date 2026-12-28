"""Personal Gateway Wiki grants. The only eligible root is an existing wiki/
folder in the selected agent's workspace, or a folder beneath it. No path
from a request is ever interpreted relative to the process working directory.
"""
from __future__ import annotations

import asyncio
import base64
from contextlib import closing, contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import time
import uuid

from fastapi import Request
from pydantic import RootModel, StrictInt, StrictStr
from loopdy_plugin.native_api import _body, _precondition, _response, _NativeRoute
from loopdy_plugin.native_context import NativeAPIError

CHUNK, EDIT, READ = 65536, 1 << 20, 8 << 20
TEXT = {".md", ".markdown"}
IMAGE = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic"}
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
FIELDS = {
    "roots": "", "connect": "folderPath", "resolve": "folderPath", "disconnect": "wikiId",
    "list": "wikiId path offset limit query", "search": "wikiId query mode offset limit",
    "read": "wikiId path offset limit", "image": "wikiId path offset limit",
    "save/begin": "operationId wikiId path baseRevision totalBytes sha256",
    "save/chunk": "operationId offset data", "save/status": "operationId", "save/commit": "operationId",
}


def reject(code="INVALID_PATH"):
    raise NativeAPIError(409, code, "This Wiki request could not be completed.")


def parts(value, *, root=False):
    if root and not value:
        return []
    names = value.split("/")
    if (len(names) > 32 or len(value.encode()) > 4096 or
            any(not n or n.startswith(".") or len(n.encode()) > 255 or
                re.search(r"[\x00-\x1f\x7f-\x9f:\\\\]", n) for n in names)):
        reject()
    return names


@contextmanager
def directory(path, names):
    """Resolve every component relative to an already opened directory."""
    fd = os.dup(path) if isinstance(path, int) else os.open(path, DIR_FLAGS)
    try:
        for name in names:
            child = os.open(name, DIR_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def identity(fd):
    info = os.fstat(fd)
    return f"{info.st_dev}.{info.st_ino}"


def read(fd, name):
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            reject()
        data = source.read(READ + 1)
        if len(data) > READ:
            reject("FILE_TOO_LARGE")
        return data


def revision(grant, data):
    return "wiki-v1:" + grant["generation"] + ":" + sha256(data).hexdigest()


def entries(fd, folder):
    result = []
    with os.scandir(fd) as stream:
        for index, item in enumerate(stream):
            if index >= 10000:
                reject("QUOTA_EXCEEDED")
            try:
                parts(item.name)
            except (NativeAPIError, UnicodeError):
                continue
            info = item.stat(follow_symlinks=False)
            is_dir = stat.S_ISDIR(info.st_mode)
            if not is_dir and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                               or Path(item.name).suffix.lower() not in TEXT | IMAGE):
                continue
            result.append(dict(name=item.name, path=folder + "/" + item.name if folder else item.name,
                               kind="directory" if is_dir else "file", size=None if is_dir else info.st_size))
    return sorted(result, key=lambda item: (item["kind"], item["name"]))


def paged(items, fields):
    offset, limit = fields["offset"], fields["limit"]
    if limit != 100 or offset > len(items):
        reject()
    return items[offset:offset+limit], offset+limit if offset+limit < len(items) else None


def search(fd, grant, fields):
    query, mode = fields["query"], fields["mode"]
    if not query or len(query.encode()) > 512 or mode not in {"name", "content"}:
        reject()
    matches, pending = [], [""]
    budget, count = 32 * EDIT, 0
    complete = True
    while pending:
        folder = pending.pop()
        with directory(fd, parts(folder, root=True)) as here:
            for row in entries(here, folder):
                count += 1
                if count > 5000 or budget < 0:
                    complete = False
                    pending.clear()
                    break
                path = row["path"]
                if row["kind"] == "directory":
                    if len(path.split("/")) < 32:
                        pending.append(path)
                    else:
                        complete = False
                    continue
                if Path(path).suffix.lower() not in TEXT:
                    continue
                if mode == "name" and query.casefold() not in row["name"].casefold():
                    continue
                if row["size"] > READ:
                    complete = False
                    continue
                data = read(here, row["name"])
                budget -= len(data)
                snippet = None
                if mode == "content":
                    text = data.decode("utf-8", errors="replace")
                    pos = text.casefold().find(query.casefold())
                    if pos < 0:
                        continue
                    snippet = text[max(0, pos-40):pos+120]
                matches.append(dict(path=path, title=row["name"], snippet=snippet, revision=revision(grant, data)))
    page, next_offset = paged(matches, fields)
    return dict(wikiId=grant["wikiId"], query=query, mode=mode, matches=page, nextOffset=next_offset,
                isComplete=complete)


def browse(fd, grant, op, fields):
    if op == "search":
        return search(fd, grant, fields)
    path, offset = fields["path"], fields["offset"]
    names = parts(path, root=op == "list")
    result = dict(wikiId=grant["wikiId"], path=path, offset=offset)
    if op == "list":
        with directory(fd, names) as here:
            rows = entries(here, path)
        page, next_offset = paged(rows, fields)
        result.update(entries=page, nextOffset=next_offset, total=len(rows), limit=fields["limit"],
                      parent=path.rpartition("/")[0] if path else None,
                      revision=revision(grant, json.dumps(rows, sort_keys=True).encode()))
    else:
        if Path(path).suffix.lower() not in (TEXT if op == "read" else IMAGE) or fields["limit"] != CHUNK:
            reject()
        with directory(fd, names[:-1]) as here:
            data = read(here, names[-1])
        if offset > len(data):
            reject()
        result.update(availability="available", size=len(data), revision=revision(grant, data),
                      data=base64.b64encode(data[offset:offset+CHUNK]).decode(),
                      nextOffset=offset+CHUNK if offset+CHUNK < len(data) else None)
    if fields.get("revision", result["revision"]) != result["revision"]:
        reject("REVISION_STALE")
    return result


def publish(fd, grant, spec, data):
    """Publish complete Markdown only. No new directories or symlink traversal."""
    if sha256(data).hexdigest() != spec["sha256"] or len(data) != spec["totalBytes"]:
        reject("OPERATION_CONFLICT")
    data.decode("utf-8")
    *parents, name = parts(spec["path"])
    base = spec["baseRevision"]
    with directory(fd, parents) as here:
        creating = base == "wiki-new-v1:" + grant["generation"]
        temp = ".bighelp-" + uuid.uuid4().hex
        handle = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=here)
        try:
            with os.fdopen(handle, "wb") as out:
                out.write(data)
                out.flush()
                os.fsync(out.fileno())
            try:
                current = read(here, name)
            except FileNotFoundError:
                current = None
            # After a worker restart the intended bytes can already be present.
            if current == data:
                return "committed"
            if creating:
                try:
                    os.link(temp, name, src_dir_fd=here, dst_dir_fd=here, follow_symlinks=False)
                except FileExistsError:
                    return "conflict"
            elif current is not None and revision(grant, current) == base:
                info = os.stat(name, dir_fd=here, follow_symlinks=False)
                if info.st_uid != os.getuid() or info.st_mode & 0o200 == 0:
                    reject("READ_ONLY")
                os.chmod(temp, stat.S_IMODE(info.st_mode) & 0o666, dir_fd=here)
                os.replace(temp, name, src_dir_fd=here, dst_dir_fd=here)
            else:
                return "conflict"
        finally:
            try:
                os.unlink(temp, dir_fd=here)
            except FileNotFoundError:
                pass
        os.fsync(here)
        return "committed"


class Wiki:
    def __init__(self, host):
        self.host = host
        self.lock = asyncio.Lock()

    async def run(self, op, fields):
        async with self.lock:
            try:
                return await asyncio.to_thread(self.dispatch, op, fields)
            except (OSError, ValueError, UnicodeError, sqlite3.Error):
                reject("WIKI_NOT_ALLOWED")

    def dispatch(self, op, f):
        profile = f.get("agentId")
        if profile not in self.host.homes or op not in FIELDS:
            reject("WIKI_NOT_ALLOWED")
        expected = {"agentId", *FIELDS[op].split()}
        if op in {"list", "read", "image"} and "revision" in f:
            expected.add("revision")
        if set(f) != expected:
            reject()
        for key, value in f.items():
            if key in {"offset", "limit", "totalBytes"}:
                if type(value) is not int or not 0 <= value <= READ:
                    reject()
            elif not isinstance(value, str):
                reject()
        workspace = self.host.workspace(profile).root
        with closing(sqlite3.connect(self.host.homes[profile] / "wiki.sqlite3")) as db, db:
            db.execute("CREATE TABLE IF NOT EXISTS roots(id TEXT PRIMARY KEY, path TEXT UNIQUE, inode TEXT)")
            db.execute("CREATE TABLE IF NOT EXISTS saves(id TEXT PRIMARY KEY, root TEXT, spec TEXT, "
                       "data BLOB, state TEXT, modified REAL)")
            db.execute("BEGIN IMMEDIATE")
            roots = {key: (path, inode) for key, path, inode in db.execute("SELECT * FROM roots")}
            if op in {"connect", "resolve"}:
                path = f["folderPath"]
                key = next((k for k, row in roots.items() if row[0] == path), None)
                if key is not None:
                    with self.open_root(workspace, path) as fd:
                        if identity(fd) != roots[key][1]:
                            reject("REVISION_STALE")
                else:
                    if op == "resolve" or len(roots) >= 32:
                        reject("WIKI_NOT_ALLOWED")
                    with self.open_root(workspace, path) as fd:
                        key = uuid.uuid4().hex
                        roots[key] = (path, identity(fd))
                    db.execute("INSERT INTO roots VALUES (?,?,?)", (key, *roots[key]))
                return self.grant(key, path)
            if op == "roots":
                grants = []
                for key, (path, inode) in roots.items():
                    try:
                        with self.open_root(workspace, path) as fd:
                            if identity(fd) == inode:
                                grants.append(self.grant(key, path))
                                continue
                    except (NativeAPIError, FileNotFoundError, NotADirectoryError):
                        pass
                    # A new workspace or a replaced directory needs a new
                    # grant, even when the absolute folder name is unchanged.
                    db.execute("DELETE FROM saves WHERE root=?", (key,))
                    db.execute("DELETE FROM roots WHERE id=?", (key,))
                return {"roots": grants}
            if op == "disconnect":
                key = f["wikiId"]
                db.execute("DELETE FROM saves WHERE root=?", (key,))
                db.execute("DELETE FROM roots WHERE id=?", (key,))
                return dict(disconnected=True, wikiId=key)
            key = f.get("wikiId")
            if op.startswith("save/"):
                if not self.host.allow_writes:
                    reject("READ_ONLY")
                token = f["operationId"]
                if not re.fullmatch(r"[a-zA-Z0-9_.-]{1,180}", token):
                    reject()
                db.execute("DELETE FROM saves WHERE modified < ?", (time.time()-7*86400,))
                old = db.execute("SELECT root,spec,data,state FROM saves WHERE id=?", (token,)).fetchone()
                if old:
                    key = old[0]
                elif op != "save/begin":
                    reject("OPERATION_UNCONFIRMED")
            if key not in roots:
                reject("WIKI_NOT_ALLOWED")
            path, inode = roots[key]
            grant = self.grant(key, path)
            with self.open_root(workspace, path) as fd:
                if identity(fd) != inode:
                    reject("REVISION_STALE")
                if op.startswith("save/"):
                    return self.save(db, fd, grant, op, f, old)
                return browse(fd, grant, op, f)

    @staticmethod
    def open_root(workspace, path):
        prefix = str(workspace) + "/"
        if not path.startswith(prefix):
            reject("WIKI_NOT_ALLOWED")
        names = parts(path[len(prefix):])
        if names[0] != "wiki":
            reject("WIKI_NOT_ALLOWED")
        return directory(workspace, names)

    def grant(self, key, path):
        return dict(wikiId=key, generation=key, folderPath=path, name=Path(path).name, sourceKind="files",
                    writable=self.host.allow_writes, supportsCreation=self.host.allow_writes)

    def save(self, db, fd, grant, op, f, old):
        token = f["operationId"]
        if old:
            _, raw, data, state = old
            spec = json.loads(raw)
            if op == "save/begin" and spec != f:
                reject("OPERATION_CONFLICT")
        else:
            if (f["totalBytes"] > EDIT or not re.fullmatch("[0-9a-f]{64}", f["sha256"])
                    or Path(f["path"]).suffix.lower() not in TEXT):
                reject()
            parts(f["path"])
            if db.execute("SELECT count(*) FROM saves WHERE state='receiving'").fetchone()[0] >= 8:
                reject("QUOTA_EXCEEDED")
            spec, state, data = f, "receiving", b""
        if state == "receiving" and op == "save/chunk":
            chunk = base64.b64decode(f["data"], validate=True)
            offset = f["offset"]
            if not 0 < len(chunk) <= CHUNK or offset+len(chunk) > spec["totalBytes"]:
                reject()
            if offset == len(data):
                data += chunk
            elif data[offset:offset+len(chunk)] != chunk:
                reject("OPERATION_CONFLICT")
        if state == "receiving" and op == "save/commit":
            state = publish(fd, grant, spec, data)
        result = dict(operationId=token, status=state, totalBytes=spec["totalBytes"])
        if state == "receiving":
            result["nextOffset"] = len(data)
        elif state == "committed":
            result["revision"] = "wiki-v1:" + grant["generation"] + ":" + spec["sha256"]
        else:
            result["errorCode"] = "REVISION_STALE"
        if op != "save/status" and (not old or old[3] == "receiving"):
            db.execute("INSERT OR REPLACE INTO saves VALUES (?,?,?,?,?,?)",
                       (token, grant["wikiId"], json.dumps(spec), data if state == "receiving" else b"",
                        state, time.time()))
        return result


def mount(app, prefix, host):
    wiki = Wiki(host)

    async def handle(operation: str, request: Request):
        request_id = _precondition(request, host.owner)
        data = await _body(request, RootModel[dict[str, StrictInt | StrictStr]], maximum=100000)
        result = await wiki.run(operation, data.root)
        return _response(result, host.owner, request_id, maximum=196607)

    app.router.add_api_route(prefix + "/native/wiki/{operation:path}", handle, methods=["POST"],
                             response_model=None, route_class_override=_NativeRoute)
