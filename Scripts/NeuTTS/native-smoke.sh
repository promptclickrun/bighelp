#!/bin/bash
# Run against a local Linux build of upstream runtime, without model weights.
set -euo pipefail
source_dir="$(cd "$1" && pwd)"
build="$(cd "$2" && pwd)"
work="$(mktemp -d)"
printf 'module NeuTTS { header "%s/include/neutts.h" link "neutts" export * }\n' "$source_dir" > "$work/module.modulemap"
cat > "$work/main.swift" <<'SWIFT'
import Foundation
internal import NeuTTS

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let frontend = URL(fileURLWithPath: CommandLine.arguments[2])
precondition(neutts_telemetry_enabled() == 0)
precondition(String(cString: neutts_telemetry_url()).isEmpty)
print("Runtime", String(cString: neutts_version()), "reporting off")
let runtime = NeuNative(folder: folder, frontend: frontend, languages: ["en"], hasEncoder: false, presets: [:])
let voice = try NeuVoice.custom(name: "Fixture", language: "en", transcript: "A sample.",
                                representation: Data([1]), consent: true)
do {
    try runtime.synthesize("A sample.", voice: voice) { _ in fatalError("Unexpected audio without model") }
    fatalError("Missing model opened")
} catch NeuError.unavailable {
    print("Missing model rejected", String(cString: neutts_last_error()))
}
do {
    _ = try runtime.encode([], transcript: voice.transcript, language: "en")
    fatalError("Unexpected encoder")
} catch NeuError.unavailable { print("Missing encoder rejected") }
SWIFT
swiftc -swift-version 6 -I "$work" -L "$build" -lneutts Bighelp/Voice/NeuTTS/{NeuLibrary,NeuNative}.swift "$work/main.swift" -o "$work/check"
LD_LIBRARY_PATH="$build:${LD_LIBRARY_PATH:-}" "$work/check" "$work" "$build/neutts-data"
