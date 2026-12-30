"""Local iOS simulator iteration only. Every invocation executes fresh tests.

python3 Scripts/local_native_tests.py --plan --focused-from origin/main
python3 Scripts/local_native_tests.py --session voice --simulator <booted-UDID>
Add --focused-from <base> for a reviewed subset. Default is all BighelpTests.
Keep the same session within a clean worktree. No release receipt is produced.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = ("OpenClawProviderAccountsTests", "OpenClawAdministrationTests", "OpenClawGatewayTests",
             "OpenClawWorkspaceTests", "ProviderHostSignInTests", "ProviderKeysOverviewTests")
VOICE = ("OpenClawTalkTests", "OpenClawSpeechTests", "OpenClawGatewayTests", "OpenClawProviderAccountsTests",
         "OpenClawVoiceSettingsTests", "LiveVoiceUnavailableTests")
ACTIVITY = ("BighelpToolActivityCatalogTests", "OpenClawChatKeepsTests", "OpenClawMCPTests", "OpenClawPromptTests",
            "OpenClawProviderAccountsTests", "OpenClawRecordedPromptTests", "OpenClawToolStepTests", "OpenClawWhoIsWorkingTests")
AREAS = {
    "Bighelp/DirectHermes/OpenClawProviderAccounts.swift": PROVIDERS + VOICE,
    "Bighelp/WorkspaceManagement/Providers/OpenClawProviderAccountsView.swift": PROVIDERS,
    "Bighelp/WorkspaceManagement/Providers/ProviderKeysViews.swift": PROVIDERS,
    "Bighelp/Settings/VoiceSettingsView.swift": VOICE,
    "Bighelp/DirectHermes/OpenClawActivity.swift": ACTIVITY,
    "Bighelp/DirectHermes/OpenClawPrompts.swift": ACTIVITY,
    "Bighelp/DirectHermes/OpenClawTools.swift": ACTIVITY,
}
BUILD = ["-project", "Bighelp.xcodeproj", "-scheme", "Bighelp", "-configuration", "Debug",
         "-only-testing:BighelpTests", "-onlyUsePackageVersionsFromResolvedFile", "CODE_SIGNING_ALLOWED=NO"]


def plan(paths):
    scores = {}
    full = False
    tests = {f"BighelpTests/{suite}.swift": suite for suite in PROVIDERS + VOICE + ACTIVITY}
    for path in paths:
        if path in tests:
            suite = tests[path]
            scores[suite] = scores.get(suite, 0) + 100
            continue
        suites = AREAS.get(path, ())
        for suite in set(suites):
            scores[suite] = scores.get(suite, 0) + 1
        if not suites and not (path.startswith("docs/") and path.endswith(".md")):
            full = True
    ranked = sorted(scores, key=lambda suite: (-scores[suite], suite))
    return ([] if full else ranked), {suite: scores[suite] for suite in ranked}


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def changed(base):
    if not base:
        return []
    try:
        rev = output("git", "merge-base", "--", base, "HEAD")
        data = output("git", "diff", "--name-status", "--no-renames", "-z", rev, "HEAD", "--")
    except subprocess.CalledProcessError:
        return []
    fields = data.split("\0")[:-1]
    if len(fields) % 2 or set(fields[::2]) - {"M", "A"}:
        return []
    return fields[1::2]


def identity(udid):
    if output("git", "status", "--porcelain", "--untracked-files=all"):
        raise ValueError("Commit local edits first or use the normal incremental Xcode command.")
    devices = json.loads(output("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
    runtimes = [runtime for runtime, group in devices.items() if ".iOS-" in runtime
                for device in group if device["udid"] == udid and device["state"] == "Booted"]
    if len(runtimes) != 1:
        raise ValueError("Use the booted iOS simulator dedicated to this session.")
    config = ROOT / "Config/Local.xcconfig"
    local = config.read_bytes() if config.exists() else b""
    if b"#include" in local or "XCODE_XCCONFIG_FILE" in os.environ:
        raise ValueError("External configuration cannot be verified.")
    inputs = [str(ROOT), output("git", "rev-parse", "HEAD", "HEAD^{tree}"), BUILD, udid, runtimes,
              platform.machine(), output("xcode-select", "-p"), output("xcodebuild", "-version"),
              output("xcrun", "swiftc", "--version"), output("xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version"),
              config.exists(), hashlib.sha256(local).hexdigest(), sorted(build_env().items())]
    return hashlib.sha256(json.dumps(inputs).encode()).hexdigest()


def build_env():
    # Limit build settings to declared inputs. Keep secret values out of logs and receipts.
    return {k: os.environ[k] for k in ("PATH", "HOME", "USER", "TMPDIR", "LANG", "DEVELOPER_DIR", "TOOLCHAINS")
            if k in os.environ}


def products(path):
    runs = list(path.glob("*.xctestrun"))
    if len(runs) != 1:
        return None, None
    digest = hashlib.sha256()
    for item in sorted(path.rglob("*")):
        digest.update(os.fsencode(item.relative_to(path)) + b"\0")
        if item.is_symlink():
            digest.update(os.fsencode(os.readlink(item)))
        elif item.is_file():
            digest.update(item.stat().st_mode.to_bytes(4, "big"))
            with item.open("rb") as stream:
                file_hash = hashlib.sha256()
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    file_hash.update(chunk)
                digest.update(file_hash.digest())
    return runs[0], digest.hexdigest()


def verify(summary, tests, wanted):
    if (summary["result"] != "Passed" or not summary["passedTests"] or summary["skippedTests"] or
            summary["failedTests"] or summary["passedTests"] != summary["totalTestCount"]):
        raise ValueError("Incomplete native test run")
    found = set()

    def visit(node, suite=None):
        if node["nodeType"] == "Test Suite":
            suite = node["name"]
        if node["nodeType"] == "Test Case" and node.get("result") == "Passed" and suite:
            found.add(suite)
        for child in node.get("children", []):
            visit(child, suite)

    for node in tests["testNodes"]:
        visit(node)
    if not found or set(wanted) - found:
        raise ValueError(f"Missing native test coverage: {sorted(set(wanted) - found)}")
    return summary["passedTests"]


def inspect_result(bundle, wanted):
    def get(section):
        return json.loads(output("xcrun", "xcresulttool", "get", "test-results", section, "--path", str(bundle)))

    return verify(get("summary"), get("tests"), wanted)


def xcode(args):
    subprocess.run(["xcodebuild", *args], cwd=ROOT, env=build_env(), check=True)


def run(session, udid, suites, fingerprint):
    start = time.monotonic()
    key = fingerprint()
    folder = session / key
    folder.mkdir(parents=True, exist_ok=True)
    derived = folder / "DerivedData"
    stamp = folder / "products.sha256"
    directory = derived / "Build/Products"
    target = ["-destination", f"platform=iOS Simulator,id={udid}"]
    manifest, digest = products(directory)
    reuse = bool(digest and stamp.is_file() and stamp.read_text() == digest)
    if not reuse:
        # Never let an incremental build re-attest modified or incomplete products.
        if derived.exists():
            derived.rename(folder / f"invalid-{uuid.uuid4()}")
        stamp.unlink(missing_ok=True)
        xcode(["build-for-testing", *BUILD, *target, "-derivedDataPath", str(derived)])
        manifest, digest = products(directory)
        if not digest:
            raise ValueError("Expected exactly one xctestrun")
    if fingerprint() != key:
        raise ValueError("Build inputs changed during preparation")
    if not reuse:
        stamp.write_text(digest)
    ready = time.monotonic()
    bundle = folder / f"{uuid.uuid4()}.xcresult"
    filters = [f"-only-testing:BighelpTests/{suite}" for suite in suites] or ["-only-testing:BighelpTests"]
    xcode(["test-without-building", "-xctestrun", str(manifest), *target, "-parallel-testing-enabled", "NO",
           "-resultBundlePath", str(bundle), *filters])
    passed = inspect_result(bundle, suites)
    if fingerprint() != key:
        raise ValueError("Build inputs changed during testing")
    print(json.dumps(dict(reused_products=reuse, preparation_s=round(ready-start, 2), passed=passed,
                          elapsed_s=round(time.monotonic()-start, 2), result=str(bundle))))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--focused-from")
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--session")
    parser.add_argument("--simulator")
    args = parser.parse_args()
    if not args.plan:
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", args.session or "") or not args.simulator:
            parser.error("Specify --session NAME --simulator UDID or --plan")
        lock = Path(os.environ.get("BIGHELP_BUILD_LOCK", "/tmp/bighelp-build.lock")) / "owner"
        if not lock.exists() or lock.read_text().split()[:1] != [str(os.getppid())]:
            helper = ROOT / "Scripts/with-build-lock.sh"
            os.execv(helper, [str(helper), sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]])
    head = output("git", "rev-parse", "HEAD")
    suites, scores = plan(changed(args.focused_from))
    print(json.dumps(dict(selection=suites or ["BighelpTests"], scores=scores)), flush=True)
    if not args.plan:
        def fingerprint():
            if output("git", "rev-parse", "HEAD") != head:
                raise ValueError("Revision changed after suite selection")
            return identity(args.simulator)

        run(ROOT / ".derivedData" / args.session, args.simulator, suites, fingerprint)


if __name__ == "__main__":
    main()
