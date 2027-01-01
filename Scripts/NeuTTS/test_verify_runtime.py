import pathlib
import plistlib
import tempfile
import unittest

from verify_runtime import verify


class RuntimePrivacyTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = pathlib.Path(work.name)
        self.framework = self.root / "dist/apple/NeuTTS.xcframework"
        slices = []
        for name in ("ios", "ios-sim"):
            entry = dict(SupportedPlatform="ios", SupportedArchitectures=["arm64"],
                         LibraryIdentifier=name, LibraryPath="NeuTTS.framework")
            if name == "ios-sim":
                entry["SupportedPlatformVariant"] = "simulator"
            slices.append(entry)
            self.build = self.root / "build-apple" / name
            self.cache = self.build / "CMakeCache.txt"
            self.source = self.build / "NeuTTS.framework/NeuTTS"
            self.packaged = self.framework / name / "NeuTTS.framework/NeuTTS"
            for file in (self.source, self.packaged):
                file.parent.mkdir(parents=True)
                file.write_bytes(b"neutts-telemetry\0bighelp-neutts-reference-end-v1")
            self.notice = self.packaged.parent / "licenses/Bighelp-NeuTTS.txt"
            self.notice.parent.mkdir()
            self.notice.write_bytes(pathlib.Path(__file__).with_name(self.notice.name).read_bytes())
            self.cache.write_text("NEUTTS_OFFICIAL_BUILD:BOOL=OFF\nNEUTTS_TELEMETRY_DEFAULT:STRING=-1\n"
                                  "NEUTTS_TELEMETRY_URL:STRING=\n")
        (self.framework / "Info.plist").write_bytes(plistlib.dumps(dict(AvailableLibraries=slices)))

    def test_local_build(self):
        self.assertEqual(verify(self.root), self.framework)

    def test_unpatched_framework(self):
        for path in (self.packaged, self.source):
            path.write_bytes(b"unpatched telemetry-free framework")
        with self.assertRaisesRegex(ValueError, "reference timing"):
            verify(self.root)

    def test_missing_modification_notice(self):
        self.notice.unlink()
        with self.assertRaisesRegex(ValueError, "modification notice"):
            verify(self.root)

    def test_url_even_when_disabled(self):
        self.cache.write_text(self.cache.read_text().rstrip() + "https://example.invalid\n")
        with self.assertRaisesRegex(ValueError, "TELEMETRY_URL"):
            verify(self.root)

    def test_reporting_default(self):
        self.cache.write_text(self.cache.read_text().replace("=-1", "=1"))
        with self.assertRaisesRegex(ValueError, "TELEMETRY_DEFAULT"):
            verify(self.root)

    def test_substituted_framework(self):
        self.packaged.write_bytes(b"unrelated build")
        with self.assertRaisesRegex(ValueError, "does not match"):
            verify(self.root)

    def test_binary_endpoint_despite_cache(self):
        for path in (self.packaged, self.source):
            path.write_bytes(b"https://example.invalid/functions/v1/neutts-telemetry")
        with self.assertRaisesRegex(ValueError, "endpoint present"):
            verify(self.root)
