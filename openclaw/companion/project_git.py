"""Index and local Git actions unavailable from the OpenClaw Gateway.

The operator explicitly opts trusted worktrees in by their canonical paths.
The client never chooses a command, remote, executable, environment or cwd.
"""
import asyncio
from pathlib import Path
import stat
import subprocess
import threading

from fastapi import Request
from loopdy_plugin import workspace_git as git
from loopdy_plugin.native_context import NativeAPIError


def refuse(status=409, code="project_changed"):
    raise NativeAPIError(status, code, "Refresh the project and review its current changes.")


class ProjectGit:
    def __init__(self, roots):
        if not isinstance(roots, list) or len(roots) > 64:
            raise ValueError("Expected a list of approved repository roots")
        self.roots = {}
        self.identities = {}
        self.lock = threading.Lock()
        for item in roots:
            # WorkspaceGitService trims config strings. Reject ambiguous names
            # before resolving so its status and our commands use one path.
            if (not isinstance(item, str) or item != item.strip() or not item.startswith("/")
                    or item == "/" or "\\" in item or not item.isprintable()
                    or len(item.encode()) > 4096 or item in self.roots):
                raise ValueError("Choose an absolute project root")
            root = Path(item)
            if (root.resolve(strict=True) != root or str(root) != item or root == Path.home()
                    or not root.is_dir() or (root / ".git").is_symlink()):
                raise ValueError("Use the canonical project root")
            self.roots[item] = root
            self.identities[root] = self._identity(root)
        self.enabled = bool(self.roots)
        # Reuse the companion's identity pinning, symlink checks, diff bounds,
        # index and worktree digests, and process environment isolation.
        self.reader = git.WorkspaceGitService(
            [dict(workspace_id=str(i), label="Project", root=key, operations=["status"], branches=[], remotes=[])
             for i, key in enumerate(self.roots)], read_only=True, timeout=12.0)
        self.ids = {key: str(i) for i, key in enumerate(self.roots)}

    @staticmethod
    def _identity(root):
        # A linked worktree legitimately uses a regular .git file. Neither
        # that file nor the worktree directory can be replaced with a link.
        info = root.stat(follow_symlinks=False)
        metadata = (root / ".git").stat(follow_symlinks=False)
        if (not stat.S_ISDIR(info.st_mode)
                or not (stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode))):
            raise ValueError("Use a Git worktree")
        return info.st_dev, info.st_ino, metadata.st_dev, metadata.st_ino

    def _check_root(self, root):
        if root.resolve(strict=True) != root or self._identity(root) != self.identities[root]:
            refuse()

    def mount(self, app, prefix, owner):
        if not self.enabled:
            return
        from loopdy_plugin import native_api

        async def handle(request: Request):
            request_id = native_api._precondition(request, owner)
            if request.query_params or len(await request.body()) > 65536:
                refuse(422, "invalid_request")
            try:
                data = await request.json()
                result = await asyncio.to_thread(self.perform, data)
            except (TypeError, ValueError, OSError, UnicodeError, subprocess.SubprocessError, git.WorkspaceGitError):
                refuse()
            return native_api._response(result, owner, request_id, maximum=2_097_152)

        app.router.add_api_route(prefix + "/native/openclaw/git", handle, methods=["POST"],
                                 response_model=None, route_class_override=native_api._NativeRoute)

    def perform(self, body):
        if not isinstance(body, dict) or not isinstance(body.get("root"), str):
            refuse(422, "invalid_request")
        root = self.roots.get(body["root"])
        if root is None:
            refuse(404, "project_unavailable")
        with self.lock:
            return self._perform(root, self.ids[str(root)], body)

    def _perform(self, root, identifier, body):
        self._check_root(root)
        status = self.reader.status(identifier)
        token = status["status_token"]
        if len(status["files"]) != status["changes"]["files"] or len(status["files"]) > 200:
            refuse(413, "project_too_large")
        workspace = self.reader._get_workspace(identifier, "status")
        head = status["head"]
        files = {row["path"]: row for row in status["files"]}

        def run(*args):
            self._check_root(root)
            self.reader._verify_workspace(workspace)
            if args[0] in {"add", "restore", "rm", "commit", "switch"}:
                if self.reader.status(identifier)["status_token"] != token:
                    refuse()
            output, truncated = git._run_git_bounded(
                root, 12.0, 1_048_576, 65_536, "--literal-pathspecs",
                "-c", "submodule.recurse=false", "-c", "maintenance.auto=false",
                "-c", "gc.auto=0", *args)
            if truncated:
                refuse(413, "project_too_large")
            return output.decode("utf-8", "strict")

        def require_fields(*fields):
            if set(body) != {"action", "root", *fields}:
                refuse(422, "invalid_request")

        def branches():
            return run("for-each-ref", "--format=%(refname:short)", "refs/heads").splitlines()

        action = body.get("action")
        if action == "snapshot":
            require_fields()
            rows = []
            for file in files.values():
                path = file["path"]
                if git.SECRET_PATH_RE.search(path):
                    refuse(403, "sensitive_change")
                kind = file["kind"]
                rows.append(dict(path=path, staged=file["index"] not in (".", "?"),
                                 unstaged=file["worktree"] not in (".", "?", "!"),
                                 untracked=kind == "untracked", conflicted=kind == "unmerged",
                                 status=file["index"] + file["worktree"],
                                 added=file["insertions"], removed=file["deletions"]))
            revisions = {}
            if head.get("oid"):
                oid, parents, tree = run("log", "--no-show-signature", "-1", "--format=%H%x00%P%x00%T", "HEAD").strip().split("\0")
                if oid != head["oid"]:
                    refuse()
                revisions = {"HEAD": oid, "HEAD^": parents.split(" ")[0] or None, "HEAD^{tree}": tree}
            return dict(token=token, files=rows, branch=head.get("branch"), branches=branches(),
                        revisions=revisions,
                        ahead=head.get("ahead") or 0, behind=head.get("behind") or 0,
                        changed=len(rows), detached=bool(head.get("detached")),
                        added=status["changes"]["insertions"], removed=status["changes"]["deletions"])
        if token != body.get("token"):
            refuse()
        if action in ("stage", "unstage", "revert", "diff"):
            if action == "diff":
                require_fields("token", "paths", "side")
            else:
                require_fields("token", "paths")
            raw = body.get("paths")
            if not isinstance(raw, list) or not 1 <= len(raw) <= 200:
                refuse(422, "invalid_request")
            paths = self.reader._paths(workspace, raw, status)
            for path in paths:
                if git.SECRET_PATH_RE.search(path) or files[path]["kind"] == "unmerged":
                    refuse(403, "sensitive_change")
                entry = git._workspace_lstat(root, path)
                if entry is not None and not stat.S_ISREG(entry.st_mode):
                    refuse()
            if action == "diff":
                side = body["side"]
                if len(paths) != 1 or side not in ("staged", "unstaged", "head"):
                    refuse(422, "invalid_request")
                path = paths[0]
                if files[path]["kind"] == "untracked":
                    data = git._read_workspace_file(root, path, 400_000)
                    if data is None or b"\0" in data:
                        refuse()
                    lines = data.decode().splitlines()
                    text = f"@@ -0,0 +1,{len(lines)} @@\n" + "\n".join("+" + line for line in lines)
                else:
                    extra = {"head": ["HEAD"], "staged": ["--cached"], "unstaged": []}[side]
                    text = run("diff", "--no-color", "--no-ext-diff", "--no-textconv", *extra, "--", path)
                if git.SENSITIVE_CREDENTIAL_BYTES_RE.search(text.encode()) or len(text.encode()) > 524_288:
                    refuse(403, "diff_unavailable")
                if self.reader.status(identifier)["status_token"] != token:
                    refuse()
                return {"diff": text}
            if action == "stage":
                run("add", "--", *paths)
            elif action == "unstage":
                if head.get("oid"):
                    run("restore", "--staged", "--", *paths)
                else:
                    run("rm", "--cached", "--", *paths)
            else:
                if any(files[p]["kind"] == "untracked" or files[p]["index"] == "A" for p in paths):
                    refuse()
                run("restore", "--source=HEAD", "--staged", "--worktree", "--", *paths)
        elif action == "commit":
            require_fields("token", "message")
            message = body["message"]
            if (not isinstance(message, str) or not message.strip() or len(message.encode()) > 10_000
                    or "\0" in message or not status["staged"]["files"] or status["conflicts"]
                    or head.get("detached") or self.reader._public_commit_findings(workspace)):
                refuse()
            # Git's configured signer can invoke an arbitrary executable.
            # Do not bypass a repository signing requirement to commit remotely.
            signing = run("config", "--type=bool", "--default=false", "--get", "commit.gpgsign").strip()
            if signing != "false":
                refuse(403, "commit_requires_signing")
            run("commit", "-m", message)
        elif action == "switch":
            require_fields("token", "branch")
            branch = body["branch"]
            if status["dirty"] or branch not in branches() or branch.startswith("-"):
                refuse()
            run("switch", "--no-guess", "--no-overwrite-ignore", "--", branch)
        else:
            refuse(422, "invalid_request")
        after = self.reader.status(identifier)
        if after["status_token"] == token:
            refuse()
        return {"ok": True, "token": after["status_token"]}
