"""Generate the iOS runtime spec from previously approved local inputs.

No network or account access. Run from the repo root. Never commit generated files or distribute credentials. An independent, reviewed hash is mandatory.
"""
import argparse
import base64
import hashlib
import json
import pathlib
import shutil
import tempfile
import re
import subprocess

from verify_runtime import verify

revision = "dfd1c3c88297c190f69ca6b7f7b3431373a211fa"
parser = argparse.ArgumentParser()
parser.add_argument("upstream", type=pathlib.Path)
parser.add_argument("approved_sums", type=pathlib.Path)
parser.add_argument("--reviewed-sha256", required=True)
parser.add_argument("--private-pack", type=pathlib.Path,
                    help="Prepare a new, local import folder outside the source tree")
parser.add_argument("--release-assets", type=pathlib.Path, help="Stage reviewed GitHub assets outside the repo, never publish")
parser.add_argument("--encoder", action="store_true")
parser.add_argument("--japanese", action="store_true")
parser.add_argument("--manifest-only", type=pathlib.Path, help="Write verification inputs for offline tests only")
args = parser.parse_args()
model_revision = "63e0677cc343cc022d7ed74c61530c768868de39"
assets = args.approved_sums.resolve().parent
for target in (args.private_pack, args.manifest_only, args.release_assets):
    if target and (target.resolve().is_relative_to(pathlib.Path.cwd()) or target.exists()):
        raise SystemExit("Choose a new private path outside the checkout")

def notice(*names):
    for name in names:
        path = assets / name
        if path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 262144:
            return path.read_text()
    raise SystemExit("Missing official " + names[0])

license_text = notice("LICENSE", "LICENSE.md")
third_party = notice("THIRD_PARTY_NOTICES", "THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.txt")
if "NeuTTS" not in license_text or "1.1" not in license_text:
    raise SystemExit("Expected NeuTTS Open License 1.1")
raw = args.approved_sums.read_bytes()
if len(raw) > 262144 or hashlib.sha256(raw).hexdigest() != args.reviewed_sha256:
    raise SystemExit("Wrong SHA256SUMS revision")
repo = args.upstream.resolve()
if subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip() != revision:
    raise SystemExit("Unreviewed upstream revision")

if not args.manifest_only:
    framework = verify(repo / "runtime")

def upstream(path):
    return subprocess.check_output(["git", "-C", repo, "show", revision + ":neutts/voices/" + path])

base = {"neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf"}
hashes = {}
for line in raw.decode().splitlines():
    if not line.strip() or line.startswith("#"):
        continue
    digest, path = line.split(maxsplit=1)
    path = path.removeprefix("*").removeprefix("./")
    if path in base or path == "neutts-voice-encoder-q8_0.gguf" or re.fullmatch(r"japanese/[a-zA-Z0-9_][a-zA-Z0-9_.-]*", path):
        if path in hashes or not re.fullmatch("[0-9a-f]{64}", digest):
            raise SystemExit("Invalid manifest")
        hashes[path] = digest
if not base.issubset(hashes):
    raise SystemExit("Missing base model hashes")
voices = json.loads(upstream("voices.json"))
words = {}
presets = {}
for key, item in voices.items():
    if "replaced_by" in item:
        continue
    words[key] = item["transcript"]
    path = key + ".mtv"
    encoded = upstream(path)
    hashes[path] = hashlib.sha256(encoded).hexdigest()
    presets[key] = base64.b64encode(encoded).decode("ascii")
if len(words) != 20:
    raise SystemExit("Unexpected voice catalog")
dictionary = [name for name in hashes if name.startswith("japanese/")]
if dictionary and (len(dictionary) != 9 or "japanese/sys.dic" not in dictionary):
    raise SystemExit("Partial Japanese dictionary manifest")
if args.japanese and not dictionary:
    raise SystemExit("Missing Japanese dictionary")
encoder = "neutts-voice-encoder-q8_0.gguf"
if args.encoder and encoder not in hashes:
    raise SystemExit("Missing encoder")

def pinned(name):
    return subprocess.check_output(["git", "-C", repo, "show", revision + ":" + name]).decode()

credits = pinned("THIRD_PARTY_NOTICES.md")
apache = pathlib.Path("Vendor/TinyASR/LICENSE").read_text()
dictionary_license = pinned("runtime/licenses/openjtalk_dic.txt")
notices = ["NeuTTS Mini 1 · Neuphonic · " + model_revision, license_text, third_party,
           credits, upstream("VOICES.md").decode(), apache, dictionary_license]
