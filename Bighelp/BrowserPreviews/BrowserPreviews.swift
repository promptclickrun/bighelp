import CryptoKit
import Foundation
import OSLog
import UIKit

/// What an agent's browser shows (docs/BROWSER_PREVIEWS.md, plugin feature `native-browser-previews-v1`): the
/// page of a running turn, read-only and only in its own chat, and pages saved under an answer.
enum BrowserPreviewWire {
    static let feature = "native-browser-previews-v1"
    /// What the speaker note adds to `renders` when the plugin lists the feature.
    static let renders = ["browser_result"]
    static let maximumPictureBytes = 262_144

    /// Hermes' own browser tools. `browser_vault` fills in saved sign-ins, so it never starts a preview.
    static func isBrowserTool(_ name: String?) -> Bool {
        guard let name else { return false }
        return name.hasPrefix("browser_") && name != "browser_vault"
    }

    static func isResultID(_ value: String) -> Bool {
        let digits = value.utf8.dropFirst(2)
        return value.hasPrefix("r_") && digits.count == 32
            && digits.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func jpeg(_ value: BighelpJSONValue?) -> Data? {
        guard let encoded = value?.string, encoded.utf8.count <= maximumPictureBytes * 2,
              let data = Data(base64Encoded: encoded), data.count <= maximumPictureBytes,
              data.starts(with: [0xff, 0xd8, 0xff]) else { return nil }
        return data
    }
}

/// The turn a live preview follows: this chat, and a browser tool call seen starting in its running turn. The
/// plugin answers nothing for another chat's call, also with the same agent.
struct BrowserLiveTarget: Hashable, Sendable {
    let agentID: String
    let sessionID: String
    let turnID: String
    let toolCallID: String
}

struct BrowserLiveLook: Equatable, Sendable {
    /// Empty for a page the computer keeps as text (a sign-in, a payment, an account).
    let title: String
    let host: String
    let frameID: String?
    let jpeg: Data?
    var isEmpty: Bool { title.isEmpty && host.isEmpty && jpeg == nil }
}

/// A page the agent kept under its answer. The card in the message says everything but the picture, which the
/// computer keeps under `id`.
struct BrowserResult: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let title: String
        let detail: String?
        let url: URL
    }

    let id: String
    let title: String
    let host: String
    let url: URL?
    let summary: String?
    let savedAt: Date
    let hasPicture: Bool
    let items: [Item]

    /// Older readers show the text element. Only a card whose text says the same is one of ours.
    static func result(in card: BighelpCardDocument) -> BrowserResult? {
        guard card.root == "browser_result", card.elements.count == 1,
              let element = card.elements[card.root]?.object, element["type"]?.string == "text",
              let props = element["props"]?.object, props.count == 1,
              let binding = props["value"]?.object, binding.count == 1,
              let fields = element["browser_result"]?.object, let result = BrowserResult(fields),
              binding["literal"]?.string == result.fallback else { return nil }
        return result
    }

    var fallback: String {
        ([title, host, summary ?? ""] + items.map { [$0.title, $0.detail].compactMap { $0 }.joined(separator: " — ") })
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private init?(_ fields: [String: BighelpJSONValue]) {
        guard let id = fields["result_id"]?.string, BrowserPreviewWire.isResultID(id),
              let title = Self.text(fields["title"], limit: 120), let host = fields["host"]?.string, host.count <= 253,
              let saved = fields["saved_at"]?.string, let savedAt = ISO8601DateFormatter().date(from: saved),
              case .boolean(let hasPicture)? = fields["picture"] else { return nil }
        var url: URL?
        if let link = fields["url"] {
            guard let page = Self.page(link) else { return nil }
            url = page
        }
        var items: [Item] = []
        if let rows = fields["items"] {
            guard let rows = rows.array, (1...5).contains(rows.count) else { return nil }
            for row in rows {
                guard let row = row.object, let title = Self.text(row["title"], limit: 160),
                      let page = Self.page(row["url"]) else { return nil }
                items.append(Item(title: title, detail: Self.text(row["detail"], limit: 120), url: page))
            }
        }
        self.id = id
        self.title = title
        self.host = host
        self.url = url
        summary = Self.text(fields["summary"], limit: 280)
        self.savedAt = savedAt
        self.hasPicture = hasPicture
        self.items = items
    }

    private static func text(_ value: BighelpJSONValue?, limit: Int) -> String? {
        guard let text = value?.string, !text.isEmpty, text.unicodeScalars.count <= limit,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    private static func page(_ value: BighelpJSONValue?) -> URL? {
        guard let link = value?.string, link.utf8.count <= 2_048,
              let url = URL(string: link, encodingInvalidCharacters: false) else { return nil }
        return try? BighelpCardNetworkPolicy.validate(url).url
    }
}

// MARK: - The plugin's routes

enum BrowserPreviewsOperation: CaseIterable, Sendable {
    case live, picture

    var workspaceOperation: WorkspaceOperation {
        switch self {
        case .live: .browserPreviewsLive
        case .picture: .browserPreviewsPicture
        }
    }
}

@MainActor
protocol BrowserPreviewsClient: AnyObject {
    func perform(_ operation: BrowserPreviewsOperation,
                 payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue]
}

@MainActor
final class DirectHermesBrowserPreviewsClient: BrowserPreviewsClient {
    private let workspace: @MainActor () -> (any WorkspaceOperationPerforming)?

    init(workspace: @escaping @MainActor () -> (any WorkspaceOperationPerforming)?) {
        self.workspace = workspace
    }

    func perform(_ operation: BrowserPreviewsOperation,
                 payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] {
        guard let workspace = workspace(), let owner = workspace.owner else {
            throw WorkspaceClientError.transportUnavailable
        }
        do {
            return try await workspace.perform(operation.workspaceOperation, payload: payload, owner: owner)
        } catch WorkspaceClientError.conflict {
            // The plugin's context changed (412): the next call loads it again. Once.
            return try await workspace.perform(operation.workspaceOperation, payload: payload, owner: owner)
        }
    }
}

/// The computer in use for browser previews. Set up by the app, as `HTMLAppHost` is.
@MainActor
enum BrowserPreviewHost {
    static var connection: @MainActor () -> (scope: String, client: any BrowserPreviewsClient)? = { nil }
}

/// Saved results' pictures on this device (Caches), so a result still has its picture away from the computer.
/// With previews off none is read, fetched or kept (Settings › Appearance › Chat layout).
actor BrowserPictures {
    static let shared = BrowserPictures()
    static let maximumPictures = 60
    private static let log = Logger(subsystem: "app.loopdy.mobile", category: "BrowserPreviews")

    let folder: URL
    /// Goes up as everything is erased: a picture that was on its way then isn't kept.
    private var generation = 0

    init(folder: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BighelpBrowserPictures", isDirectory: true)) {
        self.folder = folder
    }

    func picture(_ resultID: String, scope: String, agentID: String,
                 connection: @MainActor @Sendable () -> (scope: String, client: any BrowserPreviewsClient)?
                    = { BrowserPreviewHost.connection() }) async -> Data? {
        let file = url(resultID, scope: scope, agentID: agentID)
        if let data = try? Data(contentsOf: file) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return data
        }
        let started = generation
        guard let data = await Self.fetch(resultID, scope: scope, agentID: agentID, connection: connection),
              started == generation, !Task.isCancelled else { return nil }
        keep(data, at: file)
        return data
    }

    @MainActor
    private static func fetch(_ resultID: String, scope: String, agentID: String,
                              connection: @MainActor @Sendable () -> (scope: String, client: any BrowserPreviewsClient)?
    ) async -> Data? {
        // The message's own computer, not whichever is in use.
        guard let host = connection(), host.scope == scope else { return nil }
        do {
            let reply = try await host.client.perform(.picture, payload: ["agentId": .string(agentID),
                                                                         "resultId": .string(resultID)])
            guard reply["resultId"]?.string == resultID else { return nil }
            return BrowserPreviewWire.jpeg(reply["jpeg"])
        } catch {
            log.info("browser picture unavailable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func eraseAll() {
        generation += 1
        try? FileManager.default.removeItem(at: folder)
    }

    private func keep(_ data: Data, at file: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        guard files.count > Self.maximumPictures else { return }
        func used(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
        }
        for file in files.sorted(by: { used($0) < used($1) }).prefix(files.count - Self.maximumPictures) {
            try? manager.removeItem(at: file)
        }
    }

    private func url(_ resultID: String, scope: String, agentID: String) -> URL {
        let name = SHA256.hash(data: Data("\(scope)\n\(agentID)\n\(resultID)".utf8))
        return folder.appendingPathComponent(name.map { String(format: "%02x", $0) }.joined() + ".jpg")
    }
}

// MARK: - A running turn

/// Follows the browser of one running turn while its chat shows. Nothing it reads is kept.
@MainActor
@Observable
final class BrowserLiveModel {
    /// The turn with something to show. Apart from `look`, so the chat's rows don't change with every picture.
    private(set) var shown: BrowserLiveTarget?
    private(set) var look: BrowserLiveLook?

    @ObservationIgnored private let connection: @MainActor () -> (scope: String, client: any BrowserPreviewsClient)?
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private var generation = 0

    init(connection: @escaping @MainActor () -> (scope: String, client: any BrowserPreviewsClient)?
            = { BrowserPreviewHost.connection() }, interval: Duration = .seconds(2)) {
        self.connection = connection
        self.interval = interval
    }

    /// Runs until the turn ends, the task is cancelled, or the computer turns out to have no previews.
    func follow(_ target: BrowserLiveTarget?) async {
        generation += 1
        let mine = generation
        show(nil, for: nil)
        guard let target, let scope = connection()?.scope else { return }
        defer { if mine == generation { show(nil, for: nil) } }
        var hasAnswered = false
        var misses = 0
        while !Task.isCancelled {
            // Another computer came into use: its agent with the same name isn't this one.
            guard let host = connection(), host.scope == scope else { return }
            do {
                var payload: [String: BighelpJSONValue] = [
                    "agentId": .string(target.agentID), "sessionId": .string(target.sessionID),
                    "toolCallId": .string(target.toolCallID)]
                if let known = look?.frameID { payload["knownFrameId"] = .string(known) }
                let reply = try await host.client.perform(.live, payload: payload)
                guard mine == generation, !Task.isCancelled else { return }
                if reply["state"]?.string == "live" {
                    hasAnswered = true
                    misses = 0
                    show(read(reply), for: target)
                } else {
                    // The tool's start can reach the chat just before the plugin has it.
                    misses += 1
                    if hasAnswered || misses >= 3 { return }
                }
            } catch WorkspaceClientError.unavailable {
                return
            } catch {
                guard mine == generation else { return }
                // A picture that can't be renewed isn't live.
                show(nil, for: nil)
                misses += 1
                if misses >= 5 { return }
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    private func read(_ reply: [String: BighelpJSONValue]) -> BrowserLiveLook {
        let frameID = reply["frameId"]?.string
        let jpeg = BrowserPreviewWire.jpeg(reply["jpeg"]) ?? (frameID != nil && frameID == look?.frameID ? look?.jpeg : nil)
        return BrowserLiveLook(title: String((reply["title"]?.string ?? "").prefix(160)),
                               host: String((reply["host"]?.string ?? "").prefix(253)),
                               frameID: jpeg == nil ? nil : frameID, jpeg: jpeg)
    }

    private func show(_ look: BrowserLiveLook?, for target: BrowserLiveTarget?) {
        let look = look?.isEmpty == true ? nil : look
        if self.look != look { self.look = look }
        let shown = look == nil ? nil : target
        if self.shown != shown { self.shown = shown }
    }
}

extension ChatModel {
    /// The running turn's browser, once its first browser tool started. A group chat has several agents' turns,
    /// each in a chat of its own, so it has none.
    var browserLiveTarget: BrowserLiveTarget? {
        guard isSending, !isBotMode, let turnID = nativeTurnID, let client = nativeConversationClient else { return nil }
        let call = activityLedger.events(for: turnID).first {
            $0.toolCallID != nil && BrowserPreviewWire.isBrowserTool($0.toolName)
        }
        return call?.toolCallID.map {
            BrowserLiveTarget(agentID: client.profile, sessionID: client.storedID, turnID: turnID, toolCallID: $0)
        }
    }
}
