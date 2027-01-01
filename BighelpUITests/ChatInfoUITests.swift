import XCTest

/// Settings › Chat › Chat title puts the chat's title under the agent's name only when it's on.
final class ChatInfoUITests: BighelpUITestCase {
    @MainActor
    func testSpeakInDemoChatRequiresExplicitSystemVoice() {
        let app = launchHomeChat()
        let speaker = app.buttons["chat.speak.reply"].firstMatch
        XCTAssertTrue(speaker.waitForExistence(timeout: 10))
        speaker.tap()
        let alert = app.alerts["Nothing was read aloud"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["Retry"].exists)
        XCTAssertTrue(alert.buttons["Use system voice once"].exists)
        alert.buttons["Dismiss"].tap()
        XCTAssertEqual(speaker.label, "Read the newest reply")
    }

    @MainActor
    func testSessionTitleShowsOnlyWhenTurnedOn() {
        let off = launchHomeChat()
        XCTAssertFalse(off.descendants(matching: .any)["chat.identity.session-title"].firstMatch.waitForExistence(timeout: 3),
                       "Off by default")
        off.terminate()
        let on = launchHomeChat(extra: ["-bighelp.chat.shows-session-title", "YES"])
        XCTAssertTrue(on.descendants(matching: .any)["chat.identity.session-title"].firstMatch.waitForExistence(timeout: 8),
                      "The chat's title under the agent's name")
    }

    @MainActor
    private func launchHomeChat(extra: [String] = []) -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays", "-start-chat"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["chat.identity"].waitForExistence(timeout: 20), "A one-on-one chat")
        return app
    }
}
