import Observation
import SwiftUI

/// Teamwork on a computer, as the bighelp plugin reports it (`native-team-v1`):
/// whether every agent is told about the others and how to ask them for help.
struct TeamworkStatus: Equatable, Sendable {
    struct Agent: Equatable, Sendable {
        let id: String
        let name: String
        let role: String
    }

    /// Another computer whose agents this one can message (Hermes `hermes peer`).
    struct Peer: Equatable, Sendable {
        let name: String
        let note: String
        let agents: [String]

        /// The words the person reads: the name the computer was linked with, else its id.
        var title: String {
            let cleaned = Self.cleanNote(note)
            return cleaned.isEmpty ? name.capitalized : cleaned
        }

        /// The agents it serves, as a person says them, or that it has a main one.
        var agentsText: String {
            agents.isEmpty ? String(localized: "its main agent")
                : agents.map(\.capitalized).joined(separator: ", ")
        }

        /// Strips control/bidi characters, collapses line breaks and repeated whitespace, and caps length.
        static func cleanNote(_ raw: String) -> String {
            var collapsed = ""
            var lastWasSpace = true
            for scalar in raw.unicodeScalars.prefix(1024) {
                let value = scalar.value
                if value == 0x061C || (0x200E...0x200F).contains(value)
                    || (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value) {
                    continue
                }
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    if !lastWasSpace {
                        collapsed.append(" ")
                        lastWasSpace = true
                    }
                    continue
                }
                if CharacterSet.controlCharacters.contains(scalar) { continue }
                collapsed.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
            if collapsed.hasSuffix(" ") { collapsed.removeLast() }
            return String(collapsed.prefix(200))
        }
    }

    let enabled: Bool
    let agents: [Agent]
    /// Agents whose instructions carry the team brief now.
    let reached: [String]
    /// Agents the computer didn't save it for.
    let failed: [String]
    /// Other computers this one can message; empty when it's linked to none.
    let peers: [Peer]

    init(enabled: Bool, agents: [Agent], reached: [String], failed: [String], peers: [Peer] = []) {
        self.enabled = enabled
        self.agents = agents
        self.reached = reached
        self.failed = failed
        self.peers = peers
    }

    /// Read leniently: an unknown key is ignored, a bad agent is skipped.
    init(json: [String: BighelpJSONValue]) throws {
        guard let enabled = json["enabled"]?.boolean else { throw WorkspaceClientError.invalidResponse }
        func ids(_ key: String) -> [String] {
            (json[key]?.array ?? []).prefix(64).compactMap { $0.string.flatMap(AgentTalkIdentity.agentID(fromHandle:)) }
        }
        self.enabled = enabled
        agents = (json["agents"]?.array ?? []).prefix(64).compactMap { value in
            guard let row = value.object, let id = row["id"]?.string.flatMap(AgentTalkIdentity.agentID(fromHandle:)),
                  let name = row["name"]?.string, !name.isEmpty, name.count <= 120 else { return nil }
            return Agent(id: id, name: name, role: String((row["role"]?.string ?? "").prefix(200)))
        }
        reached = ids("reached")
        failed = ids("failed")
        // A computer linked to none sends no `peers`, and one whose entry lists no agents still
        // counts: its main agent answers to the peer's own name.
        var seenPeers: Set<String> = []
        var parsedPeers: [Peer] = []
        for value in (json["peers"]?.array ?? []).prefix(64) {
            guard parsedPeers.count < 8 else { break }
            guard let row = value.object, let rawName = row["name"]?.string else { continue }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard AgentTalkIdentity.isProfileID(name), seenPeers.insert(name).inserted else { continue }
            var seenAgents: Set<String> = []
            var peerAgents: [String] = []
            for item in (row["agents"]?.array ?? []).prefix(64) {
                guard peerAgents.count < 32 else { break }
                guard let rawAgent = item.string else { continue }
                let agent = rawAgent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard AgentTalkIdentity.isProfileID(agent), seenAgents.insert(agent).inserted else { continue }
                peerAgents.append(agent)
            }
            let note = Peer.cleanNote(row["note"]?.string ?? "")
            parsedPeers.append(Peer(name: name, note: note, agents: peerAgents))
        }
        peers = parsedPeers
    }
}

@MainActor
protocol TeamworkClient: AnyObject {
    /// The status; with `enabled`, turns teamwork on or off first.
    func team(enabled: Bool?) async throws -> TeamworkStatus
}

/// The plugin's `team` route on the computer in use.
@MainActor
final class DirectHermesTeamworkClient: TeamworkClient {
    static let feature = "native-team-v1"

    private let workspace: @MainActor () -> (any WorkspaceOperationPerforming)?

