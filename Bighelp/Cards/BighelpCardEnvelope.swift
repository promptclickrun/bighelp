import Foundation

enum BighelpCardEnvelope: Codable, Equatable, Sendable {
    case legacy(GenerativeUICard)
    case card(BighelpCardDocument)

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Header.self)
        let schema = try container.decode(String.self, forKey: .schema)
        let version = try container.decode(Int.self, forKey: .version)
        switch (schema, version) {
        case ("loopdy.card", 1):
            let card = try BighelpCardDocument(from: decoder)
            self = .card(try BighelpCardValidator.validateForStaticRelease(card))
        case ("loopdy.generative_ui", 1), ("loopdy.generative_ui", 2):
            self = .legacy(try GenerativeUICard(from: decoder))
        default:
            throw BighelpCardEnvelopeError.unsupported(schema: schema, version: version)
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .legacy(let value): try value.encode(to: encoder)
        case .card(let value): try value.encode(to: encoder)
        }
    }

    private enum Header: String, CodingKey { case schema, version }
}

enum BighelpCardEnvelopeError: Error, Equatable {
    case unsupported(schema: String, version: Int)
}

enum BighelpCardRendererResult {
    static let deliverySchema = "loopdy.card_delivery"
    static let deliveryInstruction = "Calling the renderer does not display the card. Include display_markdown exactly once in the assistant answer."

    static func decode(_ data: Data) throws -> BighelpCardEnvelope {
        if let raw = try? JSONDecoder().decode(BighelpCardEnvelope.self, from: data) {
            return raw
        }
        let value = try JSONDecoder().decode([String: BighelpJSONValue].self, from: data)
        guard Set(value.keys) == Set(["schema", "version", "card", "display_markdown", "instruction"]),
              value["schema"]?.string == deliverySchema,
              value["version"]?.integer == 1,
              value["instruction"]?.string == deliveryInstruction,
              let cardObject = value["card"]?.object,
              let markdown = value["display_markdown"]?.string else {
            throw BighelpCardEnvelopeError.unsupported(schema: value["schema"]?.string ?? "", version: value["version"]?.integer ?? 0)
        }
        let cardData = try JSONEncoder.sorted.encode(cardObject)
        let card = try JSONDecoder().decode(BighelpCardEnvelope.self, from: cardData)
        let prefix = "```loopdy-card\n"
        let suffix = "\n```"
        guard markdown.hasPrefix(prefix), markdown.hasSuffix(suffix) else {
            throw BighelpCardEnvelopeError.unsupported(schema: deliverySchema, version: 1)
        }
        let start = markdown.index(markdown.startIndex, offsetBy: prefix.count)
        let end = markdown.index(markdown.endIndex, offsetBy: -suffix.count)
        let fenced = Data(markdown[start..<end].utf8)
        let fencedCard = try JSONDecoder().decode(BighelpCardEnvelope.self, from: fenced)
        guard fencedCard == card else {
            throw BighelpCardEnvelopeError.unsupported(schema: deliverySchema, version: 1)
        }
        return card
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension BighelpCardEnvelope {
    var id: String {
        switch self {
        case .legacy(let card): card.id
        case .card(let card): card.id
        }
    }

    var title: String {
        switch self {
        case .legacy(let card): card.title
        case .card(let card): card.title
        }
    }

    /// What a card says out loud: its own spoken summary when it has one, else the title and body
    /// it draws. Read when a reply is spoken, so a card is heard as a card, never as its payload.
    var spokenText: String {
        switch self {
        case .card(let card):
            let summary = card.spokenSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            return summary.isEmpty ? card.title.trimmingCharacters(in: .whitespacesAndNewlines) : summary
        case .legacy(let card):
            return [card.title, card.subtitle ?? ""]
                .map { MarkdownDocument($0).visiblePlainText.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ". ")
        }
    }

    var component: GenerativeUIComponent? {
        guard case .legacy(let card) = self else { return nil }
        return card.component
    }

    var legacyCard: GenerativeUICard? {
        guard case .legacy(let card) = self else { return nil }
        return card
    }

    var documentCard: BighelpCardDocument? {
        guard case .card(let card) = self else { return nil }
        return card
    }
}
