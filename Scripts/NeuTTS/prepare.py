"""Generate a private iOS development build spec from previously approved local inputs.

No network or account access. Run from the repo root. Never add the resulting project or
manifest to the public build. An independent, reviewed hash is mandatory.
"""
import argparse
import hashlib
import json
import pathlib
import re
import subprocess

revision = "dfd1c3c88297c190f69ca6b7f7b3431373a211fa"
parser = argparse.ArgumentParser()
parser.add_argument("upstream", type=pathlib.Path)
parser.add_argument("approved_sums", type=pathlib.Path)
parser.add_argument("--reviewed-sha256", required=True)
args = parser.parse_args()
raw = args.approved_sums.read_bytes()
if len(raw) > 262144 or hashlib.sha256(raw).hexdigest() != args.reviewed_sha256:
    raise SystemExit("Wrong SHA256SUMS revision")
repo = args.upstream.resolve()
if subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip() != revision:
    raise SystemExit("Unreviewed upstream revision")

def upstream(path):
    return subprocess.check_output(["git", "-C", repo, "show", revision + ":neutts/voices/" + path])

base = {"neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf"}
hashes = {}
for line in raw.decode().splitlines():
    digest, path = line.split(maxsplit=1)
    path = path.removeprefix("*").removeprefix("./")
    if path in base or path == "neutts-voice-encoder-q8_0.gguf" or re.fullmatch(r"japanese/[a-zA-Z0-9_\-]+\.[a-z]+", path):
        if path in hashes or not re.fullmatch("[0-9a-f]{64}", digest):
            raise SystemExit("Invalid manifest")
        hashes[path] = digest
if not base.issubset(hashes):
    raise SystemExit("Missing base model hashes")
voices = json.loads(upstream("voices.json"))
words = {}
for key, item in voices.items():
    if "replaced_by" in item:
        continue
    words[key] = item["transcript"]
    path = key + ".mtv"
    hashes[path] = hashlib.sha256(upstream(path)).hexdigest()
if len(words) != 20:
    raise SystemExit("Unexpected voice catalog")
output = pathlib.Path("build/NeuTTS")
output.mkdir(parents=True, exist_ok=True)
(output / "NeuApproved.json").write_text(json.dumps({"hashes": hashes, "transcripts": words}, ensure_ascii=False))
framework = repo / "runtime/dist/apple/NeuTTS.xcframework"
if not (framework / "Info.plist").is_file():
    raise SystemExit("Build upstream iOS framework first, with telemetry disabled")
spec = {"include": ["project.yml"], "name": "BighelpNeuLocal",
        "targets": {"Bighelp": {"dependencies": [{"framework": str(framework), "embed": True,
                                                  "destinationFilters": ["iOS"]}],
                                "sources": [{"path": "build/NeuTTS/NeuApproved.json"}]}}}
pathlib.Path(".neu-local.json").write_text(json.dumps(spec))