    init(workspace: @escaping @MainActor () -> (any WorkspaceOperationPerforming)?) {
        self.workspace = workspace
    }

    func team(enabled: Bool?) async throws -> TeamworkStatus {
        guard let workspace = workspace(), let owner = workspace.owner else {
            throw WorkspaceClientError.transportUnavailable
        }
        var payload: [String: BighelpJSONValue] = ["agentId": .string("default")]
        if let enabled { payload["enabled"] = .boolean(enabled) }
        do {
            return try TeamworkStatus(json: try await workspace.perform(.teamSettings, payload: payload, owner: owner))
        } catch WorkspaceClientError.conflict {
            // The plugin's context changed (412): the next call loads it again. Once.
            return try TeamworkStatus(json: try await workspace.perform(.teamSettings, payload: payload, owner: owner))
        }
    }
}

/// Demo mode's computer: three agents, teamwork off until you turn it on.
@MainActor
final class DemoTeamworkClient: TeamworkClient {
    static let shared = DemoTeamworkClient()
    private var enabled = false

    func team(enabled: Bool?) async throws -> TeamworkStatus {
        if let enabled { self.enabled = enabled }
        let agents = [TeamworkStatus.Agent(id: "finance", name: "Avery Park", role: "Finance agent"),
                      .init(id: "travel", name: "Mina Shah", role: "Travel agent"),
                      .init(id: "home", name: "Jordan Lee", role: "Home agent")]
        // One other computer, so the row under the switch has something to show in demo.
        let peers = [TeamworkStatus.Peer(name: "cabin", note: "the cabin computer", agents: ["ada"])]
        return TeamworkStatus(enabled: self.enabled, agents: agents,
                              reached: self.enabled ? agents.map(\.id) : [], failed: [], peers: peers)
    }
}

/// The Teamwork switch's state for one Settings screen.
@MainActor
@Observable
final class TeamworkModel {
    enum Load: Equatable { case idle, loading, loaded, needsPluginUpdate, needsPermission, unavailable }

    private(set) var load: Load = .idle
    private(set) var status: TeamworkStatus?
    private(set) var isSaving = false
    private(set) var errorMessage: String?

    @ObservationIgnored private let client: any TeamworkClient

    init(client: any TeamworkClient) {
        self.client = client
    }

    var isOn: Bool { status?.enabled ?? false }

    func refresh() async {
        if status == nil { load = .loading }
        await run(nil)
    }

    func set(_ enabled: Bool) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        await run(enabled)
    }

    private func run(_ enabled: Bool?) async {
        errorMessage = nil
        do {
            let status = try await client.team(enabled: enabled)
            self.status = status
            load = .loaded
            if !status.failed.isEmpty {
                let names = status.failed.map { id in status.agents.first { $0.id == id }?.name ?? id }
                let list = ChatAgentTalkPresentation.list(names)
                errorMessage = String(localized: "The computer didn't save it for \(list). Try again.")
            }
        } catch WorkspaceClientError.unavailable(.unsupportedOperation),
                WorkspaceClientError.unavailable(.pluginRequired) {
            load = .needsPluginUpdate
        } catch WorkspaceClientError.unavailable(.permissionRequired) {
            // An OpenClaw Gateway shows and saves this setting only for a pairing with Manage this Gateway.
            load = .needsPermission
        } catch {
            if status == nil { load = .unavailable }
            errorMessage = enabled == nil ? nil
                : String(localized: "The computer didn't save that. Try again in a moment.")
        }
    }

    /// The other computers this one's agents can message, as one line, or nil when there are none.
    var peerSummary: String? {
        guard let peers = status?.peers, !peers.isEmpty else { return nil }
        return peers.map { "\($0.title): \($0.agentsText)" }.joined(separator: " · ")
    }

    /// The line under the switch: what it does, or why it can't change now.
    var detail: String {
        switch load {
        case .needsPluginUpdate: return String(localized: "Update the plugin first.")
        case .needsPermission: return String(localized: "Needs Manage this Gateway")
        case .unavailable: return String(localized: "Connect your computer first.")
        case .idle, .loading, .loaded: return errorMessage ?? String(localized: "Bots ask each other for help")
        }
    }
}

/// Settings' Teamwork switch.
struct TeamworkToggle<Label: View>: View {
    let model: TeamworkModel
    @ViewBuilder let label: (String) -> Label

    var body: some View {
        Toggle(isOn: Binding(get: { model.isOn }, set: { on in Task { await model.set(on) } })) {
            label(model.detail)
        }
        .disabled(model.load != .loaded || model.isSaving)
        // By model: Settings makes a new one for another computer.
        .task(id: ObjectIdentifier(model)) { if model.load == .idle { await model.refresh() } }
        .accessibilityIdentifier("settings.teamwork")
    }
}
