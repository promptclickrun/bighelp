import XCTest

@MainActor
final class FirstRunOnboardingUITests: BighelpUITestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    override func tearDown() async throws { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }

    func testWelcomeAppearanceConnectionAndBackNavigation() {
        let app = launchFresh()
        XCTAssertTrue(app.buttons["onboarding.get-started"].waitForExistence(timeout: 15))
        capture("Welcome portrait")
        app.buttons["onboarding.customize-appearance"].tap()
        let next = app.buttons["onboarding.appearance.continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        XCTAssertTrue(next.isHittable)
        capture("Appearance portrait")
        next.tap()
        // Asked once, before connecting to anything.
        let agree = app.buttons["onboarding.ai-consent.agree"]
        XCTAssertTrue(agree.waitForExistence(timeout: 5))
        capture("AI data agreement")
        agree.tap()
        XCTAssertTrue(hermesHostAddress(in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["onboarding.back"].isHittable)
        app.textFields["host-setup.address"].tap()
        app.textFields["host-setup.address"].typeText("localhost")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(app.textFields["host-setup.address"].frame.maxY,
                                 app.keyboards.firstMatch.frame.minY)
        capture("Connection with keyboard")
        app.buttons["onboarding.back"].tap()
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        XCTAssertFalse(agree.waitForExistence(timeout: 2), "Agreed once: never asked again.")
        XCTAssertTrue(hermesHostAddress(in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["host-setup.address"].value as? String, "localhost")
    }

    func testFirstRunCanSwitchFromOpenClawToHermesBeforeConnecting() {
        let app = launchFresh()
        let start = app.buttons["onboarding.get-started"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        start.tap()
        agreeToAIDataIfAsked(app)
        verifySoftwareSelection(in: app)
    }

    func testAddComputerCanSwitchFromOpenClawToHermesBeforeConnecting() {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays"]
        app.launch()
        openSettings(in: app)
        settingsRow("settings.add-computer", in: app).tap()
        verifySoftwareSelection(in: app)
    }

    private func verifySoftwareSelection(in app: XCUIApplication) {
        let openClaw = app.buttons["host-setup.openclaw"]
        let hermes = app.buttons["host-setup.hermes"]
        let address = app.textFields["host-setup.address"]
        XCTAssertTrue(openClaw.waitForExistence(timeout: 10))
        XCTAssertTrue(hermes.exists)
        XCTAssertFalse(address.exists)
        openClaw.tap()
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        let detail = app.staticTexts["host-setup.detail"]
        XCTAssertTrue(detail.label.contains("OpenClaw"))
        let change = app.buttons["host-setup.change-software"]
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["host-setup.back"].exists)
        change.tap()
        XCTAssertTrue(hermes.waitForExistence(timeout: 5))
        XCTAssertTrue(address.waitForNonExistence(timeout: 5))
        hermes.tap()
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("Hermes"))
        XCTAssertTrue(change.exists)
        XCTAssertFalse(app.buttons["host-setup.back"].exists)
    }

    func testLandscapeFlowKeepsContinueAndHostControlsReachable() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launchFresh()
        let start = app.buttons["onboarding.get-started"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        XCTAssertTrue(start.isHittable)
        capture("Welcome landscape")
        let customize = app.buttons["onboarding.customize-appearance"]
        XCTAssertTrue(customize.isHittable)
        customize.tap()
        let next = app.buttons["onboarding.appearance.continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        XCTAssertTrue(next.isHittable)
        capture("Appearance landscape")
        next.tap()
        agreeToAIDataIfAsked(app)
        XCTAssertTrue(hermesHostAddress(in: app).waitForExistence(timeout: 5))
        capture("Connection landscape")
    }

    func testThemeAndAppearancePersistAcrossRelaunch() {
        let app = launchFresh()
        XCTAssertTrue(app.buttons["onboarding.get-started"].waitForExistence(timeout: 15))
        app.buttons["onboarding.customize-appearance"].tap()
        let dark = app.segmentedControls["settings.appearance"].buttons["Dark"]
        XCTAssertTrue(dark.waitForExistence(timeout: 5))
        dark.tap()
        // The same bubble colors as Settings › Appearance.
        let ocean = app.buttons["appearance.bubble.ocean"]
        for _ in 0..<4 where !ocean.isHittable { app.swipeUp() }
        ocean.tap()
        XCTAssertTrue(ocean.isSelected)
        capture("Chosen bubble color in dark appearance")
        relaunch(app)
        XCTAssertTrue(app.buttons["onboarding.appearance.continue"].waitForExistence(timeout: 15))
        let restored = app.buttons["appearance.bubble.ocean"]
        for _ in 0..<4 where !restored.isHittable { app.swipeUp() }
        XCTAssertTrue(restored.isSelected)
        XCTAssertTrue(app.segmentedControls["settings.appearance"].buttons["Dark"].isSelected)
    }

    /// The agreement to share data with AI providers is asked the very first time only:
    /// a relaunch and another Get Started don't ask again.
    func testAIDataAgreementIsAskedOnlyTheFirstTime() {
        let app = launchFresh()
        let start = app.buttons["onboarding.get-started"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        start.tap()
        let agree = app.buttons["onboarding.ai-consent.agree"]
        XCTAssertTrue(agree.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["onboarding.ai-consent.privacy"].exists, "It links the privacy policy.")
        agree.tap()
        XCTAssertTrue(hermesHostAddress(in: app).waitForExistence(timeout: 5))
        relaunch(app)
        let back = app.buttons["onboarding.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 15))
        back.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertFalse(agree.waitForExistence(timeout: 2), "Never asked again.")
        XCTAssertTrue(hermesHostAddress(in: app).waitForExistence(timeout: 5))
    }

    func testConfiguredWorkspaceSkipsFirstRun() {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays"]
        app.launch()
        XCTAssertTrue(app.buttons["home.new-chat"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["onboarding.get-started"].exists)
    }

    /// After Connect: the plugin and notifications can be skipped, "How do you want to start?" can't,
    /// and the home opens on the place chosen.
    func testOptionalStepsSkipAndTheChosenHomeOpens() {
        let app = launchAfterConnect(at: 3)
        XCTAssertTrue(app.buttons["onboarding.plugin.install"].waitForExistence(timeout: 15))
        let skip = app.buttons["onboarding.skip"]
        XCTAssertTrue(skip.isHittable, "The plugin is optional.")
        capture("Plugin")
        skip.tap()

        XCTAssertTrue(app.staticTexts["onboarding.mode.later"].waitForExistence(timeout: 5))
        XCTAssertFalse(skip.exists, "How to start can't be skipped.")
        XCTAssertTrue(app.buttons["onboarding.mode.chats"].exists)
        capture("How do you want to start")
        // The run's own landing is Chats (the base class pins it): Bots must come from the answer.
        let bots = app.buttons["onboarding.mode.bots"]
        XCTAssertTrue(bots.waitForExistence(timeout: 5))
        bots.tap()
        app.buttons["onboarding.mode.continue"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["simple-bots.home"].firstMatch.waitForExistence(timeout: 10),
                      "The home opens on Bots.")
    }

    func testNotificationsCanBeSkipped() {
        let app = launchAfterConnect(at: 4)
        XCTAssertTrue(app.buttons["onboarding.notifications.enable"].waitForExistence(timeout: 15))
        capture("Notifications")
        app.buttons["onboarding.skip"].tap()
        XCTAssertTrue(app.staticTexts["onboarding.mode.later"].waitForExistence(timeout: 5))
    }

    private func launchAfterConnect(at step: Int) -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays", "-force-signed-out-onboarding",
                               "-bighelp.onboarding.after-connect", "YES",
                               "-loopdy.onboarding.first-run-v1.step", "\(step)"]
        app.launch()
        return app
    }

    /// A first launch: nobody has agreed to share data yet, whatever an earlier run on this
    /// simulator left saved.
    private func launchFresh() -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays", "-test-no-configured-hosts",
                               "-force-signed-out-onboarding", Self.forgetsAgreement]
        app.launch()
        return app
    }

    private static let forgetsAgreement = "-test-forget-ai-data-agreement"

    /// Closes the app and opens it again, keeping what the first launch saved.
    private func relaunch(_ app: XCUIApplication) {
        app.terminate()
        app.launchArguments.removeAll { $0 == Self.forgetsAgreement }
        app.launch()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
