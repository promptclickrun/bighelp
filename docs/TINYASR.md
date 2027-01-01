# Take turns with local transcription

Settings → Voice → Take turns → Listens with → TinyASR. Choose a language, tap Download if needed, then Save dictation. Browsing never starts a download.
All 38 recognition packs at the pinned revision are available on demand. The engine lists
94 distinct codes including scripts and dialects. English, Persian and Bengali have a second picker
for overlapping packs. English still defaults to the English, Spanish, Italian and Portuguese pack.
All share Silero VAD. Keep up to four packs plus the detector (under 203 MB installed).
Remove individual packs or clear all on the same page. Removing a shared pack affects all its languages. Downloads use a fixed Git revision and signed-in-app size and SHA-256
metadata. The app checks decompressed data before writing and again before inference. No executable
model updates, automatic language detection, account changes or audio uploads. A normal turn still
sends the finished text to the configured agent and may use paid inference and speech synthesis.

Settings → Voice → Speak interim replies is off by default. It applies across bots to Take turns and
Read replies aloud. Live calls have their own audio. The native reducer hands off live agent messages
only for the pending submission. It still owns approvals, tools, history and reconciliation. Sentence
deduplication is conservative and can skip a deliberately repeated sentence within one turn.
Speech already played cannot be retracted if the agent corrects a sentence. The queue caps a turn
at 128 chunks and 20,000 characters. During interim playback the steering mic pauses. Mute or
walkie-talkie capture interrupts the queue. Final playback keeps normal barge-in. An unavailable
local TTS selection fails closed for streamed speech. The existing final-only route remains unchanged.

## Build

Install Rust with rustup and the Apple targets needed by Xcode. The vendored engine is the unchanged
source, Cargo manifest, license and C header from dkaraush/tinyasr at
c2e03f26442ab2e4b9e14c3919a85eede2f86d84. The lockfile, Clang module and bounded zlib helper
are local. The app target builds it offline. XcodeGen reads project.yml. No Watch or extension linkage.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-ios-macabi \
  x86_64-apple-ios-macabi aarch64-apple-visionos aarch64-apple-visionos-sim
xcodegen generate
```

## Reproduce the synthetic check

On Linux with Swift 6.2, Rust 1.101, ffmpeg with flite and Python 3, from the repo root:

```sh
set -eo pipefail
d=$(mktemp -d)
for file in en-es-it-pt.tzf silero_vad.onnx; do
  curl -fsSL "https://raw.githubusercontent.com/dkaraush/tinyasr/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/models/$file.gz" | gzip -dc > "$d/$file"
done
export CARGO_TARGET_DIR="$d/build"
cargo test --manifest-path Vendor/TinyASR/Cargo.toml --frozen --features c-api --lib
cargo build --manifest-path Vendor/TinyASR/Cargo.toml --frozen --features c-api --release
swiftc -swift-version 6 -O -I Vendor/TinyASR/include -L "$d/build/release" \
  Bighelp/Voice/TinyRecognizer.swift Scripts/TinyASR/main.swift -o "$d/bench"
