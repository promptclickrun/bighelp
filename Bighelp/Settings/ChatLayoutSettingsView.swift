import SwiftUI

/// Saved on this device. Chat views read them with `@AppStorage`, so a change
/// shows the next time a chat draws.
enum ChatLayoutPreferences {
    static let avatarSizeKey = "bighelp.chat.avatar-size"
    static let showsAgentNameKey = "bighelp.chat.shows-agent-name"
    static let textSizeKey = "bighelp.chat.text-size"
    static let densityKey = "bighelp.chat.density"
    /// Settings › Appearance › Agent messages (`ChatAgentMessageStyle`).
    static let agentMessageStyleKey = "bighelp.appearance.agent-messages"
    /// With a hardware keyboard, Return sends (true) or adds a line (false).
    static let returnSendsKey = "bighelp.chat.return-sends"
    /// Settings › Chat › Chat title: the chat's title under the agent's name. Off by default.
    static let showsSessionTitleKey = "bighelp.chat.shows-session-title"
    static let showsSessionTitleByDefault = false
    /// Settings › Chat › Project names: each chat's project on a line of its own in
    /// Chats. On by default.
    static let showsChatProjectKey = "bighelp.chat-list.shows-project"
    static let showsChatProjectByDefault = true

    /// The Pro Max and Plus phones are at least this tall, in points.
    static let tallPhoneHeight: CGFloat = 900
}

/// The agent's avatar at the top of a chat.
enum ChatAvatarSize: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case small
    case medium
    case large

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Auto")
        case .small: String(localized: "Small")
        case .medium: String(localized: "Medium")
        case .large: String(localized: "Large")
        }
    }

    /// Auto keeps the large avatar on the tallest phones and uses Medium on the
    /// rest, where the header and bottom bar otherwise crowd the messages.
    /// At the chosen button size (Settings › Appearance).
    func points(screenHeight: CGFloat) -> CGFloat {
        let points: CGFloat = switch self {
        case .small: 44
        case .medium: 60
        case .large: 76
        case .automatic: screenHeight >= ChatLayoutPreferences.tallPhoneHeight ? 76 : 60
        }
        return BighelpTokens.scaled(points)
    }
}

/// Message text size, on top of the iPhone's own text size setting.
enum ChatTextSize: Int, CaseIterable, Identifiable, Sendable {
    case smaller = -2
    case small = -1
    case standard = 0
    case large = 1
    case larger = 2

    /// Messages size on top of the app's text size (Appearance); out of the box, the
    /// same size (one step under it before). A size someone picked is saved and stays.
    static let defaultSize: ChatTextSize = .standard

    var id: Self { self }

    var title: String {
        switch self {
        case .smaller: String(localized: "Smaller")
        case .small: String(localized: "Small")
        case .standard: String(localized: "Medium")
        case .large: String(localized: "Large")
        case .larger: String(localized: "Larger")
        }
    }

    var scale: CGFloat {
        switch self {
        case .smaller: 0.85
        case .small: 0.93
        case .standard: 1
        case .large: 1.1
        case .larger: 1.22
        }
    }
}

/// Room around and between messages.
enum ChatDensity: String, CaseIterable, Identifiable, Sendable {
    case comfortable
    case compact

    var id: Self { self }

    var title: String {
        switch self {
        case .comfortable: String(localized: "Comfortable")
        case .compact: String(localized: "Compact")
        }
    }

    /// Space below a message when the next one is from someone else.
    var messageSpacing: CGFloat { self == .compact ? 10 : BighelpTokens.space16 }
    var bubbleHorizontalPadding: CGFloat {
        self == .compact ? 11 : BighelpV3MessagePresentation.horizontalContentPadding
    }
    var bubbleVerticalPadding: CGFloat { self == .compact ? 7 : 10 }
}

/// Agent replies in a bubble (the default), or on the page at the chat lane's full width with no
/// fill, border or bubble padding. The person's own messages keep their bubble either way.
enum ChatAgentMessageStyle: String, CaseIterable, Identifiable, Sendable {
    case bubble
    case page

    var id: Self { self }

    var title: String {
        switch self {
        case .bubble: String(localized: "Bubble")
        case .page: String(localized: "On the page")
        }
    }
}

/// Settings › Appearance › Chat layout.
struct ChatLayoutSettingsView: View {
    @AppStorage(ChatLayoutPreferences.avatarSizeKey) private var avatarSize: ChatAvatarSize = .automatic
    @AppStorage(ChatLayoutPreferences.showsAgentNameKey) private var showsAgentName = true
    @AppStorage(ChatLayoutPreferences.textSizeKey) private var textSize: ChatTextSize = .defaultSize
    @AppStorage(ChatLayoutPreferences.densityKey) private var density: ChatDensity = .comfortable
    @AppStorage(LinkPreviewPreferences.enabledKey) private var showsLinkPreviews = true
    @BighelpThemeReader private var theme

