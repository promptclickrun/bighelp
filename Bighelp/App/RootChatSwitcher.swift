import SwiftUI

// The switcher beside a chat (`BighelpChatSwitcher`): a coding session's other sessions, else the bots.
// On the iPhone Duo's cover screen the column starts with work in another chat (`WorkingChatPill`).
extension RootShellView {
    /// Keep the switcher and work in another chat on the same bar as the destination's actions.
    func chatSideColumn(for conversationID: String, agentID: String?) -> ChatSideColumn {
        let switcher = chatSwitcherColumn(for: conversationID, agentID: agentID)
        let showsWork = WorkingChatPill.isShown(screen: screen, hasSwitcher: switcher != nil)
        let work = showsWork
            ? WorkingChatPill(working: { workElsewhere(than: conversationID) }, open: { openWorkingChat($0) })
            : nil
        return ChatSideColumn(screen: screen, isCurrent: appState.path.last == .chat(conversationID: conversationID),
                              switcher: switcher, work: work)
    }

    /// The column for the chat with `conversationID`, where one shows: nil with the switcher turned
    /// off, or with fewer than two places to go.
    func chatSwitcherColumn(for conversationID: String, agentID: String?) -> AnyView? {
        guard BighelpChatSwitcher.isShown(isOn: settings.chatSwitcherEnabled, screen: screen,
                                          horizontalSizeClass: horizontalSizeClass) else { return nil }
        if let store = codeHome, store.scopeID == currentWorkspaceOwner?.cacheScopeID,
           store.sessions.contains(where: { $0.id == conversationID }) {
            let reader = CodeChatStatusReader(catalog: sessionCatalog, features: featureStore)
            guard store.switcherSessions(reader: reader).count > 1 else { return nil }
            return AnyView(CodeSessionSwitcher(store: store, reader: reader, currentID: conversationID,
                                               onOpen: { session in
                // In place of the chat that's open, so Back still goes to where it was opened from.
                if case .chat? = appState.path.last { appState.path.removeLast() }
                openCodeSession(session)
            }))
        }
        let context = simpleBotsContext
        guard SimpleBotsSwitcher.top(context).count > 1 else { return nil }
        return AnyView(SimpleBotsSwitcher(context: context, currentAgentID: agentID, beforeOpen: {
            // A side-switch is a replacement, not another push. Keep the
            // list/project that opened this chat as the native Back target.
            if appState.path.last == .chat(conversationID: conversationID) {
                appState.path.removeLast()
            }
        }))
    }
}

struct ChatSideColumn: ViewModifier {
    let screen: BighelpScreenGeometry
    let isCurrent: Bool
    let switcher: AnyView?
    let work: WorkingChatPill?
    @Environment(\.bighelpVerticalBarEdge) private var verticalBarEdge

    func body(content: Content) -> some View {
        let bar = BighelpActivityBar(edge: verticalBarEdge, isCurrent: isCurrent)
        content
            .environment(\.bighelpActivityBar, bar)
            // The native bar owns its entire edge, including while the keyboard compresses it.
            .bighelpSideColumn(screen, isShown: bar == .inline && (switcher != nil || work != nil)) {
                VStack(spacing: BighelpTokens.space8) {
                    work
                    switcher
                }
            }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            .toolbar {
                if #available(iOS 27.1, *), bar == .active {
                    if let work { WorkingChatToolbarItem(pill: work) }
                    if let switcher {
                        ToolbarItem(placement: .bottomBar) {
                            switcher.environment(\.bighelpActivityBar, bar)
                        }
                        .axisBehavior(.verticalPreferred)
                    }
                }
            }
            #endif
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
/// Observe streaming work here so changes don't redraw the destination or leave an empty slot.
@available(iOS 27.1, *)
private struct WorkingChatToolbarItem: ToolbarContent {
    let pill: WorkingChatPill

    var body: some ToolbarContent {
        if let activity = pill.working() {
            ToolbarItem(placement: .bottomBar) {
                Button {
                    BighelpKeyboard.dismiss()
                    pill.open(activity)
                } label: {
                    // The native bottom bar projects Label titles into a text
                    // button even with iconOnly. Supply a bounded view alone.
                    SimpleBotFace(agentID: activity.agentID, name: activity.name, imageURL: activity.imageURL,
                                  size: 32, activity: activity.kind == .waiting ? .waiting : .working(tool: nil))
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(activity.name), \(activity.kind.label)")
                .accessibilityHint("Opens the chat where it works")
                .accessibilityIdentifier("chat.working-elsewhere")
            }
            .axisBehavior(.verticalPreferred)
        }
    }
}
#endif

/// A coding session's switcher: reads the sessions again as their states change.
private struct CodeSessionSwitcher: View {
    let store: CodeHomeStore
    let reader: CodeChatStatusReader
    let currentID: String
    let onOpen: (CodeSessionRecord) -> Void

    var body: some View {
        let sessions = store.switcherSessions(reader: reader)
        BighelpChatSwitcherColumn(stops: sessions.enumerated().map { index, entry in
            let (session, status) = entry
            return BighelpChatSwitcherStop(
                id: session.id, title: session.title, state: status.switcherLabel,
                isCurrent: session.id == currentID,
                face: AnyView(CodeSessionSwitcherTile(title: session.title, status: status,
                                                      color: CodeSessionColor.color(at: index))),
                open: { onOpen(session) })
        })
    }
}
