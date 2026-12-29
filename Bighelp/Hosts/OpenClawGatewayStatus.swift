import Foundation
import Observation

/// What an OpenClaw computer's page shows about its Gateway: its version, what this pairing may do, and why
/// the plugin's tools are off. The page reads it again on each connection (`OpenClawGatewayRows`), because the
/// Gateway comes back from a restart with other answers.
@MainActor
@Observable
final class OpenClawGatewayStatus {
    typealias Facts = OpenClawAdministration.GatewayFacts

    private(set) var facts: Facts?
    private(set) var toolsNote: String?
    @ObservationIgnored var wait: Duration = .seconds(1)

    /// A read that failed says nothing about the Gateway, so what was known before stays. A restarted Gateway
    /// takes connections three to five seconds before the plugin's route answers, so each is asked for again
    /// for about fifteen seconds, and not once it has answered. `plugin` is nil on a Gateway without it.
    func read(facts: @MainActor () async throws -> Facts,
              plugin: @MainActor () async throws -> DirectHermesNativeContext?) async {
        var hasFacts = false
        var hasPlugin = false
        for attempt in 0..<16 {
            if attempt > 0 { try? await Task.sleep(for: wait) }
            // The page closed, or this connection went: another one reads for itself.
            guard !Task.isCancelled else { return }
            if !hasFacts, let answer = try? await facts(), !Task.isCancelled {
                self.facts = answer
                hasFacts = true
            }
            if !hasPlugin, !Task.isCancelled {
                do {
                    let answer = try await plugin()
                    guard !Task.isCancelled else { return }
                    toolsNote = answer?.openClawToolsNote
                    hasPlugin = true
                } catch {}
            }
            if hasFacts, hasPlugin { return }
        }
    }
}
