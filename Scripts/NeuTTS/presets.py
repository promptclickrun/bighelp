"""Export public catalog metadata only, without recordings, voice files or weights."""
import json
import pathlib
import subprocess
import sys

upstream = pathlib.Path(sys.argv[1])
revision = "dfd1c3c88297c190f69ca6b7f7b3431373a211fa"
assert subprocess.check_output(["git", "-C", upstream, "rev-parse", "HEAD"], text=True).strip() == revision
folder = upstream / "neutts" / "voices"
catalog = json.loads((folder / "voices.json").read_text())
current = [{"id": key, "language": item["language"]} for key, item in catalog.items() if "replaced_by" not in item]
assert len(current) == 20 and len({item["language"] for item in current}) == 9
root = pathlib.Path("Bighelp/Resources")
(root / "NeuPresets.json").write_text(json.dumps(current, indent=2) + "\n")
(root / "NeuCredits.txt").write_text("Neuphonic NeuTTS Mini 1\nhttps://github.com/neuphonic/neutts/tree/"
                                     + revision + "/neutts/voices\nThe optional native build includes the current upstream preset encodings and transcripts.\n\n"
                                     + (folder / "VOICES.md").read_text() + "\n" + (upstream / "LICENSE").read_text())
