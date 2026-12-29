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
    /// What became of Restart Gateway, until the Gateway answers again.
    private(set) var note: String?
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
                note = nil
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

    /// `send` asks the Gateway to restart. Nil when the computer isn't connected: nothing is sent then.
    func restart(_ send: (@MainActor () async throws -> Void)?) async {
        guard let send else {
            note = String(localized: "Not connected. Try again when this computer is connected.")
            return
        }
        do {
            try await send()
            note = String(localized: "The Gateway is restarting. Bighelp connects again by itself.")
        } catch {
            note = String(localized: "The Gateway did not confirm the restart.")
        }
    }
}