    var body: some View {
        Form {
            Section {
                ChatLayoutPreview(avatarSize: avatarSize.points(screenHeight: previewScreenHeight),
                                  showsAgentName: showsAgentName, textSize: textSize, density: density)
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            }
            .listRowBackground(theme.canvas)

            Section {
                Picker("Avatar size", selection: $avatarSize) {
                    ForEach(ChatAvatarSize.allCases) { Text($0.title).tag($0) }
                }
                .bighelpSegmentedPicker()
                .frame(minHeight: BighelpTokens.hitTarget)
                .accessibilityIdentifier("chat-layout.avatar-size")
                Toggle("Show bot name", isOn: $showsAgentName)
                    .accessibilityIdentifier("chat-layout.shows-name")
            } header: {
                Text("Chat header")
            } footer: {
                Text(Self.headerNote)
            }
            .listRowBackground(theme.surface)

            Section {
                HStack(spacing: BighelpTokens.space12) {
                    Image(systemName: "textformat.size.smaller")
                        .accessibilityHidden(true)
                    Slider(value: textSizeValue, in: -2...2, step: 1)
                        .accessibilityLabel("Text size")
                        .accessibilityValue(textSize.title)
                        .accessibilityIdentifier("chat-layout.text-size")
                    Image(systemName: "textformat.size.larger")
                        .accessibilityHidden(true)
                }
                .frame(minHeight: BighelpTokens.hitTarget)
                Picker("Spacing", selection: $density) {
                    ForEach(ChatDensity.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("chat-layout.density")
                Toggle("Link previews", isOn: $showsLinkPreviews)
                    .accessibilityIdentifier("chat-layout.link-previews")
                    // The browser results' pictures on this device go too, not only from view.
                    .onChange(of: showsLinkPreviews) { _, isOn in
                        if !isOn { Task { await BrowserPictures.shared.eraseAll() } }
                    }
            } header: {
                Text("Messages")
            } footer: {
                Text(String(localized: "Text size: \(textSize.title). \(Self.messagesNote)"))
            }
            .listRowBackground(theme.surface)

            Section {
                Button("Reset to defaults") {
                    avatarSize = .automatic
                    showsAgentName = true
                    textSize = .defaultSize
                    density = .comfortable
                    showsLinkPreviews = true
                }
                .accessibilityIdentifier("chat-layout.reset")
            }
            .listRowBackground(theme.surface)
        }
        .bighelpFormSurface()
        .environment(\.defaultMinListRowHeight, BighelpTokens.hitTarget)
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle("Chat layout")
        .navigationBarTitleDisplayMode(.inline)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
        } action: { previewScreenHeight = $0 }
    }

    @State private var previewScreenHeight: CGFloat = 0

    private static var headerNote: String {
        #if targetEnvironment(macCatalyst)
        String(localized: """
            Auto uses the large avatar in tall windows and Medium in shorter ones. With the name hidden, click the \
            avatar for the bot's profile, or click and hold it to switch bots.
            """)
        #else
        String(localized: """
            Auto keeps the large avatar on the biggest iPhones and uses Medium on the rest. With the name hidden, \
            tap the avatar for the bot's profile, or touch and hold it to switch bots.
            """)
        #endif
    }

    private static var messagesNote: String {
        #if targetEnvironment(macCatalyst)
        // Appearance has the app-wide text size; this one is for messages only.
        String(localized: """
            It sizes message text, on top of the text size in Appearance. Link previews show a web link's picture, \
            title and summary in chats and the Feed. To make one, your Mac opens that page, without cookies.
            """)
        #else
        String(localized: """
            It sizes message text, on top of the text size in Appearance and your iPhone's own text size. Link \
            previews show a web link's picture, title and summary in chats and the Feed. To make one, your iPhone \
            opens that page, without cookies.
            """)
        #endif
    }

    private var textSizeValue: Binding<Double> {
        Binding(get: { Double(textSize.rawValue) },
                set: { textSize = ChatTextSize(rawValue: Int($0.rounded())) ?? .defaultSize })
    }
}

/// A small, static picture of the chat with the chosen layout.
private struct ChatLayoutPreview: View {
    let avatarSize: CGFloat
    let showsAgentName: Bool
    let textSize: ChatTextSize
    let density: ChatDensity
    @BighelpThemeReader private var theme
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                Circle()
                    .fill(theme.action)
                    .frame(width: avatarSize, height: avatarSize)
                if showsAgentName {
                    Text("Your bot")
                        .font(.bighelp(.subheadline).weight(.semibold))
                        .padding(.horizontal, BighelpTokens.space16)
                        .padding(.vertical, 6)
                        .background(theme.surface, in: Capsule())
                }
            }
            .padding(.bottom, BighelpTokens.space12)
            .animation(.snappy, value: avatarSize)
            .animation(.snappy, value: showsAgentName)

            bubble(String(localized: "Can you look over my notes before the meeting?"), outgoing: true)
                .padding(.bottom, density.messageSpacing)
            bubble(String(localized: "Sure. I added two questions and fixed the dates."), outgoing: false)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview of a chat with these settings")
        .accessibilityIdentifier("chat-layout.preview")
    }

    /// Message text before the chat's own size: the Mac's text styles are fixed, so
    /// there messages start from the size in Appearance, as they do in a chat.
    private var bodyPointSize: CGFloat {
        #if targetEnvironment(macCatalyst)
        Font.TextStyle.body.macPointSize
        #else
        bodySize
        #endif
    }

    private func bubble(_ text: String, outgoing: Bool) -> some View {
        HStack {
            if outgoing { Spacer(minLength: 40) }
            Text(text)
                .font(.system(size: (bodyPointSize * textSize.scale).rounded()))
                .foregroundStyle(outgoing ? theme.outgoingMessageForeground : theme.primaryText)
                .padding(.horizontal, density.bubbleHorizontalPadding)
                .padding(.vertical, density.bubbleVerticalPadding)
                .background(outgoing ? theme.outgoingMessageBackground : theme.incomingMessageBackground,
                            in: RoundedRectangle(cornerRadius: BighelpV3MessagePresentation.bubbleRadius,
                                                 style: .continuous))
            if !outgoing { Spacer(minLength: 40) }
        }
    }
}
