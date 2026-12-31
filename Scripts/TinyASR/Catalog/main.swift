// Optional offline verification using an existing checkout. Never fetch missing packs.
import Foundation
internal import CTinyASR

precondition(CommandLine.arguments.count == 2, "Expected a local models directory")
let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let files = FileManager.default
let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try files.createDirectory(at: root, withIntermediateDirectories: false)
defer { try? files.removeItem(at: root) }

func extract(_ pack: TinyPack) throws -> URL {
    let path = source.appendingPathComponent(pack.file + ".gz")
    var bytes = try Data(contentsOf: path)
    let data = try pack.unpack(bytes)
    let target = root.appendingPathComponent(pack.file)
    try data.write(to: target)
    try pack.verify(Data(contentsOf: target))
    bytes[bytes.count / 2] ^= 1
    precondition((try? pack.unpack(bytes)) == nil)
    return target
}

let vad = try extract(.vad)
var count = 0
for pack in TinyPack.models {
    guard files.fileExists(atPath: source.appendingPathComponent(pack.file + ".gz").path) else { continue }
    let asr = try extract(pack)
    defer { try? files.removeItem(at: asr) }
    do {
        guard let model = tinyasr_load_file(asr.path, vad.path, nil, 0) else { fatalError(pack.file) }
        defer { tinyasr_free(model) }
        let tags = (0..<tinyasr_lang_count(model)).map { String(cString: tinyasr_lang(model, $0)) }
        precondition(tags == pack.codes, pack.file)
    }
    for code in pack.codes {
        precondition(TinyPack.model(code, preferred: pack.file)?.file == pack.file)
        let session = try TinyRecognizer(asr: asr, vad: vad, language: code)
        let partial = try session.push(Array(repeating: 0, count: 16000))
        let final = try session.finish()
        precondition(partial.isEmpty && final.isEmpty && !session.endpoint, code)
        count += 1
    }
    print(pack.file, pack.codes)
}
precondition(count > 0, "No cached ASR archives")
print("Verified", count, "pack and language combinations")
