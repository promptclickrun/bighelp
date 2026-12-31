"""Rebuild the reviewed model input folder from public data. No GitHub auth or mutable manifest."""
import argparse
import hashlib
import json
from pathlib import Path
import tempfile
import urllib.parse
import urllib.request


class GitHubAssets(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urllib.parse.urlsplit(newurl)
        if target.scheme != "https" or target.netloc not in {
            "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"
        }:
            raise ValueError("Unexpected release redirect")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch(destination):
    release = json.loads(Path(__file__).with_name("release.json").read_text())
    if destination.exists() or destination.is_relative_to(Path(__file__).resolve().parents[2]):
        raise ValueError("Use a new folder outside the repository")
    base = "https://github.com/promptclickrun/bighelp/releases/download/" + release["tag"] + "/"
    client = urllib.request.build_opener(GitHubAssets)
    with tempfile.TemporaryDirectory(dir=destination.parent) as root:
        stage = Path(root) / "models"
        stage.mkdir(mode=0o700)
        for name, pin in release["files"].items():
            digest = hashlib.sha256()
            remaining = pin["size"]
            with client.open(base + name, timeout=120) as response, (stage / name).open("xb") as output:
                if response.status != 200:
                    raise ValueError("Unexpected status for " + name)
                while chunk := response.read(min(1048576, remaining + 1)):
                    remaining -= len(chunk)
                    if remaining < 0:
                        raise ValueError("Oversize asset " + name)
                    digest.update(chunk)
                    output.write(chunk)
            if remaining or digest.hexdigest() != pin["sha256"]:
                raise ValueError("Mismatched asset " + name)
            print("Verified", name, flush=True)
        # Interpret paths only after verifying pack.json against the checked-in pin.
        pack = json.loads((stage / "pack.json").read_text())
        if pack["tag"] != release["tag"] or len(pack["files"]) != 12:
            raise ValueError("Unexpected pack")
        (stage / "japanese").mkdir()
        with (stage / "SHA256SUMS").open("x") as sums:
            for name, item in pack["files"].items():
                path = item["path"]
                pin = release["files"][name]
                if name != path.replace("/", "-") or pin != {"size": item["size"], "sha256": item["sha256"]}:
                    raise ValueError("Unexpected data file " + name)
                if name != path:
                    (stage / name).rename(stage / path)
                print(pin["sha256"], path, file=sums)
        print("Reviewed subset SHA256SUMS digest", hashlib.sha256((stage / "SHA256SUMS").read_bytes()).hexdigest())
        stage.rename(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    fetch(parser.parse_args().destination.resolve())
