import Foundation

let files = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
precondition(files.count == 3, "Expected ASR, VAD and PCM paths")
let pcm = try Data(contentsOf: files[2]).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let start = Date()
let session = try TinyRecognizer(asr: files[0], vad: files[1], language: "en")
let loaded = Date()
print("load", loaded.timeIntervalSince(start))
var heard = false
for i in stride(from: 0, to: pcm.count, by: 512) {
    let end = min(i + 512, pcm.count)
    let text = try session.push(Array(pcm[i..<end]))
    if !heard && !text.isEmpty {
        print("first partial", Double(end)/16000, "audio seconds", Date().timeIntervalSince(loaded), "compute", text)
        heard = true
    }
    if session.endpoint {
        print("endpoint", Double(end)/16000, "audio seconds")
        break
    }
}
let finish = Date()
print("final", try session.finish())
print("finish", Date().timeIntervalSince(finish), "total", Date().timeIntervalSince(start))
