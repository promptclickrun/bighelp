import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import local_native_tests as native


class LocalTests(unittest.TestCase):
    def test_ranked_selection_and_full_fallback(self):
        provider = "Bighelp/DirectHermes/OpenClawProviderAccounts.swift"
        chosen, scores = native.plan([provider, "BighelpTests/OpenClawProviderAccountsTests.swift"])
        self.assertIn("ProviderHostSignInTests", chosen)
        self.assertEqual(chosen[0], "OpenClawProviderAccountsTests")
        self.assertGreater(scores[chosen[0]], scores["ProviderHostSignInTests"])
        for change in ["unknown", "project.yml", "Bighelp/DirectHermes/OpenClawGateway.swift",
                       "Bighelp/Resources/Localizable.xcstrings", "Scripts/local_native_tests.py"]:
            self.assertEqual(native.plan([provider, change])[0], [])
        self.assertEqual(native.plan([])[0], [])

    def test_no_empty_missing_failed_or_skipped_suite(self):
        summary = dict(result="Passed", totalTestCount=1, passedTests=1, skippedTests=0, failedTests=0)
        tests = dict(testNodes=[dict(nodeType="Test Suite", name="One", result="Passed",
                                     children=[dict(nodeType="Test Case", result="Passed")])])
        native.verify(summary, tests, ["One"])
        for changes, wanted in [({}, ["Two"]), ({"failedTests": 1}, []), ({"skippedTests": 1}, []),
                                ({"passedTests": 0, "totalTestCount": 0}, []), ({"result": "Failed"}, [])]:
            with self.assertRaises(ValueError):
                native.verify(dict(summary, **changes), tests, wanted)

    def test_only_products_repeat_and_each_run_gets_a_fresh_result(self):
        with tempfile.TemporaryDirectory() as tmp:
            calls = []
            results = []

            def xcode(args):
                calls.append(args[0])
                if args[0] == "build-for-testing":
                    root = Path(args[args.index("-derivedDataPath") + 1]) / "Build/Products"
                    root.mkdir(parents=True, exist_ok=True)
                    (root / "Bighelp.xctestrun").write_text("plan")
                    (root / "app").write_text("binary")
                else:
                    results.append(args[args.index("-resultBundlePath") + 1])
                    self.assertIn("-xctestrun", args)
                    self.assertIn("-only-testing:BighelpTests/One", args)

            with patch.object(native, "xcode", xcode), patch.object(native, "inspect_result", return_value=1):
                run = lambda key: native.run(Path(tmp), "device", ["One"], lambda: key)
                run("a")
                run("a")
                self.assertEqual(calls.count("build-for-testing"), 1)
                self.assertEqual(len(set(results)), 2)
                next(Path(tmp).rglob("app")).write_text("changed")
                run("a")
                run("b")
                self.assertEqual(calls.count("build-for-testing"), 3)
                self.assertEqual(len(set(results)), 4)
                with self.assertRaises(ValueError):
                    native.run(Path(tmp), "device", ["One"], iter(["b", "c"]).__next__)

    def test_revision_toolchain_sdk_runtime_local_settings_and_architecture_invalidate(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(native, "ROOT", Path(tmp)):
            versions = {"rev-parse": "commit", "xcodebuild": "xcode", "swiftc": "compiler",
                        "--show-sdk-build-version": "sdk"}
            device = {"devices": {"runtime.iOS-27-0": [{"udid": "id", "state": "Booted"}]}}

            def query(*args):
                if "simctl" in args:
                    return json.dumps(device)
                return next((value for key, value in versions.items() if key in args), "")

            with patch.object(native, "output", query), patch.dict(native.os.environ, {}, clear=True):
                initial = native.identity("id")
                for key in versions:
                    with patch.dict(versions, {key: "different"}):
                        self.assertNotEqual(initial, native.identity("id"))
                with patch.object(native.platform, "machine", return_value="different"):
                    self.assertNotEqual(initial, native.identity("id"))
                with patch.object(native, "BUILD", ["another-plan"]):
                    self.assertNotEqual(initial, native.identity("id"))
                device["devices"]["runtime.iOS-27-1"] = device["devices"].pop("runtime.iOS-27-0")
                updated = native.identity("id")
                self.assertNotEqual(initial, updated)
                (Path(tmp) / "Config").mkdir()
                (Path(tmp) / "Config/Local.xcconfig").write_text("SETTING = 1")
                self.assertNotEqual(updated, native.identity("id"))
                with self.assertRaises(ValueError):
                    native.identity("another-device")
