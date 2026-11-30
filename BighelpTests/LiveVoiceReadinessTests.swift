import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Bighelp

@MainActor
struct LiveVoiceReadinessTests {
    @Test func connectedIsNotShownUntilTheMicrophoneIsRunning() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.jobs": return ["voiceId": .string(voiceID), "jobs": .array([])]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }
        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        #expect(peer.answerApplied)
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        #expect(model.phase == .connecting)
        peer.running = true
        for _ in 0..<50 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        model.setSpeakerMuted(true)
        #expect(model.isSpeakerMuted)
        #expect(!model.isMuted)
        #expect(peer.playbackMuteChanges == [true])
        model.receive(["voiceId": .string(voiceID), "event": .object([
            "kind": .string("provider_error"), "fatal": .boolean(false)
        ])], owner: owner)
        #expect(model.phase == .live)
        #expect(!peer.closed)
    }

    @Test func resumedInterruptionReturnsToReadinessOnlyWhilePeerIsConnected() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.jobs": return ["voiceId": .string(voiceID), "jobs": .array([])]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }
        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)

        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)
        peer.onInterruption?(false)
        for _ in 0..<100 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)

        peer.onInterruption?(true)
        peer.onConnectionState?(.disconnected)
        #expect(model.phase == .connecting)
        peer.onInterruption?(false)
        #expect(model.phase == .connecting)

        // If audio resumes while disconnected, reconnecting must return to .live instead of
        // staying stuck in .interrupted.
        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)
        peer.onInterruption?(false)
        #expect(model.phase == .connecting)
        peer.onConnectionState?(.connected)
        for _ in 0..<100 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
    }

    @Test func liveVoiceDefaultsToSpeakerOutput() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.jobs": return ["voiceId": .string(voiceID), "jobs": .array([])]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }

        #expect(peer.answerApplied)
        #expect(model.speakerEnabled)
        #expect(peer.speakerChanges == [true])
    }

    @Test func liveVoiceShowsOnlyVerifiedDelegationStatus() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where voiceID.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!voiceID.isEmpty)

        model.receive(["voiceId": .string(voiceID), "event": .object([
            "kind": .string("delegation_status"), "state": .string("working"),
            "delegationId": .string("delegation-verified")
        ])], owner: owner)
        #expect(model.workStatus == .working)

        model.receive(["voiceId": .string(voiceID), "event": .object([
            "kind": .string("delegation_status"), "state": .string("result_sent"),
            "delegationId": .string("not-admitted")
        ])], owner: owner)
        #expect(model.workStatus == .working)

        model.receive(["voiceId": .string(voiceID), "event": .object([
            "kind": .string("delegation_status"), "state": .string("result_sent"),
            "delegationId": .string("delegation-verified")
        ])], owner: owner)
        #expect(model.workStatus == .resultSent)
    }

    @Test func backgroundScenePhaseKeepsLiveCallRunningAndDisappearEndsIt() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        var closeCount = 0
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.close":
                closeCount += 1
                return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        var holdCount = 0
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer }, holdHostConnection: {
            holdCount += 1
            return { holdCount -= 1 }
        })
        defer { model.end() }

        let host = LiveVoiceSceneHostState()
        let controller = UIHostingController(rootView: LiveVoiceSceneHost(state: host, model: model))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        for _ in 0..<200 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        #expect(holdCount == 1)

        // Locking the phone / backgrounding the app must keep the live call open and audio running.
        host.scenePhase = .inactive
        try await Task.sleep(for: .milliseconds(50))
        host.scenePhase = .background
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.phase == .live)
        #expect(model.isCallOpen)
        #expect(!peer.closed)
        #expect(closeCount == 0)
        #expect(holdCount == 1)

        // Coming back to the foreground leaves the same call running.
        host.scenePhase = .active
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.phase == .live)
        #expect(!peer.closed)

        // Dismissing the view (onDisappear) ends the call cleanly and releases the host hold.
        host.isPresented = false
        for _ in 0..<200 where model.phase != .ended { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .ended)
        #expect(peer.closed)
        for _ in 0..<200 where closeCount == 0 || model.isClosing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closeCount == 1)
        #expect(holdCount == 0)
    }

    @Test func interruptionEndedWithoutResumeEndsOpenCallAndReleasesHostHold() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        var closeCount = 0
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.close":
                closeCount += 1
                return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        var holdCount = 0
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer }, holdHostConnection: {
            holdCount += 1
            return { holdCount -= 1 }
        })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        #expect(holdCount == 1)

        // Incoming phone call / Siri takes audio -> paused.
        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)
        #expect(model.isCallOpen)
        #expect(!peer.closed)

        // Interruption ends with shouldResume == false -> call ends cleanly rather than hanging.
        peer.onInterruptionEndedWithoutResume?()
        #expect(model.phase == .ended)
        #expect(!model.isCallOpen)
        #expect(peer.closed)
        for _ in 0..<200 where closeCount == 0 || model.isClosing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closeCount == 1)
        #expect(holdCount == 0)
    }

    @Test func hostConnectionDropWhileOpenEndsCallWithoutZombieSession() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        var ownerIsCurrent = true
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner && ownerIsCurrent })
        var holdCount = 0
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer }, holdHostConnection: {
            holdCount += 1
            return { holdCount -= 1 }
        })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        #expect(holdCount == 1)

        // Simulate host socket disconnect while the phone is locked: owner is no longer current.
        ownerIsCurrent = false
        for _ in 0..<300 where model.phase != .ended { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .ended)
        #expect(!model.isCallOpen)
        #expect(peer.closed)
        #expect(holdCount == 0)
    }

    @Test func resumedInterruptionRestoresExplicitMuteState() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }

        model.setMuted(true)
        #expect(peer.muteChanges == [true])

        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)
        peer.onInterruption?(false)
        #expect(model.phase == .live)
        #expect(model.isMuted)
        #expect(peer.muteChanges == [true, true])
    }

    @Test func returningToForegroundReconcilesMissedInterruptionEnd() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }

        let host = LiveVoiceSceneHostState()
        let controller = UIHostingController(rootView: LiveVoiceSceneHost(state: host, model: model))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        for _ in 0..<200 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }

        model.setMuted(true)
        host.scenePhase = .background
        try await Task.sleep(for: .milliseconds(50))
        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)

        // Returning to .active when iOS missed the interruption-ended notification resumes cleanly
        // without overriding the user's mute choice.
        host.scenePhase = .active
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        #expect(peer.resumeCount == 1)
        #expect(model.isMuted)
        #expect(peer.muteChanges == [true, true])
    }

    @Test func interruptedCallStaysInterruptedAcrossDisconnectAndReconnect() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(agentName: "Fixture", client: client, makePeer: { peer })
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }

        peer.onInterruption?(true)
        #expect(model.phase == .interrupted)

        // A transient disconnect shows `.connecting`, and reconnecting while audio is still
        // paused returns to `.interrupted` instead of prematurely reporting `.live`.
        peer.onConnectionState?(.disconnected)
        #expect(model.phase == .connecting)
        peer.onConnectionState?(.connected)
        #expect(model.phase == .interrupted)

        peer.onInterruption?(false)
        #expect(model.phase == .live)
    }

    @Test func interruptedCallRecoversWithoutForegroundTransitionWhenOtherAudioStops() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        var otherAudioPlaying = true
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(
            agentName: "Fixture",
            client: client,
            makePeer: { peer },
            isOtherAudioPlaying: { otherAudioPlaying },
            interruptionRetryDelay: .milliseconds(25),
            maxOtherAudioChecks: 10
        )
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }

        // Interruption occurs while already foregrounded (no reconcileForeground() call):
        // waits while other audio plays without stealing focus, then recovers once it stops.
        peer.onInterruption?(true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(model.phase == .interrupted)
        #expect(peer.resumeCount == 0)

        otherAudioPlaying = false
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .live)
        #expect(peer.resumeCount == 1)
    }

    @Test func interruptedCallEndsCleanlyWhenUnrecoverableWithoutForegroundTransition() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        peer.resumeError = BighelpRealtimeAudioPeer.Failure.audioUnavailable
        var voiceID = ""
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })
        let model = LiveVoiceModel(
            agentName: "Fixture",
            client: client,
            makePeer: { peer },
            isOtherAudioPlaying: { false },
            interruptionRetryDelay: .milliseconds(20)
        )
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }

        // Route/audio failure while already foregrounded retries once and ends cleanly instead of hanging.
        peer.onInterruption?(true)
        for _ in 0..<200 where model.phase != .ended { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.phase == .ended)
        #expect(peer.closed)
        #expect(peer.resumeCount == 2)
    }

    @Test func closeBackgroundTaskExpirationCancelsCloseAndReleasesHostHold() async throws {
        let owner = LiveVoiceOwner(hostID: "host", authorizationID: "owner", agentID: "default", sessionID: "voice")
        let peer = ReadinessPeer()
        var voiceID = ""
        var closeStarted = false
        var closeCancelled = false
        let client = LiveVoiceControlClient(owner: owner, operation: { operation, fields in
            switch operation {
            case "voice.live.status": return ["available": .boolean(true)]
            case "voice.live.offer":
                voiceID = fields["voiceId"]?.string ?? ""
                return ["voiceId": .string(voiceID), "sdp": .string(ReadinessPeer.sdp)]
            case "voice.live.close":
                closeStarted = true
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    closeCancelled = true
                    throw error
                }
                return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            default: return ["voiceId": .string(voiceID), "closed": .boolean(true)]
            }
        }, isOwnerCurrent: { $0 == owner })

        var holdCount = 0
        var triggerExpiration: (@MainActor () -> Void)?
        var endedBackgroundTaskCount = 0
        let model = LiveVoiceModel(
            agentName: "Fixture",
            client: client,
            makePeer: { peer },
            holdHostConnection: {
                holdCount += 1
                return { holdCount -= 1 }
            },
            beginCloseBackgroundTask: { onExpire in
                triggerExpiration = onExpire
                return { endedBackgroundTaskCount += 1 }
            }
        )
        defer { model.end() }

        model.start()
        for _ in 0..<100 where !peer.answerApplied { try await Task.sleep(for: .milliseconds(10)) }
        peer.running = true
        model.receive(["voiceId": .string(voiceID), "event": .object(["kind": .string("started")])], owner: owner)
        for _ in 0..<200 where model.phase != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(holdCount == 1)

        model.end()
        #expect(model.isClosing)
        #expect(holdCount == 1)
        for _ in 0..<100 where !closeStarted { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closeStarted)
        let expire = try #require(triggerExpiration)

        expire()
        #expect(!model.isClosing)
        #expect(holdCount == 0)
        for _ in 0..<100 where !closeCancelled { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closeCancelled)
        #expect(endedBackgroundTaskCount == 1)
        #expect(model.cleanupMessage?.contains("unconfirmed") == true)
    }
}

