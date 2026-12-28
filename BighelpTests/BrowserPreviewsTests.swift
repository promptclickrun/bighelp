import Foundation
import Testing
import UIKit
@testable import Bighelp

/// Browser previews (docs/BROWSER_PREVIEWS.md): a running turn's page, only in its own chat, and pages saved under
/// an answer.
@MainActor
struct BrowserPreviewsTests {
    private static let target = BrowserLiveTarget(agentID: "default", sessionID: "chat-a", turnID: "turn-1",
                                                  toolCallID: "call-1")
    private static let jpeg: String = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 20))
        .jpegData(withCompressionQuality: 0.5) { $0.fill(CGRect(x: 0, y: 0, width: 32, height: 20)) }.base64EncodedString()

    private static func live(_ frame: String? = "00000000000000aa", title: String = "Gion House",
                             host: String = "hotels.example", jpeg: String? = Self.jpeg) -> [String: BighelpJSONValue] {
        var reply: [String: BighelpJSONValue] = ["state": .string("live"), "title": .string(title), "host": .string(host),
                                                 "frameId": frame.map(BighelpJSONValue.string) ?? .null]
        if let jpeg, frame != nil { reply["jpeg"] = .string(jpeg) }
        return reply
    }

    private static func wait(_ what: Comment, until isDone: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !isDone() {
            guard ContinuousClock.now < end else { Issue.record(what); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Saved

    /// The answer as real Hermes 1.0.3 delivered it, with the plugin's card (made-up site).
    private static var hermesReply: String {
        get throws {
            try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/hermes-1.0-browser-result-reply.md"), encoding: .utf8)
        }
    }

    private static func card(_ change: (inout [String: BighelpJSONValue]) -> Void = { _ in }) throws -> BighelpCardDocument {
        let reply = try hermesReply
        let json = try #require(reply.components(separatedBy: "```loopdy-card\n").last?.components(separatedBy: "\n```").first)
        var document = try JSONDecoder().decode([String: BighelpJSONValue].self, from: Data(json.utf8))
        change(&document)
        return try BighelpCardValidator.validateForStaticRelease(BighelpCardDocument(document: document))
    }

    /// Changes the result beside the card's text, and leaves the text as it is.
    private static func changing(_ key: String, _ value: BighelpJSONValue) throws -> BighelpCardDocument {
        try card { document in
            var elements = document["elements"]?.object ?? [:]
            var element = elements["browser_result"]?.object ?? [:]
            var result = element["browser_result"]?.object ?? [:]
            result[key] = value
            element["browser_result"] = .object(result)
            elements["browser_result"] = .object(element)
            document["elements"] = .object(elements)
        }
    }

    @Test func anAnswerFromHermesKeepsItsWordsAndShowsItsResult() throws {
        let projection = ChatCardMessageProjection(source: try Self.hermesReply, role: .assistant)
        #expect(projection.segments.count == 2)
        guard case .markdown(let text)? = projection.segments.first else { Issue.record("The words come first"); return }
        #expect(text == MarkdownDocument("All done, see **below**."))
        let result = try #require(BrowserResult.result(in: try Self.card()))
        #expect(result.title == "Gion House" && result.host == "hotels.example")
        #expect(result.url?.absoluteString == "https://hotels.example/kyoto/gion")
        #expect(result.summary == "Quiet, near the river.")
        #expect(result.hasPicture && result.items.isEmpty)
    }

    @Test func aCardThatDoesntSayWhatItsTextSaysStaysText() throws {
        #expect(BrowserResult.result(in: try Self.changing("title", .string("Another page"))) == nil)
        #expect(BrowserResult.result(in: try Self.changing("url", .string("https://127.0.0.1/admin"))) == nil)
        #expect(BrowserResult.result(in: try Self.changing("url", .string("javascript:alert(1)"))) == nil)
        #expect(BrowserResult.result(in: try Self.changing("result_id", .string("../../etc"))) == nil)
    }

    @Test func resultsToCompareReadBackWithTheirOwnLinks() throws {
        let record = ConversationFixtures.browserResultsPreview
        let results = record.items.compactMap { item -> BrowserResult? in
            guard case .message(let text) = item.content else { return nil }
            return ChatCardMessageProjection(source: text, role: item.role).segments.compactMap { segment -> BrowserResult? in
                guard case .card(let envelope) = segment, case .card(let card) = envelope else { return nil }
                return BrowserResult.result(in: card)
            }.first
        }
        #expect(results.map(\.title) == ["Gion House", "Two more to compare"])
        #expect(results.last?.items.map(\.url.absoluteString) == ["https://hotels.example/pontocho", "https://stays.example/river"])
        #expect(results.last?.items.map(\.detail) == ["¥14,500 a night", nil])
        #expect(Set(results.map(\.id)).count == 2)
    }

    @Test func aPictureStaysOnTheDeviceUntilPreviewsAreTurnedOff() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pictures = BrowserPictures(folder: folder)
        let client = BrowserPreviewsFakeClient()
        let id = "r_" + String(repeating: "1", count: 32)
        client.answers = { _, _ in ["resultId": .string(id), "jpeg": .string(Self.jpeg)] }
        func picture(_ connection: (scope: String, client: any BrowserPreviewsClient)?, scope: String = "home",
                     agent: String = "default") async -> Data? {
            let connection = connection.map { UncheckedConnection(scope: $0.scope, client: $0.client) }
            return await pictures.picture(id, scope: scope, agentID: agent) { connection.map { ($0.scope, $0.client) } }
        }
        #expect(await picture(("other", client)) == nil, "The message's computer isn't the one in use")
        #expect(client.calls.isEmpty)
        #expect(await picture(("home", client)) == Data(base64Encoded: Self.jpeg))
        #expect(await picture(nil) == Data(base64Encoded: Self.jpeg), "Away from the computer")
        #expect(await picture(nil, scope: "other") == nil, "Never another computer's")
        #expect(await picture(nil, agent: "nova") == nil, "Never another agent's")
        #expect(client.calls.count == 1)
        await pictures.eraseAll()
        #expect(await picture(nil) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func aPictureOnItsWayWhenPreviewsGoOffIsNotKept() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pictures = BrowserPictures(folder: folder)
        let client = BrowserPreviewsFakeClient()
        let id = "r_" + String(repeating: "1", count: 32)
        client.answers = { _, _ in
            await pictures.eraseAll()
            return ["resultId": .string(id), "jpeg": .string(Self.jpeg)]
        }
        let connection = UncheckedConnection(scope: "home", client: client)
        #expect(await pictures.picture(id, scope: "home", agentID: "default") { (connection.scope, connection.client) } == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: Live

    @Test func aRunningTurnShowsItsPageAndGoesWithIt() async throws {
        let client = BrowserPreviewsFakeClient()
        client.answers = { [weak client] _, payload in
            #expect(payload["sessionId"]?.string == "chat-a" && payload["toolCallId"]?.string == "call-1")
            switch client?.calls.count {
            case 1: return Self.live()
            case 2:
                #expect(payload["knownFrameId"]?.string == "00000000000000aa")
                return Self.live(jpeg: nil)
            default: return client?.isDone == true ? ["state": .string("ended")] : Self.live("00000000000000bb")
            }
        }
        let model = BrowserLiveModel(connection: { ("home", client) }, interval: .milliseconds(10))
        let following = Task { await model.follow(Self.target) }
        try await Self.wait("shows") { model.shown == Self.target && model.look?.jpeg != nil }
        try await Self.wait("the same picture isn't sent again") { client.calls.count >= 2 }
        #expect(model.look?.jpeg != nil)
        try await Self.wait("the next one") { model.look?.frameID == "00000000000000bb" }
        client.isDone = true
        await following.value
        #expect(model.shown == nil && model.look == nil)
    }

    @Test func aPrivatePageTakesTheLastPictureAway() async throws {
        let client = BrowserPreviewsFakeClient()
        client.answers = { [weak client] _, _ in client?.isDone == true ? Self.live(nil, title: "") : Self.live() }
        let model = BrowserLiveModel(connection: { ("home", client) }, interval: .milliseconds(10))
        let following = Task { await model.follow(Self.target) }
        defer { following.cancel() }
        try await Self.wait("shows") { model.look?.jpeg != nil }
        client.isDone = true
        try await Self.wait("text only") { model.look?.jpeg == nil }
        #expect(model.look?.host == "hotels.example" && model.look?.title == "")
    }

    @Test func leavingTheChatOrTurningPreviewsOffClearsItAtOnce() async throws {
        let client = BrowserPreviewsFakeClient()
        client.answers = { _, _ in Self.live() }
        let model = BrowserLiveModel(connection: { ("home", client) }, interval: .milliseconds(10))
        let following = Task { await model.follow(Self.target) }
        try await Self.wait("shows") { model.look != nil }
        following.cancel()
        await model.follow(nil)
        #expect(model.look == nil && model.shown == nil)
        await following.value
        let calls = client.calls.count
        try await Task.sleep(for: .milliseconds(60))
        #expect(client.calls.count == calls && model.look == nil, "Nothing asks any more")
    }

    @Test func anotherComputerInUseEndsIt() async throws {
        let client = BrowserPreviewsFakeClient()
        client.answers = { _, _ in Self.live() }
        var scope = "home"
        let model = BrowserLiveModel(connection: { (scope, client) }, interval: .milliseconds(10))
        let following = Task { await model.follow(Self.target) }
        try await Self.wait("shows") { model.look != nil }
        scope = "studio"
        defer { following.cancel() }
        try await Self.wait("ends") { model.look == nil && model.shown == nil }
        let calls = client.calls.count
        try await Task.sleep(for: .milliseconds(60))
        #expect(client.calls.count == calls, "The other computer is never asked")
    }

    @Test func anOlderPluginIsAskedOnce() async throws {
        let client = BrowserPreviewsFakeClient()
        client.answers = { _, _ in throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let model = BrowserLiveModel(connection: { ("home", client) }, interval: .milliseconds(1))
        await model.follow(Self.target)
        #expect(client.calls.count == 1 && model.shown == nil)
    }

    @Test func onlyHermesBrowserToolsStartAPreview() {
        #expect(BrowserPreviewWire.isBrowserTool("browser_exec") && BrowserPreviewWire.isBrowserTool("browser_navigate"))
        #expect(!BrowserPreviewWire.isBrowserTool("browser_vault") && !BrowserPreviewWire.isBrowserTool("terminal"))
        #expect(!BrowserPreviewWire.isBrowserTool(nil))
    }

    // MARK: What the app says and sends

    @Test func theSpeakerNoteOffersResultsOnlyToAPluginThatTakesNineNames() {
        func renders(_ features: Set<String>) -> [String] {
            DirectHermesChatSpeakerNote.payload(agentID: "default", storedSessionID: "s", personID: "p", name: "Sam",
                                                pluginFeatures: features)["renders"]?.array?.compactMap(\.string) ?? []
        }
        let before: Set<String> = [BighelpCardObjects.feature, HTMLAppWire.feature, ImageDraftWire.feature, SpacesWire.feature,
                                   "native-html-products-v1"]
        #expect(renders(before).count == 8 && !renders(before).contains("browser_result"))
        #expect(renders(before.union([BrowserPreviewWire.feature])).contains("browser_result"))
    }

    @Test func everyAnswerFitsTheHTTPSizeFence() throws {
        for operation in BrowserPreviewsOperation.allCases {
            let budget = try #require(DirectHermesNativePluginClient.responseBudget(operation.workspaceOperation))
            #expect(budget.path.hasSuffix(operation == .live ? "browser-previews/live" : "browser-previews/picture"))
            #expect(budget.maximumResponseBytes <= DirectHermesHTTP.responseLimit(route: budget.path, method: "POST", query: []))
        }
    }
}

private struct UncheckedConnection: @unchecked Sendable {
    let scope: String
    let client: any BrowserPreviewsClient
}

@MainActor
private final class BrowserPreviewsFakeClient: BrowserPreviewsClient {
    var answers: ((BrowserPreviewsOperation, [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue])?
    var isDone = false
    private(set) var calls: [(operation: BrowserPreviewsOperation, payload: [String: BighelpJSONValue])] = []

    func perform(_ operation: BrowserPreviewsOperation,
                 payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] {
        calls.append((operation, payload))
        return try await answers?(operation, payload) ?? [:]
    }
}
