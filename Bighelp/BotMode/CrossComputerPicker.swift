import SwiftUI

/// Only contact a second computer when the person asks to see its bots.
@MainActor
struct CrossComputerPicker: View {
    let peers: RegistryRoomPeerHosts
    let count: Int
    @Binding var selected: [HermesBotModePeerCandidate]
    @State private var rows: [UUID: [HermesBotModePeerCandidate]] = [:]
    @State private var loading: UUID?
    @State private var failed: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space12) {
            Text("Other computers").bighelpFont(.body)
            Text("Pick at least one bot from this computer, then add bots from another computer.")
                .bighelpFont(.metadata)
                .foregroundStyle(.secondary)
            ForEach(peers.additionalComputers) { host in
                Button {
                    Task { await load(host) }
                } label: {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        Text(host.name)
                        Spacer()
                        Text(host.softwareName).foregroundStyle(.secondary)
                        if loading == host.id { ProgressView() }
                        else { Image(systemName: rows[host.id] == nil ? "chevron.down" : "arrow.clockwise") }
                    }
                    .frame(minHeight: BighelpTokens.hitTarget)
                }
                .disabled(loading != nil)
                .accessibilityIdentifier("group.computer." + host.id.uuidString)
                if failed == host.id {
                    Text("Couldn’t load this computer’s bots. Check its connection and try again.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows[host.id] ?? [], id: \.profileID) { candidate in
                    let chosen = selected.contains(candidate)
                    Button {
                        if chosen { selected.removeAll { $0 == candidate } }
                        else if count < BotModeRoom.maximumMembers { selected.append(candidate) }
                    } label: {
                        HStack {
                            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                            Text(candidate.name)
                            Spacer()
                        }
                        .padding(.leading, BighelpTokens.space16)
                        .frame(minHeight: BighelpTokens.hitTarget)
                    }
                    .disabled(!chosen && count >= BotModeRoom.maximumMembers)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier("group.peer." + host.id.uuidString + "." + candidate.profileID)
                }
            }
        }
        .onChange(of: peers.additionalComputers.map(\.id)) { _, ids in
            selected.removeAll { peer in !ids.contains(where: { $0.uuidString == peer.hostID }) }
        }
    }

    private func load(_ host: BighelpConfiguredHost) async {
        guard loading == nil else { return }
        loading = host.id
        failed = nil
        defer { loading = nil }
        do {
            let values = try await peers.candidates(on: host)
            guard peers.additionalComputers.contains(host) else { return }
            selected.removeAll { $0.hostID == host.id.uuidString && !values.contains($0) }
            rows[host.id] = values
        } catch { failed = host.id }
    }
}