@MainActor
@Observable
private final class LiveVoiceSceneHostState {
    var scenePhase: ScenePhase = .active
    var isPresented = true
}

private struct LiveVoiceSceneHost: View {
    let state: LiveVoiceSceneHostState
    let model: LiveVoiceModel

    var body: some View {
        Group {
            if state.isPresented {
                LiveVoiceView(model: model)
            } else {
                Color.clear
            }
        }
        .environment(\.scenePhase, state.scenePhase)
    }
}

@MainActor
private final class ReadinessPeer: LiveVoiceAudioPeer {
    static let sdp = "v=0\r\na=fingerprint:sha-256 00:11\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
    var onConnectionState: (@MainActor (BighelpRealtimeAudioPeer.ConnectionState) -> Void)?
    var onAudioRoute: (@MainActor (String) -> Void)?
    var onInterruption: (@MainActor (Bool) -> Void)?
    var onInterruptionEndedWithoutResume: (@MainActor () -> Void)?
    var answerApplied = false
    var running = false
    var closed = false
    var muteChanges: [Bool] = []
    var speakerChanges: [Bool] = []
    var playbackMuteChanges: [Bool] = []
    var resumeCount = 0
    var resumeError: (any Error)?
    func makeOffer() async throws -> String { Self.sdp }
    func applyAnswer(_ sdp: String) async throws { answerApplied = true; onConnectionState?(.connected) }
    func setMuted(_ muted: Bool) { muteChanges.append(muted) }
    func setPlaybackMuted(_ muted: Bool) { playbackMuteChanges.append(muted) }
    func setSpeakerEnabled(_ enabled: Bool) throws { speakerChanges.append(enabled) }
    func setDefaultSpeakerOutput() throws { speakerChanges.append(true) }
    func resumeAudio() throws {
        resumeCount += 1
        if let resumeError { throw resumeError }
    }
    func statistics() async throws -> BighelpRealtimeAudioPeer.MediaStatistics {
        .init(audioDeviceRunning: running)
    }
    func close() { closed = true }
}
