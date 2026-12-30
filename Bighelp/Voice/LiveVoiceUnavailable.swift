import Foundation

/// Why live voice can't start in a chat, as the voice screen says it (`LiveVoiceUnavailableView`).
/// Worked out when voice opens, from what the app knows about the computer and the chat then.
enum LiveVoiceUnavailable: String, Error, Equatable, Sendable {
    /// No connection to the computer yet, or its plugin wasn't read on this connection yet.
    case connecting
    /// The chat has no session on the computer yet.
    case chatOpening
    /// Live voice talks with one agent; a group chat has several.
    case groupChat
    /// The computer has no bighelp plugin turned on.
    case pluginNotInstalled
    /// The plugin is installed, but the Hermes dashboard serving the app hasn't loaded it.
    case pluginNotLoaded
    /// The plugin didn't answer for another reason: a dropped answer, a refused sign-in.
    case pluginUnreachable
    /// The plugin runs, but this Hermes or plugin doesn't offer live voice.
    case voiceNotOffered
    /// An OpenClaw Gateway takes calls itself, and this one can't from this app: it has no Talk,
    /// or the pairing can't send.
    case talkNotSetUp
    /// Demo mode has no computer.
    case demo

    static let feature = "native-voice-v1"

    /// Nil when live voice can start: the chat is one agent's, the computer is connected, its
    /// plugin offers live voice and the chat has a session there. `features` is nil until the
    /// plugin's list was read on this connection; `plugin` then says why it wasn't. On an OpenClaw
    /// computer `features` also holds what the Gateway does itself, and the plugin is optional.
    static func reason(connected: Bool, features: Set<String>?, plugin: NativeWorkspaceRuntime.PluginState,
                       isDirectChat: Bool, chatReady: Bool, openClaw: Bool = false) -> Self? {
        guard isDirectChat else { return .groupChat }
        guard connected else { return .connecting }
        guard let features else {
            return switch plugin {
            case .unknown: .connecting
            case .notInstalled: openClaw ? .talkNotSetUp : .pluginNotInstalled
            case .notLoaded: .pluginNotLoaded
            case .unreachable, .running: .pluginUnreachable
            }
        }
        guard features.contains(feature) else { return openClaw ? .talkNotSetUp : .voiceNotOffered }
        return chatReady ? nil : .chatOpening
    }

    var title: String {
        switch self {
        case .connecting: String(localized: "Not connected yet")
        case .chatOpening: String(localized: "This chat is still opening")
        case .pluginNotInstalled: String(localized: "The Bighelp plugin is missing")
        case .pluginNotLoaded: String(localized: "Restart Hermes to finish")
        case .groupChat, .pluginUnreachable, .voiceNotOffered, .talkNotSetUp, .demo:
            String(localized: "Live voice isn't available")
        }
    }

    var message: String {
        switch self {
        case .connecting:
            String(localized: "Bighelp is still connecting to your computer. Try again in a moment.")
        case .chatOpening:
            String(localized: "Bighelp is still opening this chat on your computer. Try again in a moment.")
        case .groupChat:
            String(localized: "Live voice talks with one bot, and this chat has more than one.")
        case .pluginNotInstalled:
            String(localized: "Live voice needs the Bighelp plugin on your computer. Set it up in Settings › Voice, then try again.")
        case .pluginNotLoaded:
            String(localized: "The Bighelp plugin is installed, but the Hermes dashboard on your computer hasn't loaded it yet. Restart the dashboard and the messaging gateway on your computer, then try again.")
        case .pluginUnreachable:
            String(localized: "Bighelp couldn't reach the Bighelp plugin on your computer just now. Try again in a moment.")
        case .voiceNotOffered:
            String(localized: "The Hermes on your computer doesn't offer live voice. Update Hermes and the Bighelp plugin in Settings, on your computer's page, then try again.")
        case .talkNotSetUp:
            String(localized: "This OpenClaw connection cannot start live calls. Check its live voice availability in Bighelp Settings › Voice and make sure the pairing can send messages.")
        case .demo:
            String(localized: "Demo mode has no computer for live voice.")
        }
    }

    /// Why an OpenClaw Gateway can't start the call that was asked for, and the way out
    /// (the adapter's `openclaw_…` reasons). Nil for any other reason: Hermes' have Hermes' words.
    static func openClawMessage(_ reason: String) -> String? {
        switch reason {
        case "openclaw_use_api_key":
            String(localized: "OpenClaw on your computer has no ChatGPT sign-in for GPT-Live. Sign in to ChatGPT there, or pick GPT-Live, API key in Settings › Voice.")
        case "openclaw_use_subscription":
            String(localized: "OpenClaw on your computer has no OpenAI API key for GPT-Live. Add one there, or pick GPT-Live, Codex subscription in Settings › Voice.")
        case "openclaw_not_set_up":
            String(localized: "No GPT-Live account is ready on your OpenClaw computer. Check the selected account in Bighelp Settings › Voice.")
        case "openclaw_voice_provider_missing":
            String(localized: "The OpenClaw voice provider is not enabled. Open Bighelp Settings › Voice to enable live voice on this computer.")
        case "openclaw_voice_model_unavailable":
            String(localized: "This OpenClaw version does not offer the selected live voice model. Check for a computer update in Bighelp Settings.")
        case "openclaw_needs_plugin": OpenClawPlugin.explanation(for: .geminiLive)
        default: nil
        }
    }

    /// The connection and the chat's session come by themselves a moment after a chat opens, so voice
    /// waits for them (`ShellFeatureStore.waitForLiveVoice`) before it says it can't start.
    var passesByItself: Bool { self == .connecting || self == .chatOpening }

    /// Trying again helps once the computer or the chat is ready, or after a step on the computer.
    var canTryAgain: Bool { self != .groupChat && self != .demo }
}
