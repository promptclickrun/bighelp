# NeuTTS Mini 1 readiness

**Unavailable in this build.** Settings → Voice → choose a bot → Take turns → NeuTTS Mini 1
shows the public catalog and license information. Selection, preview, recording and import are
disabled without a verified runtime. No model, voice encoding, dictionary, credential, cloud
uploader or executable download is included.

The [model card](https://huggingface.co/neuphonic/neutts-mini-1) requires individual acceptance.
The [upstream license](https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/LICENSE)
has redistribution conditions in section 4 and a commercial-use restriction in section 5. The
maintainer has confirmed noncommercial use. The exact gated terms, authorized artifact hashes
and a licensed Apple framework still need verification. Keep the private build overlay out of releases pending review. An account's access alone does not establish app distribution rights.

The conditional C adapter follows the [Swift guide](https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/runtime/swift/README.md).
If authorized, an Apple build must link an approved framework with reporting compiled out
(NEUTTS_TELEMETRY_URL empty and NEUTTS_TELEMETRY_DEFAULT=-1), verified frontend data,
backbone, decoder and current stock references with exact transcripts. The adapter sets telemetry
to zero too. Treat the voice encoder as a separate optional capability. Japanese requires the dictionary.
Upstream Apple slices include iOS and Apple silicon macOS. Catalyst and visionOS support remain unverified.
The private overlay links iOS only. The standard project has no framework dependency.

The catalog generator reads the official voices.json at the pinned revision. It keeps every current
preset's ID and language, excluding 12 records with replaced_by. NeuCredits.txt carries upstream recording
credits, source details, terms and attribution. No voice transcript or representation is copied into the standard build.
The custom section is separate and limited to installed TinyASR languages supported by the runtime.
The local workflow uses existing native capture and import controls, local resampling and TinyASR,
an editable transcript, explicit consent and preview before selection. A saved voice is shared across bots
on this device. It has a private UUID, name, language, canonical transcript, consent date and model encoding.
The library excludes backups, uses complete file protection and limits entries to 32. A stale selection
after deletion fails closed and prompts for another voice in the picker.

## Private iOS development after license review

Use only with a separately authorized upstream checkout at the revision above and the publisher's
SHA256SUMS for the approved model revision. Review the digest independently. The app never
trusts a manifest supplied by the file picker. Do not commit generated files or credentials.

```sh
(cd "$NEUTTS/runtime" && NEUTTS_TELEMETRY_DEFAULT=-1 NEUTTS_TELEMETRY_URL='' \
    scripts/build_apple.sh --slices "ios ios-sim")
python3 Scripts/NeuTTS/prepare.py "$NEUTTS" "$APPROVED_SUMS" --reviewed-sha256 "$APPROVED_DIGEST"
xcodegen generate --spec .neu-local.json
```

Use the separate BighelpNeuLocal project, Bighelp target. It signs a manifest of file digests plus
stock reference transcripts and embeds the framework. No weights or voice encodings go into the
project. Preserve all framework notices and the upstream recording credits. For this private build,
a person with their own lawful access can select a folder containing the backbone and decoder GGUF
files and all 20 current .mtv files from that same upstream checkout. The picker accepts no tokens.
Add the encoder GGUF only to create voices, and the official japanese folder for Japanese. The importer
copies only allowlisted data into private storage, checks each hash, bounds total data at 270 MB,
excludes backups, replaces the previous installation after verification, and rechecks on cold open.
Use Remove model files to remove the model separately from the personal library.

## Offline fixture

```sh
swiftc -swift-version 6 Bighelp/Voice/NeuTTS/NeuLibrary.swift Bighelp/Voice/NeuTTS/NeuPCM.swift \
  Scripts/NeuTTS/main.swift -o /tmp/check-neu
/tmp/check-neu
```

Linux Swift fixture passed for 20 IDs and 9 languages, consent refusal, save/rename/delete, 12 ordered
100 ms numeric PCM buffers and cancellation. The producer exceeds the four-slot buffer to exercise
backpressure. The C adapter type-checked against the pinned API header. No model was opened. This
does not test real speech, Apple playback, file protection, microphone or the UI. Before activation,
test every preset, encoder-free playback, a consented or synthetic sample, preview cancellation, offline
restart, deletion during playback, voice switching, both speech settings and interruptions on Apple hardware.

The private project spec was generated against a dummy framework directory and synthetic manifest
in Linux to check the iOS-only link and embed phases. A mismatched approved digest was rejected.
A Linux harness exercised installer logic with a SHA-256 compatibility layer and synthetic files.
All 20 fixture records opened without an encoder. A damaged replacement was rejected, the old
installation reloaded, and removal made it unavailable. No signed framework or real model was used.

For the native smoke test, build the pinned upstream runtime on Linux with CMake options
`-DNEUTTS_SHARED=ON -DNEUTTS_TELEMETRY_URL= -DNEUTTS_TELEMETRY_DEFAULT=-1`.
Run `Scripts/NeuTTS/native-smoke.sh "$NEUTTS/runtime" "$BUILD_DIR"` from the app repository.
Swift 6.2 linked the production adapter against upstream 2.1.0 and confirmed reporting was off,
the endpoint was empty, the missing backbone was rejected and the absent encoder was unavailable.
This check needs no gated assets and produces no audio.
