# NeuTTS Mini 1 readiness

Settings → Voice → choose a bot → Take turns → Provider → NeuTTS Mini 1 appears only on an iPhone
or iPad with the verified iOS runtime and license resources. Catalyst, macOS and visionOS do
not offer this picker. Tap Download and agree to the license once per model revision.
Choose a preset or create a voice, then tap Save. Setup fetches the base from GitHub,
adding Japanese data for Japanese voices and the encoder only for voice creation.
Cancel setup or retry from this screen. Use Remove from this device to remove speech data.
No model downloads happen when opening settings or starting a conversation.

The [model card](https://huggingface.co/neuphonic/neutts-mini-1) requires individual acceptance.
The [upstream license](https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/LICENSE)
has redistribution conditions in section 4 and a commercial-use restriction in section 5. The
maintainer has confirmed noncommercial use and official model access. The coordinating session
reviewed the gated license and verified the files at model revision
`63e0677cc343cc022d7ed74c61530c768868de39`. The coordinator approved and published the unmodified data with its notices.
All 20 release assets were independently verified in Linux. Apple validation remains open.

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
Import Audio and Record are separate rows. A final sample starts local TinyASR setup for
the reference language without changing dictation preferences. Reuse a matching installed pack
when possible. If offline or out of space, type the reference words or retry without reimporting.
The local workflow uses existing native capture and import controls, local resampling and TinyASR,
an editable transcript, explicit consent and preview before selection. A saved voice is shared across bots
on this device. It has a private UUID, name, language, canonical transcript, consent date and model encoding.
The library excludes backups, uses complete file protection and limits entries to 32. A stale selection
after deletion fails closed and prompts for another voice in the picker.

## Trailing reference words

A mismatched transcript can put an extra word in the final 20 or 40 ms of a cloned voice.
The staged runtime adapts [Botkins #1664](https://github.com/promptclickrun/botkins/pull/1664)
at `889ce932`. On voice open it checks for a continuous boundary and matching start and end
events within the last two reference frames. When timed and spoken word counts agree, it
removes only those collapsed trailing units and restores the gap before caching the voice.
This timing heuristic can also match a genuinely short final reference unit. The app keeps
the original voice, transcript and frames. Requested text and streamed audio are unchanged
by the alignment code. Existing clones use the correction the next time they open.

## iOS build after license review

Use Python 3.11 or later, the runtime checkout at `dfd1c3c88297c190f69ca6b7f7b3431373a211fa`
and the publisher's SHA256SUMS at the model revision above. The runtime checkout's default model
revision differs. Use the reviewed local files explicitly. Place LICENSE, THIRD_PARTY_NOTICES,
the CPU files and any requested optional files beside SHA256SUMS. Check the manifest digest
independently. Choose a new private folder outside the repository for PRIVATE_PACK. The app never
trusts a manifest supplied by the file picker. Do not commit generated files or credentials.

Use a dedicated checkout on an idle Apple silicon machine. Set `NEUTTS_SOURCE` to the pinned
checkout and `NEUTTS` to a new private directory outside both repositories. Stage it once.
The staged checkout contains the Bighelp voice timing patch and its modification notice.
Build both slices there, then regenerate the app resources. Reusing a build 254 framework
would omit the fix. The verifier checks the correction marker and notice in each slice.
The upstream build uses every core and applies an ad hoc signature to its frameworks. Leave it
unrun while the machine is busy or signing is on hold. Keep the local build directories.
The environment variables below set CMake definitions at compile time. Launch environment
overrides cannot qualify an already-built library.

```sh
Scripts/NeuTTS/stage-runtime.sh "$NEUTTS_SOURCE" "$NEUTTS"
Scripts/with-build-lock.sh env NEUTTS_OFFICIAL_BUILD=OFF NEUTTS_TELEMETRY_DEFAULT=-1 \
    NEUTTS_TELEMETRY_URL='' "$NEUTTS/runtime/scripts/build_apple.sh" --slices "ios ios-sim"
python3 Scripts/NeuTTS/verify_runtime.py "$NEUTTS/runtime"
python3 Scripts/NeuTTS/prepare.py "$NEUTTS" "$APPROVED_SUMS" --reviewed-sha256 "$APPROVED_DIGEST" \
    --private-pack "$PRIVATE_PACK" --encoder --japanese
export BIGHELP_NEUTTS=YES
xcodegen generate
```

Omit `--encoder` for presets alone or `--japanese` without the dictionary. The builder checks each
requested model file and copies the pinned 20 official voice files from git, with their credits.
It preserves the model license, third-party notices and any dictionary COPYING notices for
Settings → Voice → Provider → NeuTTS Mini 1 → License and notices. The upstream framework carries its own
runtime licenses. Keep build inputs private.
The opt-in project includes the verified iOS framework, terms and a local manifest with the
20 unmodified official encodings and transcripts from the pinned public repository. All generated
inputs stay in ignored build/NeuTTS. Keep BIGHELP_NEUTTS=YES for every regeneration including
Fastlane. End users select Download from the provider settings. No model folder is required. The installer
copies only allowlisted data into private storage, checks each hash, bounds total data at 270 MB,
excludes backups, replaces the previous installation after verification, and rechecks on cold open.
Use Remove from this device to remove the model separately from the personal library.

## Published model download

The coordinator published [neutts-mini-1-63e0677-v1](https://github.com/promptclickrun/bighelp/releases/tag/neutts-mini-1-63e0677-v1)
as a data-only prerelease. GitHub does not enforce immutability here. Never replace those files.
Use a new tag and review new pins for any revision. Scripts/NeuTTS/release.json pins the size and
SHA-256 of all 20 files, including pack.json, the licenses, dictionary COPYING, credits and notices.
Japanese assets have a flat `japanese-` prefix. The installer restores their original paths.

To use the published files instead of a previous approved download, choose a fresh folder
outside the repository and run the following before preparing the Apple build or CPU tests.

```sh
python3 Scripts/NeuTTS/fetch_release.py "$MODEL_INPUT"
APPROVED_SUMS="$MODEL_INPUT/SHA256SUMS"
APPROVED_DIGEST=375fad9cf03b097b2e3eca7d77775464d2e10c1962efefb5096c0f2965cae62f
```

This digest covers the twelve-file release subset, not the full upstream repository.
The build script enables downloads for the published model hashes and verifies the complete
NeuTerms.txt digest. Unrecognized model inputs are import-only. Keep `BIGHELP_NEUTTS=YES`
set for XcodeGen and Fastlane. Check the resulting bundle for NeuTerms.txt, NeuApproved.json
with twelve size entries, 20 preset references and the verified framework. Do not publish
the private pack, framework, generated app manifest, user voices or credentials.

The app uses the signed bundle’s byte sizes and SHA-256 values. It never downloads a trust
manifest. It accepts HTTPS GitHub release redirects only to GitHub and its release asset
hosts. Authentication, cookies, caches and telemetry are unnecessary. Base installation
requests only two files. Add-ons reuse verified local files and request only the missing
components. Allow free space for the installed, downloaded and verified staging trees.
After size and digest checks, the installer atomically exchanges directories. The previous
installation survives interrupted, corrupt or cancelled transfers. Test the public URL,
redirects, progress and retry on iOS before approving a release.

For a local fixture, use the same preparation command with `--manifest-only "$PRIVATE_MANIFEST"`
and `--release-assets "$RELEASE_ASSETS"` with fresh private pack and release directories. Then run

```sh
Scripts/NeuTTS/check-cpu.sh "$NEUTTS" "$BUILD_DIR" "$RELEASE_ASSETS" "$PRIVATE_MANIFEST" transfer
```

This substitutes a file transport and Linux atomic exchange for the network and Apple system call.
It covers the base, add-ons, corrupted bytes, short and oversized files, interruption, cancellation,
cold open after failure and retry. It neither uploads assets nor synthesizes speech.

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

For the native smoke test, build the staged runtime on Linux with CMake options
`-DNEUTTS_SHARED=ON -DNEUTTS_TELEMETRY_URL= -DNEUTTS_TELEMETRY_DEFAULT=-1`.
Run `Scripts/NeuTTS/native-smoke.sh "$NEUTTS/runtime" "$BUILD_DIR"` from the app repository.
Swift 6.2 linked the production adapter against upstream 2.1.0 and confirmed reporting was off,
the endpoint was empty, the missing backbone was rejected and the absent encoder was unavailable.
This check needs no gated assets and produces no audio.


## Offline CPU integration

For Linux with the telemetry-disabled build above, Swift 6, OpenSSL headers, ffmpeg with flite
and strace, prepare a fresh test folder and manifest outside the checkout. No framework is required.

```sh
python3 Scripts/NeuTTS/prepare.py "$NEUTTS" "$APPROVED_SUMS" --reviewed-sha256 "$APPROVED_DIGEST" \
    --private-pack "$PRIVATE_PACK" --encoder --japanese --manifest-only "$PRIVATE_MANIFEST"
# Focused synthetic reference check, with the encoder. Run independently of the larger suite.
Scripts/NeuTTS/check-cpu.sh "$NEUTTS" "$BUILD_DIR" "$PRIVATE_PACK" "$PRIVATE_MANIFEST" reference-end
Scripts/NeuTTS/check-cpu.sh "$NEUTTS" "$BUILD_DIR" "$PRIVATE_PACK" "$PRIVATE_MANIFEST" speech
# Optional network test. Downloads the released files and tests cancellation before offline inference.
Scripts/NeuTTS/check-cpu.sh "$NEUTTS" "$BUILD_DIR" "$PRIVATE_PACK" "$PRIVATE_MANIFEST" live
```

The script substitutes Linux resource lookup, digest and file-protection APIs in a scratch copy
of the installer. It links NeuNative, NeuPCM and NeuLibrary directly. It blocks socket creation
during inference and checks for outbound calls. Live mode downloads in a separate process. Speech mode measures first PCM packet and total
time per supported preset, interrupts after one packet, replays offline, and exercises enrollment
and reloading with a generated English flite sample if an encoder is present. The sink checks
finite, non-silent samples. It does not assess pronunciation, perceived similarity or speaker output.

## Release validation on Linux

Unauthenticated checks verified all 20 published files (235,136,858 bytes). Each followed one HTTPS
redirect to release-assets.githubusercontent.com. All digests matched release.json. Rebuilding
from the verified input reproduced the same 20 files byte for byte. The app’s anonymous URLSession
installed the 78,536,544-byte base and reopened it after a cancelled encoder download. Retry
installed the 49,207,712-byte encoder and 107,304,813-byte Japanese dictionary. The streaming
writer enforces the size limit as each block arrives. This replaced the previous download task
which produced a double-length file under Linux FoundationNetworking during a live test.

The live installation was reopened in a separate process with socket creation denied under
strace. The Linux adapter used Swift 6.2 without Swift optimization and the telemetry-disabled
NeuTTS 2.1.0 Release CPU library on a shared x86_64 Xeon Platinum 8573C runner (four CPU quota).
All 20 official presets across nine languages produced finite non-silent PCM, including both
Japanese presets. The sink acknowledged 344 packets (702,240 mono samples at 24 kHz).
First packet times were 840–4,981 ms, median 1,502 ms. Whole samples took 2,382–10,634 ms,
median 4,661 ms. Generating 29.26 s of audio took 108.48 s across the 20 model opens.
This traced run was slower than real time. Peak observed process VmHWM was 658,216 KiB,
including cloning. Sampled process CPU counters near exit reached 135.34 user and 54.54
system seconds. The runner was shared with other checks. These figures are not Apple estimates.

The first-packet interruption stopped after one packet. A focused repeat measured 414 ms
from the first packet until return, then replayed 38,880 samples offline. The initial timing
probe mixed elapsed time and uptime, so only the corrected repeat is reported. A synthetic
Flite SLT recording (95,040 samples at 16 kHz) encoded in 6,727 ms to 150,032 bytes.
The synthetic voice generated 42,720 samples both before and after saving and reopening.
Encoding and transcript matched exactly and the test removed the saved voice. The trace
observed no outbound calls during inference. No personal recordings or saved audio were used.

The Apple project was generated with the real approved metadata and a placeholder framework.
The generated notice bundle matched the published NeuTerms.txt. Apple compilation, Darwin
atomic exchange, actual speaker playback, interruption handling and energy remain untested.

## Reporting checks and native evidence

Before creating the private Xcode project, prepare.py verifies that both arm64 iOS build caches
have an empty reporting URL, a disabled default (-1) and official-build mode off. It compares the
packaged binaries with their corresponding local builds and checks for the upstream endpoint.
The app also checks the linked runtime before enabling installation and again before opening
a model. It requires reporting off **and** a non-null, empty endpoint. The per-model telemetry
option remains zero. Retain all three checks.

Five fixture cases cover the local build, retained URL, reporting default, binary substitution
and embedded endpoint. Run `python3 -m unittest discover -s Scripts/NeuTTS -p test_verify_runtime.py`.
The telemetry-free Linux build passed the CMake check and Swift missing-model smoke test.
No Apple XCFramework has passed this validation yet.

The coordinating Mac session tested Bighelp at 7cf8f52a. NeuLibrary saved and reopened the same
synthetic representation and transcript with a 0700 directory, 0600 file and backup exclusion.
NeuNative refused the official 2.1.0 arm64 wheel library because its reporting URL remained
nonempty even with telemetry disabled. This was the expected refusal. Bighelp did not synthesize
audio in that test.

For comparison only, the separate Botkins native adapter at ccff3f91 and 47ffb5ee used a
hash-verified arm64 wheel and pinned C header in a network-denied Mac session. A preset in each
of nine languages produced nonzero 24 kHz mono PCM16. First PCM took 134–257 ms and total time
207–351 ms. Cancellation took 2 ms after the first 480 samples. Encoding a synthetic 5.39 s
Samantha recording took 1513 ms and produced 135668 bytes. A new process reopened it and
generated 39840 samples, with first PCM at 184 ms. These measurements apply only to that
adapter. Neither session tested audible playback, a packaged app or the UI.

## Coordinated release checklist

1. Confirm the intended merged revision contains only approved work. Verify the current app version,
   pending store status and release notes before choosing a new build. Keep the existing signing setup.
2. Use the source build and preparation instructions above in a disposable release checkout.
   Keep a copy of the reviewed manifest digest and runtime binary digests outside git. Inspect the
   generated Bighelp project for the iOS-only link and embed phases, NeuTerms.txt and NeuApproved.json.
   Check the merged privacy report against the telemetry-disabled behavior and store disclosures.
3. Verify the license supplied with the exact download. Retain unmodified upstream files, license,
   attribution and notices. The builder includes the model's notices, upstream source credits,
   Apache 2.0 text and dictionary license. FLEURS and VCTK recording credits, CC0 sources and
   CC BY-SA 4.0 FLoRes transcripts retain their own terms. Keep source links accessible and do
   not restrict reuse of those materials. Mark any modifications. Recheck section 5 before any
   commercial use. Keep the published release and notices intact.
4. Run the per-platform checks in TINYASR.md. Inspect an iOS build for the embedded framework,
   its frontend data, license directory and notices, the two app resources and absence of GGUF
   weights. Test a direct base folder and then the complete pack with real speech, custom voice
   and restart. Verify no reporting, all presets, both harnesses, permission and interruption paths.
   Do not upload if any required check is still open.
5. After validation the release owner runs `bin/fastlane ios release_check` then
   `Scripts/with-build-lock.sh bin/fastlane ios deploy_testflight notes:"Test offline speech and spoken updates"`
   in the same exported environment. It regenerates project.yml with seven version entries and
   uploads to internal groups. Keep the resulting build number and inspect the processed build in
   TestFlight. Repeat the critical voice flows there. In App Store Connect select that build for
   the intended version, supply review instructions for authorized model import, verify privacy
   disclosures and submit for review only after the coordinator confirms the release gates.
   No CI lane or held plugin migration is required for this recipe.


## Build 251 regression checks before distribution

Use an isolated approved iOS test build with a demo bot and no microphone permission.
Run LocalVoiceTurnTests and VoiceSettingsUITests with BIGHELP_TEST_LOCAL_VOICE=1 in the test runner.
The latter opts into the published model download. Use only authorized synthetic fixtures.

1. Start empty. In Take turns select TinyASR, verify no automatic download, tap Download, cancel mid-transfer and retry. Switch languages and reopen offline.
2. Open NeuTTS with no transcription packs. Create a voice, review terms and speaker consent.
   Tap Import Audio, cancel Files, then import a 121-second synthetic M4A or WAV with a distinct
   phrase after second 20. Only the first 20 seconds should play in the reference preview and
   supply words for the editable transcript. A 13-second clip should be used in full.
   Five to eight seconds is a quality recommendation. Check no mic
   prompt, recording indicator or remote transcription. Verify automatic language setup, progress,
   cancellation, manual entry offline, preview, retry and explicit save. Restart and play offline.
3. Repeat with the 251 base and encoder installed, with no Japanese data and no English pack.
   Check Japanese preview downloads just the dictionary. Remove a single component in the test
   container and check retry repairs it. Verify no model folder picker in any state.
4. Check Record independently with denied and granted permission, backgrounding and navigation.
   Repeat on folded Duo with large text. Confirm only the tapped action runs and controls fit.
