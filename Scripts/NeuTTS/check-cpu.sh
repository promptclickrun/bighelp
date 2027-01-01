#!/bin/bash
# Linux, Swift 6, OpenSSL headers, ffmpeg/flite and strace. Use only an approved, local pack.
set -euo pipefail
umask 077
repo=$(cd "$1" && pwd)
build=$(cd "$2" && pwd)
pack=$(cd "$3" && pwd)
manifest=$4
mode=${5:-speech}
[[ "$mode" == speech || "$mode" == reference-end || "$mode" == import-only || "$mode" == transfer || "$mode" == live ]] || exit 2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$manifest" "$work/NeuApproved.json"
cp "$pack/LICENSE" "$work/NeuTerms.txt"
cp Bighelp/Resources/NeuPresets.json "$work/"
cat >"$work/module.modulemap" <<MAP
module Hash { header "/usr/include/openssl/sha.h" link "crypto" export * }
module NeuTTS { header "$repo/runtime/include/neutts.h" link "neutts" export * }
MAP
cat >"$work/platform.swift" <<'SWIFT'
import Foundation
import Hash
// Linux equivalent of Darwin's atomic directory exchange.
@_silgen_name("renameat2")
func exchange(_ oldFD: Int32, _ old: UnsafePointer<CChar>, _ newFD: Int32, _ new: UnsafePointer<CChar>, _ flags: UInt32) -> Int32
let RENAME_SWAP: UInt32 = 2
func renamex_np(_ old: String, _ new: String, _ flags: UInt32) -> Int32 {
    exchange(-100, old, -100, new, flags)
}
enum SHA256 {
    static func hash(data: Data) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 32)
        _ = data.withUnsafeBytes { Hash.SHA256($0.bindMemory(to: UInt8.self).baseAddress, data.count, &output) }
        return output
    }
}
extension URL {
    static let applicationSupportDirectory = Bundle.main.bundleURL.appending(path: "support")
    func startAccessingSecurityScopedResource() -> Bool { false }
    func stopAccessingSecurityScopedResource() {}
}
SWIFT
# Substitute only Apple resource discovery and platform file APIs. Keep verification and the adapter.
sed -e 's/import CryptoKit/import FoundationNetworking/' -e 's/#if canImport(NeuTTS).*/#if os(Linux)/' \
    -e 's/Bundle(identifier:.*withExtension: nil)/Optional(URL(fileURLWithPath: CommandLine.arguments[5]))/' \
    -e '/var values = URLResourceValues()/d' -e '/isExcludedFromBackup/d' -e '/try directory.setResourceValues/d' \
    -e '/var directory = root/d' -e 's/\.atomic, .completeFileProtection/.atomic/' \
    Bighelp/Voice/NeuTTS/NeuInstall.swift > "$work/install.swift"
swiftc -O -swift-version 6 -I "$work" -L "$build" -lneutts "$work"/{platform,install}.swift \
    Bighelp/Voice/NeuTTS/{NeuLibrary,NeuNative,NeuPCM}.swift Scripts/NeuTTS/CPU/main.swift -o "$work/check"
words="The morning sun shines on the garden. Today we will plant some flowers beside the old apple tree."
if [[ $mode == reference-end ]]; then
    words="In the early morning the little birds are singing in the garden. That is a fact."
    ffmpeg -v error -f lavfi -i "flite=text='$words':voice=awb" -filter:a atempo=1 -ar 16000 -ac 1 -f s16le "$work/fixture.pcm"
elif [[ $mode == live || $mode == speech && -f "$pack/neutts-voice-encoder-q8_0.gguf" ]]; then
    ffmpeg -v error -f lavfi -i "flite=text='$words':voice=slt" -ar 16000 -ac 1 -f f32le "$work/fixture.pcm"
fi
if [[ $mode == live ]]; then
    # Run the production downloader separately. No synthesis in this process.
    HOME="$work" XDG_DATA_HOME="$work" TMPDIR="$work" LD_LIBRARY_PATH="$build:${LD_LIBRARY_PATH:-}" \
        "$work/check" "$pack" download "" "" "$build/neutts-data"
fi
# Isolate the local voice library. Refuse any external socket creation while monitoring the adapter.
HOME="$work" XDG_DATA_HOME="$work" TMPDIR="$work" LD_LIBRARY_PATH="$build:${LD_LIBRARY_PATH:-}" \
    strace -f -qq -e trace=network -e inject=socket:error=EACCES -o "$work/network" \
    "$work/check" "$pack" "$mode" "$work/fixture.pcm" "$words" "$build/neutts-data"
if grep -Eq 'AF_INET|connect\(|sendto\(|sendmsg\(' "$work/network"; then
    echo "Unexpected network attempt" >&2
    exit 1
fi
echo "No outbound network calls observed"
