# NeuTTS Mini 1 readiness

**Unavailable in this build.** Settings → Voice → choose a bot → Take turns → NeuTTS Mini 1
shows the public catalog and license information. Selection, preview, recording and import are
disabled without a verified runtime. No model, voice encoding, dictionary, credential, cloud
uploader or executable download is included.

The [model card](https://huggingface.co/neuphonic/neutts-mini-1) requires individual acceptance.
The [upstream license](https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/LICENSE)
has redistribution conditions in section 4 and a commercial-use restriction in section 5. Eligibility,
authorized artifact hashes and a licensed Apple framework have not been established. Keep NeuAccess.runtime
nil pending review. An account's access alone does not establish app distribution rights.

The conditional C adapter follows the [Swift guide](https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/runtime/swift/README.md).
If authorized, an Apple build must link an approved framework with reporting compiled out
(NEUTTS_TELEMETRY_URL empty and NEUTTS_TELEMETRY_DEFAULT=-1), verified frontend data,
backbone, decoder and current stock references with exact transcripts. The adapter sets telemetry
to zero too. Treat the voice encoder as a separate optional capability. Japanese requires the dictionary.
Upstream Apple slices include iOS and Apple silicon macOS. Catalyst and visionOS support remain unverified.
There is no model importer or framework linkage in this draft.

The catalog generator reads the official voices.json at the pinned revision. It keeps every current
preset's ID and language, excluding 12 records with replaced_by. NeuCredits.txt carries upstream recording
credits, source details, terms and attribution. No voice transcript or representation is copied into the app.
The custom section is separate and limited to installed TinyASR languages supported by the runtime.
The proposed workflow uses existing native capture and import controls, local resampling and TinyASR,
an editable transcript, explicit consent and preview before selection. A saved voice is shared across bots
on this device. It has a private UUID, name, language, canonical transcript, consent date and model encoding.
The library excludes backups, uses complete file protection and limits entries to 32. A stale selection
after deletion fails closed and prompts for another voice in the picker.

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
