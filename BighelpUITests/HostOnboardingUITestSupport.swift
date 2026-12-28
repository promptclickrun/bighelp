import XCTest

/// Real onboarding against an open (no sign-in) isolated host from
/// Scripts/HostSignInMatrixProbe.py, for tests that run without demo fixtures.
extension BighelpUITestCase {
    /// The very first setup asks once to share data with AI providers; agrees when it does.
    @MainActor func agreeToAIDataIfAsked(_ app: XCUIApplication) {
        let agree = app.buttons["onboarding.ai-consent.agree"]
        guard agree.waitForExistence(timeout: 3) else { return }
        agree.tap()
        // The sheet closes with an animation. A tap on a field under it before it's gone gives no
        // keyboard focus, and the typing that follows fails.
        _ = agree.waitForNonExistence(timeout: 5)
    }

    /// Setup may resume with a saved software choice. Wait for either form
    /// before deciding whether this host still needs the Hermes button.
    @MainActor func hermesHostAddress(in app: XCUIApplication) -> XCUIElement {
        let agreement = app.buttons["onboarding.ai-consent.agree"]
        if agreement.exists { XCTAssertTrue(agreement.waitForNonExistence(timeout: 5)) }
        let address = app.textFields["host-setup.address"]
        let form = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["host-setup.hermes", "host-setup.address"])).firstMatch
        if form.waitForExistence(timeout: 15), !address.exists {
            let hermes = app.buttons["host-setup.hermes"]
            if hermes.exists { hermes.tap() }
        }
        return address
    }

    /// Some host probes launch directly in setup. Others show the welcome
    /// first or resume it with the AI agreement over the connection form.
    @MainActor func startHostSetupIfNeeded(_ app: XCUIApplication) {
        let step = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["onboarding.get-started", "onboarding.ai-consent.agree",
                                        "host-setup.hermes", "host-setup.address"])).firstMatch
        XCTAssertTrue(step.waitForExistence(timeout: 20))
        let start = app.buttons["onboarding.get-started"]
        if start.exists && start.isHittable { start.tap() }
        agreeToAIDataIfAsked(app)
    }

    @MainActor func onboardOpenHost(_ app: XCUIApplication, address: String) throws {
        startHostSetupIfNeeded(app)
        let field = hermesHostAddress(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(address)
        // During onboarding the button reports the screen's identifier.
        let connect = app.buttons.matching(NSPredicate(
            format: "identifier IN %@ AND label IN %@",
            ["host-setup.connect-host", "host-setup.screen"], ["Continue", "Connect"])).firstMatch
        // An open host needs no sign-in: one Continue connects, over plain HTTP on a private address.
        for _ in 0..<5 where !(connect.exists && connect.isHittable) { app.swipeUp() }
        connect.tap()
        XCTAssertTrue(continueAfterConnecting(app), "Connected")
    }

    /// A second computer, after `onboardOpenHost`: Settings › Your computers › Add a computer, the
    /// address, Continue, then Done. The app is launched again first, so setup's own screens are gone.
    /// The computer added last is the one in use.
    @MainActor func addAnotherOpenHost(_ app: XCUIApplication, address: String) throws {
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.new-chat"].firstMatch.waitForExistence(timeout: 30), "The home shows")
        sleep(3)
        openSettings(in: app)
        settingsRow("settings.add-computer", in: app).tap()
        let field = hermesHostAddress(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 15), "Add a computer asks for its address")
        field.tap()
        field.typeText(address)
        let connect = app.buttons.matching(NSPredicate(
            format: "identifier IN %@ AND label IN %@",
            ["host-setup.connect-host", "host-setup.screen"], ["Continue", "Connect"])).firstMatch
        for _ in 0..<5 where !(connect.exists && connect.isHittable) { app.swipeUp() }
        connect.tap()
        // Connected: the step has its own button to go on.
        let next = app.buttons["host-setup.continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 45), "Connected to \(address)")
        next.tap()
        // Setup finishes over Settings; Done shows the home.
        closeSettings(in: app)
        XCTAssertTrue(app.buttons["home.new-chat"].firstMatch.waitForExistence(timeout: 30), "Back on the home")
    }

    /// Connected: the step says so, and its button goes on through the plugin and home steps. The
    /// button reads Continue in first setup, like Connect's, so the step's own line tells them apart.
    @MainActor @discardableResult
    func continueAfterConnecting(_ app: XCUIApplication, timeout: TimeInterval = 45) -> Bool {
        guard app.staticTexts["Your bots are ready to chat."].waitForExistence(timeout: timeout) else { return false }
        let next = app.buttons.matching(NSPredicate(
            format: "identifier IN %@ AND (label IN %@ OR label BEGINSWITH %@)",
            ["host-setup.continue", "host-setup.screen"], ["Start chatting", "Continue"], "Let")).firstMatch
        guard next.waitForExistence(timeout: 10) else { return false }
        next.tap()
        finishFirstSetup(app)
        return true
    }

    /// After Connect: skips the optional plugin (and notifications) and answers "How do you want to
    /// start?" with Chats, the list these tests expect.
    /// BIGHELP_FIRST_SETUP_EVIDENCE (TEST_RUNNER_…) saves the plugin step as the host shows it.
    @MainActor func finishFirstSetup(_ app: XCUIApplication) {
        let skip = app.buttons["onboarding.skip"]
        if skip.waitForExistence(timeout: 15) {
            if let folder = ProcessInfo.processInfo.environment["BIGHELP_FIRST_SETUP_EVIDENCE"] {
                // The step checks the computer for the plugin first.
                sleep(6)
                try? XCUIScreen.main.screenshot().pngRepresentation
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("first-setup-plugin.png"))
            }
            skip.tap()
        }
        if app.buttons["onboarding.notifications.enable"].waitForExistence(timeout: 2) { skip.tap() }
        let chats = app.buttons["onboarding.mode.chats"]
        guard chats.waitForExistence(timeout: 10) else { return }
        chats.tap()
        let next = app.buttons["onboarding.mode.continue"]
        if next.waitForExistence(timeout: 5) { next.tap() }
    }
}