if args.private_pack:
    target = args.private_pack.resolve()
    with tempfile.TemporaryDirectory(dir=target.parent) as directory:
        stage = pathlib.Path(directory) / "models"
        stage.mkdir(mode=0o700)
        for name, expected in hashes.items():
            if (name == encoder and not args.encoder) or (name in dictionary and not args.japanese):
                continue
            dest = stage / name
            dest.parent.mkdir(exist_ok=True)
            if name.endswith(".mtv"):
                dest.write_bytes(upstream(name))
            else:
                src = assets / name
                if src.is_symlink() or not src.resolve().is_relative_to(assets) or not src.is_file():
                    raise SystemExit("Missing authorized asset " + name)
                shutil.copyfile(src, dest)
            with dest.open("rb") as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
                    raise SystemExit("Digest mismatch for " + name)
            if name in dictionary and dest.name.upper().startswith(("COPY", "LICENSE", "NOTICE")):
                notices.append(dest.read_text())
        (stage / "SOURCE_NOTICES.md").write_text(credits)
        (stage / "Apache-2.0.txt").write_text(apache)
        (stage / "openjtalk_dic.txt").write_text(dictionary_license)
        (stage / "LICENSE").write_text(license_text)
        (stage / "THIRD_PARTY_NOTICES.md").write_text(third_party)
        (stage / "VOICES.md").write_bytes(upstream("VOICES.md"))
        stage.rename(target)
# Only enable a production download for the exact published data and notice set.
# The tag can move. Pins are reviewed repository inputs, not remote metadata.
pins = json.loads(pathlib.Path(__file__).with_name("release.json").read_text())["files"]
models = {path: digest for path, digest in hashes.items() if not path.endswith(".mtv")}
published = len(models) == 12 and all(pins.get(path.replace("/", "-"), {}).get("sha256") == digest
                                      for path, digest in models.items())
sizes = {}
if published:
    sizes = {path: pins[path.replace("/", "-")]["size"] for path in models}
    if not args.private_pack or not args.japanese:
        notices.append(dictionary_license)  # The published japanese/COPYING is byte-identical.
    if hashlib.sha256("\n\n".join(notices).encode()).hexdigest() != pins["NeuTerms.txt"]["sha256"]:
        raise SystemExit("Published license and notice bundle mismatch")
if args.release_assets:
    if not published and not args.manifest_only:
        raise SystemExit("Unpublished model data cannot enable app downloads")
    if not args.private_pack or not args.encoder or not args.japanese:
        raise SystemExit("Stage the full verified private pack with encoder and Japanese first in the same command")
    destination = args.release_assets.resolve()
    with tempfile.TemporaryDirectory(dir=destination.parent) as directory:
        release = pathlib.Path(directory) / "neutts-mini-1-63e0677-v1"
        release.mkdir(mode=0o700)
        files = {}
        for path, digest in hashes.items():
            if path.endswith(".mtv"):
                continue
            src = target / path
            name = path.replace("/", "-")
            sizes[path] = src.stat().st_size
            files[name] = dict(path=path, size=sizes[path], sha256=digest)
            shutil.copyfile(src, release / name)
        if not all(sizes.values()) or sum(sizes.values()) > 270_000_000:
            raise SystemExit("Invalid release size")
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md", "VOICES.md", "SOURCE_NOTICES.md", "Apache-2.0.txt", "openjtalk_dic.txt"):
            shutil.copyfile(target / name, release / name)
        (release / "NeuTerms.txt").write_text("\n\n".join(notices))
        (release / "pack.json").write_text(json.dumps(dict(tag=release.name, revision=model_revision, files=files), indent=2))
        release.rename(destination)
manifest = json.dumps({"revision": model_revision, "sizes": sizes, "hashes": hashes, "transcripts": words, "presets": presets}, ensure_ascii=False)
if args.manifest_only:
    args.manifest_only.write_text(manifest)
    raise SystemExit(0)
output = pathlib.Path("build/NeuTTS")
output.mkdir(parents=True, exist_ok=True)
(output / "NeuApproved.json").write_text(manifest)
(output / "NeuTerms.txt").write_text("\n\n".join(notices))
spec = {"targets": {"Bighelp": {"dependencies": [{"framework": str(framework), "embed": True,
                                                  "destinationFilters": ["iOS"]}],
                                "sources": [{"path": "build/NeuTTS/NeuApproved.json"}, {"path": "build/NeuTTS/NeuTerms.txt"}]}}}
(output / "runtime.json").write_text(json.dumps(spec))
