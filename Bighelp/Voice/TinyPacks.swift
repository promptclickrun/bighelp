import Foundation
import CryptoKit
internal import CTinyASR

/// Release metadata is part of the signed app. The network supplies data only.
struct TinyPack: Sendable {
    static let revision = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
    static let languages = Set(models.flatMap(\.codes)).sorted()
    static let packKey = "bighelp.tiny.preferredPack"
    static var preferred: String { UserDefaults.standard.string(forKey: packKey) ?? "" }
    static let maximumInstalled = 4
    enum StorageError: Error { case full }
    static let languageKey = "bighelp.tiny.language"
    static var selected: String { UserDefaults.standard.string(forKey: languageKey) ?? "en" }
    let file: String
    let compressed: Int
    let size: Int
    let digest: String

    static let vad = TinyPack(file: "silero_vad.onnx", compressed: 1936861, size: 2204103,
        digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
    var codes: [String] = []

    // Tags come from tinyasr_lang, including dialects and scripts. First match is the default.
    static let models: [TinyPack] = [
        TinyPack(file: "bn.tzf", compressed: 35834382, size: 40115488,
            digest: "4ffebaba81f6b29ea4a17e36c7027469b582ef53bd813c640176db3418bb8d04",
            codes: ["bn"]),
        TinyPack(file: "en-es-it-pt.tzf", compressed: 32201841, size: 36923569,
            digest: "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3",
            codes: ["en", "es", "it", "pt"]),
        TinyPack(file: "fa.tzf", compressed: 35815700, size: 40114515,
            digest: "a80a02ad9ebf8d07b44ab748f7117a76406dab060b4db24d919095e4aab18d8e",
            codes: ["fa"]),
        TinyPack(file: "am.tzf", compressed: 36730123, size: 41182851,
            digest: "a055c0c0e7b50a5ee20f1a7185f8da096138e3f6f863abac93cb2eae8f4b59e6",
            codes: ["am"]),
        TinyPack(file: "ar.tzf", compressed: 31288207, size: 47732701,
            digest: "9d7104277ee5cb5e6e2b66ad135ea1eea841ea43b1eb4108227e1ad47bcfaf41",
            codes: ["ar", "ar-EG", "ar-Levantine", "ar-Gulf", "ar-IQ", "ar-MA", "ar-DZ", "ar-TN", "ar-LY", "ar-SD", "ar-YE", "ar-MR"]),
        TinyPack(file: "be.tzf", compressed: 36771925, size: 41182431,
            digest: "9a7deed4e0a6d5e9a6c700b4f50a450fccd0866c13aebea8cd6600aca3491e40",
            codes: ["be"]),
        TinyPack(file: "bg-sr-hr-bs-sl-mk.tzf", compressed: 36792926, size: 41178617,
            digest: "e368b3d48c6cf6d33f7b601eda3eed32c29240ac84ee03950daedcc41e4f9eb3",
            codes: ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"]),
        TinyPack(file: "el.tzf", compressed: 35845004, size: 40113843,
            digest: "1812d4438bf59356ffc03658f2a6889b59a7dec00269f3735a0c7465e55c5c6a",
            codes: ["el"]),
        TinyPack(file: "en-fa.tzf", compressed: 30111631, size: 34619127,
            digest: "35464d05b0f542c898a1194fb7d5abcb99f2743760abcf4dc48934e08a0583c8",
            codes: ["en", "fa"]),
        TinyPack(file: "en-km.tzf", compressed: 30127841, size: 34618350,
            digest: "5ab914b9d8e694ebfbb97483e732b0988ba2921baf4d36ce65f75182ca8d92d1",
            codes: ["en", "km"]),
        TinyPack(file: "en-ru-uk.tzf", compressed: 33400935, size: 38257705,
            digest: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69",
            codes: ["en", "ru", "uk"]),
        TinyPack(file: "fr-de.tzf", compressed: 32274593, size: 37013290,
            digest: "18d414e8063fc51930fde88790432d1072043f8a23962c494371471d3cdbb4dc",
            codes: ["fr", "de"]),
        TinyPack(file: "gu-bn-pa-si-or-as.tzf", compressed: 38290793, size: 42788832,
            digest: "51e11a0bd0b8f4d5ca1f5fd30211fb9f5f06e9de6a19a7a14af079e7c96bbab1",
            codes: ["gu", "bn", "pa", "si", "or", "as"]),
        TinyPack(file: "he.tzf", compressed: 37799563, size: 42249722,
            digest: "5e31c234cc34fa53237b0064ddf077f2d82379948b7897390817b63c9e6e02bf",
            codes: ["he"]),
        TinyPack(file: "hi-mr-ur.tzf", compressed: 31845599, size: 42916681,
            digest: "8b936c34c4aa1857425c016e5e304db87419129d3509835fd539ade5ddd4a133",
            codes: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"]),
        TinyPack(file: "hu-fi-et.tzf", compressed: 37774766, size: 42240304,
            digest: "0195c174615b8ebf537631b4d7e701afccb4267fbca371d0db6b58ab89790566",
            codes: ["hu", "fi", "et"]),
        TinyPack(file: "id-ms.tzf", compressed: 31307751, size: 37020915,
            digest: "6cf71c6dff66da4e56b82cba4aa1b2042674cd3da3ba599e84e9fdf9b3533b3b",
            codes: ["id", "ms"]),
        TinyPack(file: "ja.tzf", compressed: 38764152, size: 43302166,
            digest: "a26b9d0a81371d26fd8bb53feff6488051496d9843da86a74f5838dc560b6da8",
            codes: ["ja", "ja-Hira", "ja-Kana"]),
        TinyPack(file: "ka-hy.tzf", compressed: 36813389, size: 41183471,
            digest: "597b4283e5d0656afa6442e6e01d080370b4706e089fc518c429cc75a971d2df",
            codes: ["ka", "hy"]),
        TinyPack(file: "kk-ky.tzf", compressed: 37766871, size: 42249763,
            digest: "10a4794ec58ad81a25be9e41e15c06f7a0e8fb567091730cdf69309a50a094fd",
            codes: ["kk", "ky"]),
        TinyPack(file: "ko.tzf", compressed: 37771646, size: 42241406,
            digest: "e35c44fd5da9f41daed7a7a2f18ef5cf3c00946a828de698258a28dce367dc4b",
            codes: ["ko"]),
        TinyPack(file: "ku.tzf", compressed: 36787172, size: 41178347,
            digest: "0c0a05fb7876b20ebe3abbe58ccddf56f2294561bd75ee175e4a8939f26d20ca",
            codes: ["ku-Kurmanji", "ku-Sorani"]),
        TinyPack(file: "lt-lv.tzf", compressed: 36807639, size: 41175992,
            digest: "6b9cd898258b9e7eef85879e0b41a2af56e91ca6975aa5a570ef3e5f3b388148",
            codes: ["lt", "lv"]),
        TinyPack(file: "mn.tzf", compressed: 36715471, size: 41184009,
            digest: "499b413f1e53cedb90c535c62ed024622130e67bfe0762fcf4b8a075b583d32d",
            codes: ["mn"]),
        TinyPack(file: "my.tzf", compressed: 35838550, size: 40117529,
            digest: "98a6517d220300f8fe9ff2a40b54097a0157149f2efbdf3bc453377b4c65ea09",
            codes: ["my"]),
        TinyPack(file: "nl-sv-no-da-is-af.tzf", compressed: 38278216, size: 42774575,
            digest: "e1e95c3cee91f2c3f812ef772588260b91312858924b791976af831baa1604be",
            codes: ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"]),
        TinyPack(file: "pl-cs-sk.tzf", compressed: 31813790, size: 39697123,
            digest: "85fe86f3c4dd21c290d8e564def1b3c0b45c92590a39f17baf3205d16189ca84",
            codes: ["pl", "cs", "sk"]),
        TinyPack(file: "ro-sq.tzf", compressed: 36809390, size: 41175750,
            digest: "4e87e1938a0ec5c6e709c9e8188cb206e70c85abaa02097ce4ea2d7e6da335bf",
            codes: ["ro", "sq"]),
        TinyPack(file: "ta-te-kn-ml.tzf", compressed: 38749394, size: 43324246,
            digest: "f00f25e36f8c93b2fa5dc013551082da6084efc23154eab9f60aaf35500659e4",
            codes: ["ta", "te", "kn", "ml"]),
        TinyPack(file: "tg.tzf", compressed: 36742404, size: 41182427,
            digest: "1b08f1e609a6d5f92e7f1e38ef9177318736edba49846278df07078a0ae0fd21",
            codes: ["tg"]),
        TinyPack(file: "th-lo.tzf", compressed: 36804890, size: 41183271,
            digest: "2d80ed75a6ac3e7e7bf7a584f8ec3c879e82f100e5d0a5559147623e1764a42e",
            codes: ["th", "lo"]),
        TinyPack(file: "tk.tzf", compressed: 36778359, size: 41178490,
            digest: "949368e54cf9627e7efb169359b4efbc371a05f72db30a0065d5cb939d579fac",
            codes: ["tk"]),
        TinyPack(file: "tr-az.tzf", compressed: 31313514, size: 37020527,
            digest: "7026d94521e77c9a85daa14a24a5b255cb27fce9455de2bb4d1c92a3ff2cd3e6",
            codes: ["tr", "az"]),
        TinyPack(file: "tt-ba.tzf", compressed: 37754690, size: 42248672,
            digest: "ec7282b816c9a8f2086b3ca97ee88a585f14b576c27fed3679b79039700b326c",
            codes: ["tt", "ba"]),
        TinyPack(file: "uz.tzf", compressed: 34192850, size: 39151265,
            digest: "1d792a998e99f902e9fb5222efcbf9c0672bcd933f7b547f796dc5e29586058a",
            codes: ["en", "uz-Latn", "uz-Latin-Russian", "uz-Cyrl"]),
        TinyPack(file: "vi.tzf", compressed: 36794081, size: 41179177,
            digest: "6c4f2ad58ad6444bae8c636c98d0ed6ef8305f266bac5769d948dcb366ade31f",
            codes: ["vi"]),
        TinyPack(file: "yue.tzf", compressed: 39728127, size: 44359429,
            digest: "a1976fee77ded43003a17bfd6c77645b264c79b3d09543e2bb07d26fa648132c",
            codes: ["yue"]),
        TinyPack(file: "zh.tzf", compressed: 37248441, size: 49852403,
            digest: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd",
            codes: ["zh-Hans", "zh-Hant"]),
    ]

    static func model(_ language: String, preferred: String = "") -> TinyPack? {
        let matches = models.filter { $0.codes.contains(language) }
        return matches.first { $0.file == preferred } ?? matches.first
    }

    static func referenceCode(_ language: String) -> String {
        language == "zh" ? (selected == "zh-Hant" ? "zh-Hant" : "zh-Hans") : language
    }

    static var root: URL { URL.applicationSupportDirectory.appending(path: "TinyASR") }
    var path: URL { Self.root.appending(path: Self.revision).appending(path: file) }
    var exists: Bool { FileManager.default.fileExists(atPath: path.path) }

    func verify(_ data: Data) throws {
        guard data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw TinyRecognizer.Failure.model }
    }

    func checkedFile() throws -> URL {
        guard try path.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw TinyRecognizer.Failure.model
        }
        try verify(Data(contentsOf: path, options: .mappedIfSafe))
        return path
    }

    func unpack(_ input: Data) throws -> Data {
        guard input.count == compressed else { throw TinyRecognizer.Failure.model }
        var data = Data(count: size)
        let success = data.withUnsafeMutableBytes { dest in
            input.withUnsafeBytes { src in
                bighelp_gunzip(src.bindMemory(to: UInt8.self).baseAddress, UInt32(compressed),
                               dest.bindMemory(to: UInt8.self).baseAddress, UInt32(size))
            }
        }
        guard success == 1 else { throw TinyRecognizer.Failure.model }
        try verify(data)
        return data
    }

    typealias Progress = @Sendable (Double) -> Void

    func install(report: @escaping Progress) async throws {
        try Task.checkCancellation()
        if (try? checkedFile()) != nil { report(1); return }
        let url = URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(Self.revision)/models/\(file).gz")!
        let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        try await NeuTransfer.fetch(url, compressed, output, report)
        try Task.checkCancellation()
        let input = try Data(contentsOf: output, options: .mappedIfSafe)
        let data = try unpack(input)
        try Task.checkCancellation()
        try data.write(to: path, options: .atomic)
    }
}

actor TinyPackStore {
    static let shared = TinyPackStore()
    private var installing = false

    func transcribe(_ samples: [Float], language: String, report: @escaping TinyPack.Progress) async throws -> String {
        let code = TinyPack.referenceCode(language)
        let matches = TinyPack.models.filter { $0.codes.contains(code) }
        guard let requested = TinyPack.model(code, preferred: TinyPack.preferred) else { throw TinyRecognizer.Failure.model }
        let pack = requested.exists ? requested : matches.first(where: \.exists) ?? requested
        try await install(language: code, preferred: pack.file, report: report)
        let engine = try await TinyLoader.shared.open(language: code, preferred: pack.file)
        for start in stride(from: 0, to: samples.count, by: 1600) {
            try Task.checkCancellation()
            _ = try engine.push(Array(samples[start..<min(start + 1600, samples.count)]))
        }
        try Task.checkCancellation()
        return try engine.finish()
    }

    func install(language: String, preferred: String, report: @escaping TinyPack.Progress = { _ in }) async throws {
        guard !installing, let model = TinyPack.model(language, preferred: preferred) else {
            throw TinyRecognizer.Failure.model
        }
        installing = true
        defer { installing = false }
        if !model.exists, TinyPack.models.filter(\.exists).count >= TinyPack.maximumInstalled {
            throw TinyPack.StorageError.full
        }
        var root = TinyPack.root
        let files = FileManager.default
        try files.createDirectory(at: model.path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        for old in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where old.lastPathComponent != TinyPack.revision {
            try files.removeItem(at: old)
        }
        let weight = Double(TinyPack.vad.compressed) / Double(TinyPack.vad.compressed + model.compressed)
        try await TinyPack.vad.install { report($0 * weight) }
        try await model.install { report(weight + $0 * (1 - weight)) }
    }

    func remove(_ pack: TinyPack? = nil) throws {
        guard !installing else { throw TinyRecognizer.Failure.model }
        let target = pack?.path ?? TinyPack.root
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }
}

/// Serialize cold loads so rapid stop/restart cannot unpack several copies concurrently.
/// Each recognition session then has a single, independent worker.
actor TinyLoader {
    static let shared = TinyLoader()

    func open(language: String, preferred: String = TinyPack.preferred) throws -> sending TinyRecognizer {
        try Task.checkCancellation()
        guard let pack = TinyPack.model(language, preferred: preferred) else { throw TinyRecognizer.Failure.model }
        let model = try pack.checkedFile()
        let vad = try TinyPack.vad.checkedFile()
        try Task.checkCancellation()
        return try TinyRecognizer(asr: model, vad: vad, language: language)
    }
}
