import ImageIO
import SwiftUI

/// The page the agent's browser shows now, under the running turn. It's a picture: looking never touches the
/// browser. A tap makes it bigger.
struct BrowserLiveCard: View {
    let model: BrowserLiveModel
    @State private var isOpen = false
    @BighelpThemeReader private var theme

    var body: some View {
        if let look = model.look {
            Button { isOpen = true } label: {
                VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                    BrowserPicture(jpeg: look.jpeg)
                    HStack(alignment: .firstTextBaseline, spacing: BighelpTokens.space8) {
                        BrowserPageText(title: look.title.isEmpty ? String(localized: "Browsing") : look.title,
                                        host: look.host, summary: nil)
                        Spacer(minLength: 0)
                        BrowserLiveTag()
                    }
                }
                .modifier(BrowserCardSurface())
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(look.jpeg == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(look.jpeg == nil ? "" : String(localized: "Shows it bigger. You can only watch."))
            .accessibilityIdentifier("browser-preview.live")
            .bighelpFullScreenCover(isPresented: $isOpen) { BrowserLiveScreen(model: model) }
        }
    }
}

private struct BrowserLiveScreen: View {
    let model: BrowserLiveModel
    @Environment(\.dismiss) private var dismiss
    @BighelpThemeReader private var theme

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: BighelpTokens.space16) {
                BrowserPicture(jpeg: model.look?.jpeg)
                BrowserPageText(title: model.look?.title ?? "", host: model.look?.host ?? "", summary: nil)
                BrowserLiveTag()
                Spacer(minLength: 0)
            }
            .padding(BighelpTokens.space16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.canvas.ignoresSafeArea())
            .navigationTitle("Browser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("browser-preview.done")
                }
            }
        }
        .accessibilityIdentifier("browser-preview.screen")
    }
}

private struct BrowserLiveTag: View {
    @BighelpThemeReader private var theme

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Color.green).frame(width: 8, height: 8).accessibilityHidden(true)
            Text("Live")
        }
        .font(.bighelp(.footnote, weight: .medium))
        .foregroundStyle(theme.primaryText.opacity(0.8))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(theme.canvas, in: .capsule)
        .overlay { Capsule().stroke(theme.border, lineWidth: 0.5) }
        .fixedSize()
    }
}

/// A page the agent kept under this answer. It says Saved and when, so it never passes for the live page; a tap
/// opens the page itself.
struct BrowserResultCard: View {
    let result: BrowserResult
    @Environment(\.chatCardInteractions) private var interactions
    @AppStorage(LinkPreviewPreferences.enabledKey) private var showsPreviews = true
    @State private var picture: Data?
    @BighelpThemeReader private var theme

    private struct PictureKey: Equatable {
        let id: String
        let scope: String?
        let isShown: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space12) {
            if let url = result.url {
                Link(destination: url) { page.contentShape(.rect) }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isLink)
                    .accessibilityIdentifier("browser-result.open")
            } else {
                page.accessibilityElement(children: .combine)
            }
            ForEach(result.items.indices, id: \.self) { index in
                Divider()
                BrowserResultRow(item: result.items[index]).accessibilityIdentifier("browser-result.item.\(index)")
            }
            Label {
                Text("Saved \(result.savedAt.formatted(date: .abbreviated, time: .shortened))")
            } icon: {
                Image(systemName: "bookmark")
            }
            .font(.bighelp(.caption))
            .foregroundStyle(theme.secondaryText)
            .accessibilityIdentifier("browser-result.saved")
        }
        .modifier(BrowserCardSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-result.card")
        .task(id: PictureKey(id: result.id, scope: interactions?.scope.authorityID, isShown: showsPicture)) {
            // Turned off while it shows: the picture goes at once.
            guard showsPicture, let scope = interactions?.scope, scope.isUsable else { picture = nil; return }
            picture = await BrowserPictures.shared.picture(result.id, scope: scope.authorityID, agentID: scope.profileID)
        }
    }

    private var showsPicture: Bool { showsPreviews && result.hasPicture }

    private var page: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space12) {
            if showsPicture, let picture {
                BrowserPicture(jpeg: picture).accessibilityIdentifier("browser-result.picture")
            }
            HStack(alignment: .top, spacing: BighelpTokens.space8) {
                BrowserPageText(title: result.title, host: result.host, summary: result.summary)
                Spacer(minLength: 0)
                if result.url != nil { BrowserOpensOutside() }
            }
        }
    }
}

private struct BrowserResultRow: View {
    let item: BrowserResult.Item

    var body: some View {
        Link(destination: item.url) {
            HStack(alignment: .top, spacing: BighelpTokens.space8) {
                BrowserPageText(title: item.title, host: item.url.host ?? "", summary: item.detail)
                Spacer(minLength: 0)
                BrowserOpensOutside()
            }
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isLink)
    }
}

private struct BrowserOpensOutside: View {
    @BighelpThemeReader private var theme

    var body: some View {
        Image(systemName: "arrow.up.right")
            .font(.bighelp(.caption))
            .foregroundStyle(theme.secondaryText)
            .accessibilityHidden(true)
    }
}

private struct BrowserPageText: View {
    let title: String
    let host: String
    let summary: String?
    @BighelpThemeReader private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.bighelp(.subheadline, weight: .semibold))
                .foregroundStyle(theme.primaryText)
            if !host.isEmpty {
                Text(verbatim: host)
                    .font(.bighelp(.caption))
                    .foregroundStyle(theme.secondaryText)
            }
            if let summary {
                Text(verbatim: summary)
                    .font(.bighelp(.subheadline))
                    .foregroundStyle(theme.primaryText)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Always the same shape, so the chat doesn't move as pictures come and go.
private struct BrowserPicture: View {
    let jpeg: Data?
    @BighelpThemeReader private var theme

    var body: some View {
        theme.canvas
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    VStack(spacing: BighelpTokens.space8) {
                        Image(systemName: "eye.slash").font(.bighelp(.title3)).accessibilityHidden(true)
                        Text("No picture of this page").font(.bighelp(.footnote))
                    }
                    .foregroundStyle(theme.secondaryText)
                }
            }
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(image == nil ? Text("No picture of this page") : Text("Picture of the page"))
    }

    private var image: UIImage? {
        guard let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1_440,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct BrowserCardSurface: ViewModifier {
    @BighelpThemeReader private var theme

    func body(content: Content) -> some View {
        content
            .padding(BighelpTokens.space16)
            .frame(maxWidth: 420, alignment: .leading)
            .background(theme.surface, in: .rect(cornerRadius: BighelpCardDesignTokens.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: BighelpCardDesignTokens.cornerRadius, style: .continuous)
                    .stroke(theme.border, lineWidth: 0.5)
            }
    }
}

/// Follows the running turn's browser while its chat is on screen and previews are on.
struct BrowserLiveFollowing: ViewModifier {
    let model: BrowserLiveModel
    let target: BrowserLiveTarget?
    @AppStorage(LinkPreviewPreferences.enabledKey) private var showsPreviews = true
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.task(id: scenePhase == .active && showsPreviews ? target : nil) { [target] in
            await model.follow(scenePhase == .active && showsPreviews ? target : nil)
        }
    }
}
