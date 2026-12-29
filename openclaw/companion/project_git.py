"""Index and local Git actions unavailable from the OpenClaw Gateway.

The operator explicitly opts trusted worktrees in by their canonical paths.
The client never chooses a command, remote, executable, environment or cwd.
"""
import asyncio
from pathlib import Path
import re
import shutil
import stat
import tempfile
import subprocess
import threading

from fastapi import Request
from loopdy_plugin import workspace_git as git
from loopdy_plugin.native_context import NativeAPIError


def refuse(status=409, code="project_changed"):
    raise NativeAPIError(status, code, "Refresh the project and review its current changes.")


class ProjectGit:
    def __init__(self, roots, push_targets=None):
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
        self.push_targets = self._push_targets([] if push_targets is None else push_targets)
        # Reuse the companion's identity pinning, symlink checks, diff bounds,
        # index and worktree digests, and process environment isolation.
        self.reader = git.WorkspaceGitService(
            [dict(workspace_id=str(i), label="Project", root=key, operations=["status"], branches=[], remotes=[])
             for i, key in enumerate(self.roots)], read_only=True, timeout=12.0)
        self.ids = {key: str(i) for i, key in enumerate(self.roots)}

    def _push_targets(self, targets):
        if not isinstance(targets, list) or len(targets) > 64:
            raise ValueError("Use an explicit GitHub push allowlist")
        result = {}
        for entry in targets:
            if not isinstance(entry, dict) or set(entry) != {"root", "repository", "branches"}:
                raise ValueError("Invalid push target")
            root, repo, branches = entry["root"], entry["repository"], entry["branches"]
            if (not isinstance(root, str) or root not in self.roots or root in result
                    or not isinstance(repo, str) or not re.fullmatch(
                        r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_][A-Za-z0-9_.-]{0,99}", repo)
                    or ".." in repo or repo.endswith(".git")
                    or not isinstance(branches, list) or not 1 <= len(branches) <= 100
                    or any(not isinstance(b, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._/-]{0,240}", b)
                           or ".." in b or b.endswith((".", "/", ".lock")) for b in branches)):
                raise ValueError("Push requires an approved root, GitHub owner/repo and exact branch names")
            result[root] = repo, frozenset(branches)
        return result

    def _push_offer(self, root, run, head, status):
        """No network traffic until the specific remote and commit are confirmed."""
        target = self.push_targets.get(str(root))
        if not target or status["dirty"] or head.get("detached") or not head.get("oid"):
            return None
        repo, branches = target
        branch = head.get("branch")
        if branch not in branches or "origin" not in run("remote").splitlines():
            return None
        urls = run("remote", "get-url", "--push", "--all", "origin").splitlines()
        approved = {prefix + repo + suffix for prefix in ("https://github.com/", "git@github.com:")
                    for suffix in ("", ".git")}
        if len(urls) != 1 or urls[0] not in approved:
            return None
        refs = {}
        for line in run("for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/origin").splitlines():
            name, oid = line.split(" ", 1)
            refs[name.removeprefix("refs/remotes/origin/")] = oid
        # A new branch must descend from an already fetched origin revision.
        base = next((b for b in (branch, "main", "master") if b in refs), None)
        if not base:
            return None
        return dict(repository=repo, branch=branch, head=head["oid"], base=base, remoteHead=refs[base])

    @staticmethod
    def _push_transport(repository):
        # Use GitHub CLI's installed credential helper without reading, returning
        # or logging tokens. Never accept a URL, command or helper from the app.
        search = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
        cli = shutil.which("gh", path=search)
        if not cli:
            refuse(409, "github_cli_required")
        env = {**git._FIXED_ENV, "PATH": search, "HOME": str(Path.home()),
               "GIT_ALLOW_PROTOCOL": "https", "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1",
               "GH_NO_UPDATE_NOTIFIER": "1", "GIT_NO_REPLACE_OBJECTS": "1"}
        return ["git", "-c", "http.followRedirects=false", "-c", "credential.helper=",
                "-c", f"credential.helper=!{cli} auth git-credential"], env, f"https://github.com/{repository}.git"

    def _push(self, root, run, offer, identifier, token):
        oid, branch = offer["head"], offer["branch"]
        base = offer["remoteHead"]
        if run("merge-base", oid, base).strip() != base:
            refuse()
        # Check the whole outgoing history, including changes later reverted.
        names = run("log", "--no-show-signature", "--format=", "--name-only", "-z", "-m", f"{base}..{oid}")
        history = run("log", "--no-show-signature", "--format=%B", "--no-ext-diff", "--no-textconv",
                      "--binary", "-p", "-m", f"{base}..{oid}")
        if (any(git.SECRET_PATH_RE.search(p) for p in names.split("\0") if p)
                or git.SENSITIVE_CREDENTIAL_BYTES_RE.search(history.encode())):
            refuse(403, "sensitive_change")
        # A private, temporary bare repo keeps transport isolated from checkout
        # hooks, URL rewrites, extra headers and local credential configuration.
        command, env, url = self._push_transport(offer["repository"])
        objects = (root / run("rev-parse", "--git-common-dir").strip() / "objects").resolve(strict=True)
        if not objects.is_dir() or not str(objects).isprintable():
            refuse()
        with tempfile.TemporaryDirectory(prefix="bighelp-push-") as folder:
            def remote(*args):
                result = subprocess.run([*command, *args], cwd=folder, env=env, shell=False,
                                        timeout=15, capture_output=True, check=True)
                return result.stdout.decode("utf-8", "strict")

            def revision(name):
                ref = "refs/heads/" + name
                rows = remote("ls-remote", "--heads", url, ref).splitlines()
                if not rows:
                    return None
                if len(rows) != 1 or not rows[0].endswith("\t" + ref):
                    refuse()
                return rows[0].split("\t")[0]

            remote("init", "--quiet", "--bare", "--template=", "--object-format=" +
                   ("sha256" if len(oid) == 64 else "sha1"))
            (Path(folder) / "objects/info/alternates").write_text(str(objects) + "\n", encoding="utf-8")
            if revision(offer["base"]) != base or (offer["base"] != branch and revision(branch) is not None):
                refuse()
            self._check_root(root)
            if self.reader.status(identifier)["status_token"] != token:
                refuse()
            remote("push", "--porcelain", "--no-follow-tags", url, oid + ":refs/heads/" + branch)
            if revision(branch) != oid:
                refuse(502, "push_unconfirmed")
        previous = base if branch == offer["base"] else "0" * len(oid)
        run("update-ref", "refs/remotes/origin/" + branch, oid, previous)
        return {"ok": True, "pushed": oid, "token": self.reader.status(identifier)["status_token"]}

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

    def mount(self, app, prefix, host):
        if not self.enabled:
            return
        from loopdy_plugin import native_api

        async def handle(request: Request):
            request_id = native_api._precondition(request, host.owner)
            if request.query_params or len(await request.body()) > 65536:
                refuse(422, "invalid_request")
            try:
                data = await request.json()
                result = await asyncio.to_thread(self.perform, data)
            except (TypeError, ValueError, OSError, UnicodeError, subprocess.SubprocessError, git.WorkspaceGitError):
                refuse()
            return native_api._response(result, host.owner, request_id, maximum=2_097_152)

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
            return dict(token=token, push=self._push_offer(root, run, head, status), files=rows, branch=head.get("branch"), branches=branches(),
                        revisions=revisions,
                        ahead=head.get("ahead") or 0, behind=head.get("behind") or 0,
                        changed=len(rows), detached=bool(head.get("detached")),
                        added=status["changes"]["insertions"], removed=status["changes"]["deletions"])
        if token != body.get("token"):
            refuse()
        if action == "push":
            require_fields("token", "target")
            offer = self._push_offer(root, run, head, status)
            if not offer or body["target"] != offer:
                refuse(403, "target_not_approved")
            return self._push(root, run, offer, identifier, token)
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
