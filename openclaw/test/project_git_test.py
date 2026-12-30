"""Run with a compatible companion and openclaw/companion on PYTHONPATH."""
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

from fastapi import FastAPI
import httpx
from loopdy_plugin import native_context
from loopdy_plugin.workspace_git import WorkspaceGitError
from project_git import ProjectGit


class ProjectGitTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve() / "checkout"
        self.root.mkdir()
        self.file = self.root / "my document.md"
        self.file.write_text("original\n")
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Local Test")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("add", "--", self.file.name)
        self.git("commit", "-m", "fixture")
        self.git("branch", "other")
        self.service = ProjectGit([str(self.root)])

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.root, check=True, capture_output=True, text=True,
            env={"PATH": os.defpath, "HOME": str(self.root.parent), "GIT_CONFIG_NOSYSTEM": "1",
                 "GIT_CONFIG_GLOBAL": os.devnull},
        ).stdout.strip()

    def action(self, action, **params):
        return self.service.perform(dict(root=str(self.root), action=action, **params))

    def snapshot(self):
        return self.action("snapshot")

    def mutate(self, action, **params):
        return self.action(action, token=self.snapshot()["token"], **params)

    def test_staged_and_working_tree(self):
        self.file.write_text("change one\n")
        paths = [self.file.name]
        before = self.snapshot()
        self.assertEqual(before["revisions"]["HEAD"], self.git("rev-parse", "HEAD"))
        self.assertEqual(before["files"][0]["unstaged"], True)
        self.assertIn("+change one", self.mutate("diff", paths=paths, side="unstaged")["diff"])
        self.mutate("stage", paths=paths)
        self.file.write_text("change two\n")
        self.assertIn("+change one", self.mutate("diff", paths=paths, side="staged")["diff"])
        self.assertIn("+change two", self.mutate("diff", paths=paths, side="head")["diff"])
        self.mutate("unstage", paths=paths)
        self.assertEqual(self.git("diff", "--cached"), "")
        self.mutate("revert", paths=paths)
        self.assertEqual(self.file.read_text(), "original\n")
        self.assertEqual(self.snapshot()["changed"], 0)

    def test_untracked_commit_and_branch(self):
        added = self.root / "-my new file"
        added.write_text("new\n")
        paths = [added.name]
        self.assertTrue(self.snapshot()["files"][0]["untracked"])
        self.assertIn("+new", self.mutate("diff", paths=paths, side="unstaged")["diff"])
        with self.assertRaises(native_context.NativeAPIError):
            self.mutate("revert", paths=paths)
        self.mutate("stage", paths=paths)
        self.mutate("commit", message="Keep the new file")
        self.assertEqual(self.git("log", "-1", "--format=%s"), "Keep the new file")
        self.assertEqual(self.snapshot()["revisions"]["HEAD^"], self.git("rev-parse", "HEAD^"))
        self.mutate("switch", branch="other")
        self.assertEqual(self.snapshot()["branch"], "other")

    def test_rejects_stale_or_unapproved_changes(self):
        self.assertFalse(ProjectGit([]).enabled)
        self.file.write_text("first\n")
        token = self.snapshot()["token"]
        self.file.write_text("other\n")
        with self.assertRaises(native_context.NativeAPIError):
            self.action("stage", token=token, paths=[self.file.name])
        with self.assertRaises((WorkspaceGitError, native_context.NativeAPIError)):
            self.mutate("stage", paths=["../my document.md"])
        with self.assertRaises(native_context.NativeAPIError):
            self.action("snapshot", argv=["push"])
        with self.assertRaises(native_context.NativeAPIError):
            self.service.perform(dict(root=str(self.root.parent), action="snapshot"))
        with self.assertRaises(native_context.NativeAPIError):
            self.mutate("switch", branch="other")
        self.assertEqual(self.git("diff", "--cached"), "")
        target = self.root.parent / "outside"
        target.write_text("private")
        (self.root / "link").symlink_to(target)
        with self.assertRaises((WorkspaceGitError, native_context.NativeAPIError)):
            self.mutate("diff", paths=["link"], side="head")

    def test_push_verified_locally_to_a_bare_fixture_only(self):
        bare = self.root.parent / "remote.git"
        self.git("init", "--bare", str(bare))
        self.git("push", str(bare), "main")
        self.git("remote", "add", "origin", "https://github.com/example/test.git")
        self.git("update-ref", "refs/remotes/origin/main", self.git("rev-parse", "HEAD"))
        self.git("checkout", "-b", "fixture/feature")
        self.file.write_text("work\n")
        self.git("commit", "-a", "-m", "Fixture changes")
        self.assertIsNone(self.snapshot()["push"])
        approval = dict(root=str(self.root), repository="example/test", branches=["fixture/feature"])
        for branch in ["*", "../invalid", "-bad-option"]:
            with self.assertRaises(ValueError):
                ProjectGit([str(self.root)], [{**approval, "branches": [branch]}])
        self.service = ProjectGit([str(self.root)], [approval])
        before = self.snapshot()
        target = before["push"]
        self.assertEqual(target["repository"], "example/test")
        self.assertEqual(target["branch"], "fixture/feature")
        with self.assertRaises(native_context.NativeAPIError):
            self.action("push", token=before["token"], target={**target, "repository": "other/repo"})
        self.git("remote", "set-url", "origin", "https://github.com/other/repo.git")
        self.assertIsNone(self.snapshot()["push"])
        self.git("remote", "set-url", "origin", "https://github.com/example/test.git")
        # Only this local test replaces the fixed HTTPS transport. All calls
        # below run real git commands against a fresh local bare repository.
        env = dict(PATH=os.defpath, HOME=str(self.root.parent), GIT_CONFIG_NOSYSTEM="1",
                   GIT_CONFIG_GLOBAL=os.devnull, GIT_ALLOW_PROTOCOL="file")
        with patch.object(ProjectGit, "_push_transport", return_value=(["git"], env, str(bare))):
            result = self.action("push", token=before["token"], target=target)
            self.assertEqual(result["pushed"], self.git("rev-parse", "HEAD"))
            self.assertEqual(result["pushed"], self.git("--git-dir", str(bare), "rev-parse", "fixture/feature"))
            with self.assertRaises(native_context.NativeAPIError):
                self.action("push", token=before["token"], target=target)

    def test_canonical_roots_only(self):
        alias = self.root.parent / "shortcut"
        alias.symlink_to(self.root, target_is_directory=True)
        padded = self.root.with_name(self.root.name + " ")
        padded.mkdir()
        for path in ["/", "checkout", str(alias), str(self.root) + "/", str(padded),
                     str(self.root) + "/../checkout", str(self.root) + "/.", str(self.root) + "\n"]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                ProjectGit([path])
        with self.assertRaises(ValueError):
            ProjectGit([str(self.root), str(self.root)])
        with self.assertRaises(native_context.NativeAPIError):
            self.service.perform(dict(root=str(alias), action="snapshot"))

    def test_replaced_root_and_git_symlinks_are_refused(self):
        other = self.root.with_name("replaced")
        self.root.rename(other)
        self.root.symlink_to(other, target_is_directory=True)
        with self.assertRaises(native_context.NativeAPIError):
            self.snapshot()
        self.root.unlink()
        other.rename(self.root)
        metadata = self.root / ".git"
        metadata.rename(other)
        metadata.symlink_to(other, target_is_directory=True)
        with self.assertRaises(ValueError):
            ProjectGit([str(self.root)])
        with self.assertRaises(ValueError):
            self.snapshot()

    def test_linked_worktrees_use_their_own_root(self):
        tree = self.root.with_name("linked")
        self.git("worktree", "add", str(tree), "other")
        self.assertTrue((tree / ".git").is_file())
        separate = ProjectGit([str(tree)])
        status = separate.perform(dict(root=str(tree), action="snapshot"))
        self.assertEqual(status["branch"], "other")
        with self.assertRaises(native_context.NativeAPIError):
            separate.perform(dict(root=str(self.root), action="snapshot"))

    def test_respects_signing_policy(self):
        self.git("config", "commit.gpgSign", "true")
        self.file.write_text("new\n")
        self.mutate("stage", paths=[self.file.name])
        with self.assertRaises(native_context.NativeAPIError):
            self.mutate("commit", message="Signed changes required")
        self.assertEqual(self.git("log", "-1", "--format=%s"), "fixture")

    async def test_http_precondition_and_receipt(self):
        owner = native_context.NativeContext(None, None, None, "default", ("bighelp-openclaw-git-v1",),
                                             native_context.RUNTIME_ID)
        app = FastAPI()
        self.service.mount(app, "/plugin", SimpleNamespace(owner=owner))
        route = "/plugin/native/openclaw/git"
        body = dict(root=str(self.root), action="snapshot")
        headers = {"If-Match": owner.etag, "X-Loopdy-Request-ID": str(uuid.uuid4())}
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://fixture") as client:
            self.assertEqual((await client.post(route, json=body)).status_code, 428)
            reply = await client.post(route, json=body, headers=headers)
            self.assertEqual(reply.status_code, 200)
            self.assertEqual(reply.headers["ETag"], owner.etag)
            self.assertEqual(reply.headers["X-Loopdy-Request-ID"], headers["X-Loopdy-Request-ID"])
            self.assertEqual(reply.json()["branch"], "main")


if __name__ == "__main__":
    unittest.main()
