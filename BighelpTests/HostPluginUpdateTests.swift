import Foundation
import Testing
@testable import Bighelp

@MainActor
struct HostPluginUpdateTests {
    @Test func versionsCompareNumerically() {
        #expect(HostPluginPin.compare("2.16.1", "2.16.0") == .orderedDescending)
        #expect(HostPluginPin.compare("2.9.0", "2.16.0") == .orderedAscending)
        #expect(HostPluginPin.compare("2.16", "2.16.0") == .orderedSame)
        #expect(HostPluginPin.compare("3.0.0", "2.99.99") == .orderedDescending)
    }

    @Test func onlyPlainDottedVersionsAreAccepted() {
        #expect(HostPluginPin.validVersion("2.16.1"))
        for bad in ["", "2.16.1-beta", "v2.16", "2.16.1\n", String(repeating: "1", count: 33)] {
            #expect(!HostPluginPin.validVersion(bad), "\(bad)")
        }
    }

    @Test func theInstalledListCarriesTheVersionOnDisk() throws {
        func list(_ version: BighelpJSONValue) -> BighelpJSONValue {
            .object(["plugins": .array([
                .object(["name": .string("other"), "key": .string("other"), "status": .string("enabled")]),
                .object(["name": .string("loopdy"), "key": .string("loopdy"), "status": .string("enabled"),
                         "pinned_sha": .string(String(repeating: "a", count: 40)), "version": version]),
            ])])
        }
        #expect(try HostInstalledPlugin.decodeList(list(.string("2.15.0"))).first?.version == "2.15.0")
        // A strange version string is ignored rather than trusted or fatal.
        #expect(try HostInstalledPlugin.decodeList(list(.string("<script>"))).first?.version == nil)
        #expect(try HostInstalledPlugin.decodeList(list(.null)).first?.version == nil)
    }

    @Test func aRestartRequiresTheEnabledReleaseWeAskedFor() throws {
        let sha = String(repeating: "a", count: 40)
        let release = PluginRelease(version: "3.60.0", pin: try HostPluginPin(revision: sha), notes: "")
        func confirms(_ pin: String?, version: BighelpJSONValue? = .string("3.60.0"),
                      status: String = "enabled") throws -> Bool {
            var row: [String: BighelpJSONValue] = [
                "name": .string("loopdy"), "key": .string("loopdy"), "status": .string(status)
            ]
            if let pin { row["pinned_sha"] = .string(pin) }
            row["version"] = version
            let rows = try HostInstalledPlugin.decodeList(.object(["plugins": .array([.object(row)])]))
            let installed = try #require(rows.first)
            return HostPluginUpdateModel.confirmsUpdate(installed, to: release)
        }
        #expect(try confirms(sha))
        #expect(try !confirms(String(repeating: "b", count: 40)))
        #expect(try !confirms(nil))
        #expect(try !confirms(sha, status: "disabled"))
        #expect(try !confirms(sha, status: "not enabled"))
        #expect(try !confirms(sha, version: nil))
        #expect(try !confirms(sha, version: .null))
        for version in ["", "bad", "3.59.0", "3.61.0"] {
            #expect(try !confirms(sha, version: .string(version)))
        }
    }

    @Test func recheckingAnUnconfirmedUpdateStillRequiresTheRequestedFiles() throws {
        let sha = String(repeating: "a", count: 40), other = String(repeating: "b", count: 40)
        let release = PluginRelease(version: "3.60.0", pin: try HostPluginPin(revision: sha), notes: "")
        var pending: PluginRelease? = release
        func check(_ pin: String?, version: String? = "3.60.0", enabled: Bool = true,
                   running: String = "3.59.0") -> HostPluginUpdateModel.State {
            let installed = HostInstalledPlugin(name: "loopdy", key: "loopdy", pinnedSHA: pin,
                                                configuredEnabled: enabled, version: version)
            return HostPluginUpdateModel.stateAfterReadback(installed, running: running, latest: release,
                                                            loaded: true, unconfirmed: &pending)
        }
        #expect(check(other) == .failed)
        #expect(check(sha, enabled: false) == .failed)
        #expect(check(sha, version: nil) == .failed)
        #expect(check(nil, running: "3.60.0") == .failed)
        #expect(check(sha, version: "3.59.0") == .failed)
        #expect(check(other, version: "3.59.0") == .updateAvailable)
        #expect(pending == release)
        #expect(check(sha) == .restartNeeded)
        #expect(pending == nil)
        // A separate local installation still uses the ordinary version check.
        #expect(check(nil) == .restartNeeded)
    }

    @Test func aVerifiedNewerReleaseCanResolveAnEarlierFailedUpdate() throws {
        let pin = try HostPluginPin(revision: String(repeating: "a", count: 40))
        let next = try HostPluginPin(revision: String(repeating: "b", count: 40))
        let release = PluginRelease(version: "3.60.0", pin: pin, notes: "")
        var pending: PluginRelease? = release
        func check(_ version: String, enabled: Bool) -> HostPluginUpdateModel.State {
            let latest = PluginRelease(version: version, pin: next, notes: "")
            let installed = HostInstalledPlugin(name: "loopdy", key: "loopdy", pinnedSHA: next.revision,
                                                configuredEnabled: enabled, version: version)
            return HostPluginUpdateModel.stateAfterReadback(installed, running: version, latest: latest,
                                                            loaded: true, unconfirmed: &pending)
        }
        #expect(check("3.60.0", enabled: true) == .failed)
        #expect(check("3.61.0", enabled: false) == .failed)
        #expect(pending == release)
        #expect(check("3.61.0", enabled: true) == .upToDate)
        #expect(pending == nil)
    }

    @Test func versionsDecideWhetherToUpdateOrRestart() {
        typealias Model = HostPluginUpdateModel
        #expect(Model.state(installed: "2.15.0", running: "2.15.0", latest: "2.16.1") == .updateAvailable)
        // Updated files, old code still running: restart to finish.
        #expect(Model.state(installed: "2.16.1", running: "2.15.0", latest: "2.16.1") == .restartNeeded)
        #expect(Model.state(installed: "2.16.1", running: "2.16.1", latest: "2.16.1") == .upToDate)
        // A newer host is never offered a downgrade.
        #expect(Model.state(installed: "2.17.0", running: "2.17.0", latest: "2.16.1") == .upToDate)
        // Unknown running version (older plugins without native context) doesn't block.
        #expect(Model.state(installed: "2.16.1", running: nil, latest: "2.16.1") == .upToDate)
        // On disk, but the dashboard hasn't loaded it (a first install): only a restart starts it.
        #expect(Model.state(installed: "2.16.1", running: nil, latest: "2.16.1", loaded: false) == .restartNeeded)
        #expect(Model.state(installed: "2.15.0", running: nil, latest: "2.16.1", loaded: false) == .updateAvailable)
        // Until GitHub names the newest release, nothing is offered.
        #expect(Model.state(installed: "1.0.0", running: "1.0.0", latest: nil) == .upToDate)
    }

    /// Plugin releases reach hosts without an app build, so the app pins none.
    @Test func theAppBuildPinsNoPluginVersion() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "BighelpNotificationPluginRevision") == nil)
        #expect(Bundle.main.object(forInfoDictionaryKey: "BighelpNotificationPluginVersion") == nil)
    }
}
