"""Check the local source build before generating a private iOS project."""
import hashlib
import pathlib
import plistlib
import sys


def check_cache(path):
    lines = set(path.read_text().splitlines())
    for setting in ("NEUTTS_TELEMETRY_URL:STRING=", "NEUTTS_TELEMETRY_DEFAULT:STRING=-1",
                    "NEUTTS_OFFICIAL_BUILD:BOOL=OFF"):
        if setting not in lines:
            raise ValueError(f"{path}: expected {setting}")


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def verify(runtime):
    framework = runtime / "dist/apple/NeuTTS.xcframework"
    info = plistlib.loads((framework / "Info.plist").read_bytes())
    seen = set()
    for entry in info["AvailableLibraries"]:
        variant = entry.get("SupportedPlatformVariant", "device")
        if entry["SupportedPlatform"] != "ios" or variant not in ("device", "simulator"):
            raise ValueError("Expected only iOS device and simulator slices")
        key = "ios" if variant == "device" else "ios-sim"
        if key in seen or entry["SupportedArchitectures"] != ["arm64"]:
            raise ValueError(f"Unexpected slice for {key}")
        seen.add(key)
        build = runtime / "build-apple" / key
        check_cache(build / "CMakeCache.txt")
        packaged = framework / entry["LibraryIdentifier"] / entry["LibraryPath"] / "NeuTTS"
        original = build / "NeuTTS.framework/NeuTTS"
        checksum = digest(packaged)
        if checksum != digest(original) or not packaged.stat().st_size:
            raise ValueError(f"{key}: packaged binary does not match the local build")
        binary = packaged.read_bytes()
        if b"/functions/v1/neutts-telemetry" in binary:
            raise ValueError(f"{key}: upstream reporting endpoint present")
        if b"bighelp-neutts-reference-end-v1" not in binary:
            raise ValueError(f"{key}: missing reference timing correction, rebuild the staged runtime")
        notice = packaged.parent / "licenses/Bighelp-NeuTTS.txt"
        if not notice.is_file() or notice.read_bytes() != pathlib.Path(__file__).with_name(notice.name).read_bytes():
            raise ValueError(f"{key}: missing or incorrect modification notice")
        print(key, "SHA-256", checksum)
    if seen != {"ios", "ios-sim"}:
        raise ValueError("Missing iOS device or simulator slice")
    return framework


if __name__ == "__main__":
    verify(pathlib.Path(sys.argv[1]).resolve())
