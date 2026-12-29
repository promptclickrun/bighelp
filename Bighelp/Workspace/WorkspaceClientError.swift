import Foundation

enum WorkspaceClientError: Error, Equatable, LocalizedError, Sendable {
    case unavailable(WorkspaceUnavailableReason)
    case ownerChanged
    case authenticationRequired
    case invalidRequest
    case invalidResponse
    case transportUnavailable
    case rejected(code: String?, message: HermesRefusalMessage = .none)
    case conflict
    case outcomeUnknown
    case capacityExceeded

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason.message
        case .ownerChanged: "The selected computer or connection changed. Reopen this screen before continuing."
        case .authenticationRequired: "Sign in to this computer again."
        case .invalidRequest: "This computer request is invalid."
        case .invalidResponse: "The computer returned an unsupported or invalid response."
        case .transportUnavailable: "The computer is unavailable. Check its connection and try again."
        case .rejected(let code, let message):
            Self.workspaceFilesMessage(code) ?? message.sentence ?? "The computer rejected this operation."
        case .conflict: "The computer state changed. Reload it before applying your changes."
        case .outcomeUnknown: "The computer did not confirm this action. Check its current state before trying again."
        case .capacityExceeded: "This operation exceeds the supported size or capacity."
        }
    }

    /// The app's own code for a plugin that can't find hosted Hermes' workspace
    /// folder: an older one, or a new one Hermes hasn't restarted to load.
    static let workspacePluginOutdated = "bighelp_workspace_plugin_outdated"

    /// The plugin's reasons it can't share an agent's files, said plainly, each
    /// with what to fix on the computer. Nil for any other refusal.
    static func workspaceFilesMessage(_ code: String?) -> String? {
        switch code {
        case workspacePluginOutdated:
            "Bighelp needs the newest Bighelp plugin on this computer to find this bot's folder. Update it in "
                + "Settings, under this computer's Plugin version. If it's already up to date, restart Hermes to "
                + "finish the update, then try again."
        case "workspace_not_configured":
            "This bot's chats start in a folder that isn't its own, like Hermes's program folder or the "
                + "computer's top folder, so Bighelp won't show it. Make a folder named “workspace” in the bot's "
                + "Hermes folder, or choose a working folder for the bot in Hermes, then try again."
        case "workspace_in_container":
            "This bot works inside a container, so its files aren't on the computer Bighelp can read."
        case "workspace_on_remote":
            "This bot works on another computer over SSH, so its files aren't on the computer Bighelp can read."
        case "workspace_windows_unsupported":
            "Bighelp can't show a bot's files from a Windows computer yet."
        case "workspace_hermes_folder":
            "This bot works in Hermes's own folder, which holds its settings and keys, so Bighelp won't show it. "
                + "Make a folder named “workspace” in it for the bot's files, then try again."
        case "workspace_unavailable":
            "This bot's working folder is missing on its computer, or Hermes can't open it."
        case "workspace_config_invalid":
            "Hermes can't read this bot's settings (config.yaml) on its computer. Fix them there, then try again."
        case "workspace_identity_changed", "workspace_changed":
            "This bot's working folder just changed. Try again."
        case "workspace_identity_unavailable", "workspace_files_unavailable":
            "This computer's Hermes can't share a bot's files yet. Update Hermes and the Bighelp plugin."
        default:
            nil
        }
    }
}
