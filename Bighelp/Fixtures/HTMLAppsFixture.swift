import Foundation

#if DEBUG
import UIKit

/// `-test-html-apps`: the person asks for two apps and the agent answers with a card for each, as
/// `bighelp_show_app` makes them. The demo computer (`DemoHTMLAppsClient`) serves their pages.
enum HTMLAppsFixture {
    static var tripBudget: HTMLAppCard {
        HTMLAppCard(appID: DemoHTMLAppsClient.tripBudgetID, title: "Trip budget",
                    description: "Split $2,400 across travel, food and fun, then send your pick.",
                    sendsAnswers: true, isLive: false)
    }

    static var gardenWatch: HTMLAppCard {
        HTMLAppCard(appID: DemoHTMLAppsClient.gardenWatchID, title: "Garden watch",
                    description: "Soil, temperature and the last watering, from the sensors.",
                    sendsAnswers: false, isLive: true)
    }

    /// A card holding one app, fenced the way hosts deliver cards in a reply.
    static func fenced(_ app: HTMLAppCard, products: [BighelpJSONValue]? = nil) -> String {
        let props: [String: BighelpJSONValue] = [
            "app_id": .string(app.appID), "description": .string(app.description),
            "sends_answers": .boolean(app.sendsAnswers), "live": .boolean(app.isLive),
        ]
        let comparison = products != nil && ProcessInfo.processInfo.arguments.contains("-test-products-only")
        let root = comparison ? "comparison" : "app"
        var element: [String: BighelpJSONValue] = [
            "type": .string(comparison ? "text" : HTMLAppWire.type),
            "props": .object(comparison ? ["value": .object(["literal": .string("Canvas bag — £39\nFolding travel bag — £25")])] : props),
            "children": .array([]),
        ]
        if let products {
            element["products"] = .array(ProcessInfo.processInfo.arguments.contains("-test-empty-products") ? [] : products)
        }
        var document: [String: BighelpJSONValue] = [
            "schema": .string("loopdy.card"), "version": .integer(1), "title": .string(app.title),
            "spoken_summary": .string("An app to open in Bighelp: \(app.title)."), "data_sources": .array([]),
            "root": .string(root), "elements": .object([root: .object(element)]),
        ]
        let hash = HTMLAppHash.sha256(Data(app.appID.utf8))
        document["content_hash"] = .string(hash)
        document["card_id"] = .string(String(hash.prefix(32)))
        document["origin"] = .string("live")
        document["created_at"] = .string("2026-11-07T12:00:00Z")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(BighelpJSONValue.object(document))) ?? Data()
        return "```\(ChatCardMessageProjection.fenceLanguage)\n" + String(decoding: json, as: UTF8.self) + "\n```"
    }
}

extension ConversationFixtures {
    @MainActor
    static var htmlAppsPreview: SessionRecord {
        let agent = TimelineSender.agent(id: "finance", snapshot: .init(name: "Avery Park"))
        let person = TimelineSender.user(snapshot: .init(name: "You"))
        if ProcessInfo.processInfo.arguments.contains("-test-shopping-cards") {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96), format: format)
            let picture = renderer.jpegData(withCompressionQuality: 0.8) { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
                UIImage(systemName: "bag.fill")?.withTintColor(.systemIndigo, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: 12, y: 8, width: 72, height: 80))
            }
            let comparison = HTMLAppsFixture.fenced(HTMLAppsFixture.tripBudget, products: [
                .object(["title": .string("Canvas bag"), "url": .string("https://shop.example/canvas"),
                         "thumbnail_jpeg": .string(picture.base64EncodedString()),
                         "price": .string("£39"), "previous_price": .string("£45")]),
                .object(["title": .string("Folding travel bag"), "price": .string("£25"), "url": .string("https://store.example/folding")]),
            ])
            let answer = "- [Canvas bag](https://shop.example/canvas) excludes delivery.\n\n" + comparison
            return SessionRecord(id: "demo-finance", kind: .direct, agentIDs: ["finance"], title: "Apps", items: [
                TimelineItem(id: "bags", role: .human, sender: person,
                             content: .message("Compare two bags for the trip and help me budget."), metadata: .init(sourceOrder: 1)),
                TimelineItem(id: "comparison", role: .assistant, sender: agent, content: .message(answer),
                             metadata: .init(sourceOrder: 10)),
            ], hasAcceptedMessage: true)
        }
        let items = [
            TimelineItem(id: "html-apps-q1", role: .human, sender: person,
                         content: .message("Can you make a little app to split our weekend trip budget?"),
                         metadata: .init(sourceOrder: 1)),
            TimelineItem(id: "html-apps-trip", role: .assistant, sender: agent,
                         content: .message("Here it is. Move the sliders, then send me what you pick.\n\n"
                                           + HTMLAppsFixture.fenced(HTMLAppsFixture.tripBudget)),
                         metadata: .init(sourceOrder: 10)),
            TimelineItem(id: "html-apps-q2", role: .human, sender: person,
                         content: .message("And one to watch the garden sensors?"),
                         metadata: .init(sourceOrder: 20)),
            TimelineItem(id: "html-apps-garden", role: .assistant, sender: agent,
                         content: .message("Done. It updates on its own while it's open.\n\n"
                                           + HTMLAppsFixture.fenced(HTMLAppsFixture.gardenWatch)),
                         metadata: .init(sourceOrder: 30)),
        ]
        return SessionRecord(id: "demo-finance", kind: .direct, agentIDs: ["finance"], title: "Apps",
                             items: items, hasAcceptedMessage: true)
    }
}
#endif
