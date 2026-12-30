import Foundation
import Testing
@testable import Bighelp

/// Settings › Chat › Chat title: off by default, and only a title the chat really has
/// shows under the agent's name.
@MainActor
struct ChatSessionTitleHeaderTests {
    @Test func itIsOffUntilChosen() {
        let suite = "session-title-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(defaults.object(forKey: ChatLayoutPreferences.showsSessionTitleKey) == nil)
        #expect(ChatLayoutPreferences.showsSessionTitleByDefault == false)
    }

    @Test func aRealTitleShows() {
        #expect(ChatModel.headerSessionTitle(from: "Trip planning") == "Trip planning")
        #expect(ChatModel.headerSessionTitle(from: "  Budget for October \n") == "Budget for October")
        #expect(ChatModel.headerSessionTitle(from: "Bot Chat · Oct 18") == "Bot Chat · Oct 18")
    }

    @Test func mainChatKeepsItsLocalNameWhenTheGatewayReportsUsage() {
        let source = SessionRecord(id: "c", kind: .direct, agentIDs: ["default"], title: "Main Chat",
                                   remoteStoredID: "stored", openClawMain: true)
        let model = ChatModel(conversationID: source.id, client: ConversationFixtureClient(),
                              initialItems: [], sourceSession: source)
        model.reconcileSessionContext(SessionContextSnapshot(
            sessionId: source.id, title: "Gateway label", model: "test", contextUsed: 10, contextMax: 100,
            contextPercent: 10, compressions: 0, isCompacting: false, updatedAt: 123))
        #expect(model.sessionContext?.contextUsed == 10)
        #expect(model.headerSessionTitle == "Main Chat")
        let row = ChatsInboxRow(session: source.summary, hostID: nil, isCode: false)
        #expect(!row.canMoveToProject && !row.canRename && !row.canArchive)
        #expect(row.canPin && row.activityKey == BotChatActivityStore.liveKey("default"))
    }

    /// An untitled chat holds the placeholder "New chat", and a Hermes agent's home chat is "Bot Chat":
    /// neither says which chat this is, so the header shows only the agent's name.
    @Test func placeholdersAndBlanksShowNothing() {
        for title in ["", "   ", "New chat", "Bot Chat"] {
            #expect(ChatModel.headerSessionTitle(from: title) == nil, "\(title)")
        }
    }

    @Test func theModelsTitleFollowsRenames() {
        let model = ChatModel(conversationID: "c", client: ConversationFixtureClient(), initialItems: [])
        #expect(model.headerSessionTitle == nil, "A new chat has no title yet")
        model.sessionTitle = "Packing list"
        #expect(model.headerSessionTitle == "Packing list")
    }
}
