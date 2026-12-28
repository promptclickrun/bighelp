import ImageIO
import SwiftUI

/// An agent's app in the chat (DESIGN.md › Agents' apps): an icon, the title, the agent's
/// description, what the app does ("Sends answers", "Live data"), and Open App. The chat only ever
/// draws this card; the page loads when the person opens it.
@MainActor
struct HTMLAppCardView: View {
    let app: HTMLAppCard
    /// The card's own ID, which keeps the answer it sent apart from other cards'.
    let cardID: String

    @Environment(\.chatCardInteractions) private var interactions
    @AppStorage(LinkPreviewPreferences.enabledKey) private var showsPreviews = true
    @State private var isOpen = false
    @State private var hasAnswered = false
    @BighelpThemeReader private var theme

    /// The chat this card is in, on the computer in use. Open App waits for it.
    private var identity: ChatCardInteractionIdentity? {
        guard let interactions else { return nil }
        let identity = ChatCardInteractionIdentity(scope: interactions.scope, messageID: cardID, cardID: cardID)
        return identity.isUsable ? identity : nil
    }

    var body: some View {
        let products = app.shoppingRows(previewsEnabled: showsPreviews)
        appCard(products)
    }

    private func appCard(_ products: [ShoppingProduct]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: BighelpTokens.space12) {
                Image(systemName: "apps.iphone")
                    .font(.bighelp(.title3, weight: .semibold))
                    .foregroundStyle(theme.actionForeground)
                    .frame(width: 44, height: 44)
                    .background(theme.action, in: .rect(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.title)
                        .font(.bighelp(.headline))
                        .foregroundStyle(theme.primaryText)
                    Text(app.description)
                        .font(.bighelp(.subheadline))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(4)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if app.sendsAnswers || app.isLive {
                HStack(spacing: BighelpTokens.space8) {
                    if app.sendsAnswers { tag("Sends answers", symbol: "arrowshape.turn.up.left") }
                    if app.isLive { tag("Live data", symbol: nil) }
                }
            }
            ShoppingRows(products: products, standalone: false)
            if hasAnswered {
                Label("You sent an answer", systemImage: "checkmark")
                    .font(.bighelp(.subheadline, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
            }
            Button {
                isOpen = true
            } label: {
                Text("Open App")
                    .font(.bighelp(.body, weight: .semibold))
                    .foregroundStyle(theme.actionForeground)
                    .frame(maxWidth: .infinity, minHeight: max(46, BighelpTokens.hitTarget))
                    .background(theme.action, in: .rect(cornerRadius: 14, style: .continuous))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(identity == nil)
            .accessibilityIdentifier("html-app.open")
        }
        .padding(BighelpTokens.space16)
        .frame(maxWidth: products.isEmpty ? 420 : 560, alignment: .leading)
        .background(theme.surface, in: .rect(cornerRadius: BighelpCardDesignTokens.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: BighelpCardDesignTokens.cornerRadius, style: .continuous)
                .stroke(theme.border, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("html-app.card")
        .onAppear(perform: readAnswered)
        .bighelpFullScreenCover(isPresented: $isOpen, onDismiss: readAnswered) {
            if let interactions, let identity {
                HTMLAppScreen(app: app, agentID: interactions.scope.profileID, send: { message in
                    try interactions.reply(message, for: identity)
                })
            }
        }
    }

    private func readAnswered() {
        guard let interactions, let identity else { return }
        hasAnswered = interactions.store.reply(for: identity) != nil
    }

    private func tag(_ title: String, symbol: String?) -> some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).accessibilityHidden(true)
            } else {
                Circle().fill(Color.green).frame(width: 8, height: 8).accessibilityHidden(true)
            }
            Text(title)
        }
        .font(.bighelp(.footnote, weight: .medium))
        .foregroundStyle(theme.primaryText.opacity(0.8))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(theme.canvas, in: .capsule)
        .overlay { Capsule().stroke(theme.border, lineWidth: 0.5) }
    }
}

struct ShoppingComparisonView: View {
    let products: [ShoppingProduct]
    @AppStorage(LinkPreviewPreferences.enabledKey) private var showsPreviews = true
    @BighelpThemeReader private var theme

    var body: some View {
        if showsPreviews {
            VStack(alignment: .leading, spacing: 14) {
                ShoppingRows(products: products, standalone: true)
            }
            .padding(BighelpTokens.space16)
            .frame(maxWidth: 560, alignment: .leading)
            .background(theme.surface, in: .rect(cornerRadius: BighelpCardDesignTokens.cornerRadius))
        }
    }
}

private struct ShoppingRows: View {
    let products: [ShoppingProduct]
    let standalone: Bool

    var body: some View {
        ForEach(products.indices, id: \.self) { index in
            if index > 0 || !standalone { Divider() }
            ShoppingProductRow(product: products[index])
                .accessibilityIdentifier("html-app.product.\(index)")
        }
    }
}

private struct ShoppingProductRow: View {
    let product: ShoppingProduct
    @BighelpThemeReader private var theme
    #if targetEnvironment(macCatalyst)
    private let size = CGSize(width: 120, height: 104)
    #else
    private let size = CGSize(width: 72, height: 80)
    #endif

    var body: some View {
        Link(destination: product.destination) {
            HStack(spacing: BighelpTokens.space12) {
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: 10))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: product.title)
                        .font(.bighelp(.subheadline, weight: .semibold))
                    Text(verbatim: product.destination.host ?? "")
                        .font(.bighelp(.caption))
                        .foregroundStyle(theme.secondaryText)
                    if let price = product.price {
                        Text(verbatim: price).font(.bighelp(.subheadline, weight: .bold))
                        if let previous = product.previousPrice {
                            Text(verbatim: previous).strikethrough()
                                .font(.bighelp(.caption))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.right").font(.bighelp(.caption))
                    .foregroundStyle(theme.secondaryText)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(theme.primaryText)
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: product.spokenLabel))
        .accessibilityAddTraits(.isLink)
    }

    private var picture: UIImage? {
        guard let data = product.thumbnail,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 240,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