python3 Scripts/TinyASR/bench.py "$d/bench" "$d/en-es-it-pt.tzf" "$d/silero_vad.onnx"
```

Cloud Linux x86_64, single-threaded C API, synthetic flite slt, 512-sample unpaced pushes.
Each row starts a fresh process. Time in seconds. Audio positions are independent of compute time.

| Phrase | Load | First partial audio | Endpoint audio | Finish compute | Total wall | CPU | Word errors |
|---|---:|---:|---:|---:|---:|---:|---:|
| Red book | .479 | .64 | 3.648 | .130 | 1.726 | 1.749 | 0/12 |
| Train | .608 | .64 | 3.168 | .067 | 1.524 | 1.548 | 0/9 |
| Shopping | .501 | 1.12 | 3.008 | .068 | 1.380 | 1.410 | 3/9 |

Peak child RSS 87,852 KiB across ffmpeg and recognizer processes. Aggregate 3/30 word errors
after lowercasing and removing punctuation. Shopping rendered “Add Milkes and read to my shopping
list.” These three phrases do not estimate general accuracy. No microphone, network latency, thermal
or battery measurement. No physical device or account audio was used.

The release Rust archive cross-compiled on Linux for all six targets listed above.
The pinned GitHub inventory and all 39 HEAD responses matched the expected URLs and compressed sizes.
Cached archives matched the pinned Git blob IDs. No additional pack downloads were needed.
With a Linux SHA-256 compatibility layer the Swift loader decompressed the 38 packs and Silero,
verified offline reuse and rejected tampering. The native engine reported 100 pack and language
combinations. On one second of digital silence, seven originally produced spurious final words.
The adapter now requires three 10 ms frames at or above −60 dBFS before it exposes text or an endpoint.
All 100 combinations then returned empty previews and finals with no endpoint.
This filters digital silence and isolated clicks. It cannot distinguish speech from noisy rooms.
The English benchmark rerun kept the same errors and audio positions. Timing above is the initial run.
An isolated Swift harness with platform stubs exercised both speech choices and confirmed that
releasing the microphone waits for the second pass. A stale final after cancellation and restart
did not create a turn.

## Offline catalog regression

With cached gzip archives from the pinned checkout and a macOS Rust host, the following checks
only files present locally. Supply Silero and at least one recognition pack. The script never installs
packs or downloads missing files. It checks size, SHA-256, corruption, native code lists and silence.

```sh
export CARGO_TARGET_DIR="$(mktemp -d)"
cargo build --manifest-path Vendor/TinyASR/Cargo.toml --frozen --features c-api --release -j 1
swiftc -swift-version 6 -O -I Vendor/TinyASR/include -L "$CARGO_TARGET_DIR/release" \
  Bighelp/Voice/NeuTTS/NeuInstall.swift Bighelp/Voice/NeuTTS/NeuLibrary.swift \
  Bighelp/Voice/TinyRecognizer.swift Bighelp/Voice/TinyPacks.swift Scripts/TinyASR/Catalog/main.swift \
  -o "$CARGO_TARGET_DIR/catalog"
"$CARGO_TARGET_DIR/catalog" "$LOCAL_TINYASR_CHECKOUT/models"
```

## Apple validation still required

Use an isolated checkout with packages available, Xcode with the target SDKs and the Rust targets
above. Use Xcode with the iOS 27.1 or newer SDK for Duo APIs. Run
`Scripts/voice-apple-check.sh check` first. Review memory, load, free disk, active builds
and booted simulators. Run the following phases individually, stopping on resource pressure or error.
Never overlap with another simulator job. The script blocks when the one-minute load reaches half
the logical core count, free disk is below 30 GiB, free memory is below 25%, or a simulator or build
is active. Each phase takes the shared Bighelp build lock and records the source revision, OS,
Xcode, SDKs, runtimes and destination in environment.txt. It creates and removes only its own
disposable simulator. Review each test count and
screenshots under `~/Library/Developer/BighelpVoiceChecks` before starting the next phase.

```sh
Scripts/voice-apple-check.sh ios
Scripts/voice-apple-check.sh catalyst
Scripts/voice-apple-check.sh mac
Scripts/voice-apple-check.sh vision
xcrun simctl list runtimes available
Scripts/voice-apple-check.sh phone "$IOS_RUNTIME_ID"
Scripts/voice-apple-check.sh duo com.apple.CoreSimulator.SimRuntime.iOS-27-1
Scripts/voice-apple-check.sh ipad "$IOS_RUNTIME_ID"
```

Use the full installed iOS runtime identifier for the phone and iPad. The Duo starts folded.
A third argument can override the device type suffix. The Mac voice app is Catalyst. The separate
BighelpMac scheme checks the desktop companion. The four build phases disable signing.
The phone phase runs fixture tests for both harnesses, the existing voice default, interim speech,
local finalization and replay. The UI tests navigate from the demo chat to Voice settings and
choose TinyASR without downloading. Confirm both toggle states, visible controls and unclipped
labels, including on the Duo cover. No actual account or provider connection is required.

On a Mac run VoiceModelTests, LocalVoiceTurnTests, ChatReplyReaderTests, StreamingReaderTests,
DirectHermesVoiceClientTests, OpenClaw speech tests, TeamCallTests and OnDeviceVoiceTests.
Check the Settings path above on phone, folded Duo, iPad, Catalyst (including Intel linkage) and
visionOS. Exercise missing and corrupt packs, cancellation and offline restart. In fixture chats,
check both settings and both harnesses with tool and approval turns, reconnect, mute, stop, steering,
backgrounding, permission revocation, route changes and navigation. Verify speaker echo and
interruption on hardware, then measure energy and sustained temperature with Instruments.
