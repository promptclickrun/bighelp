import XCTest

/// A tapped scheduled task alert opens the full result of that specific run, with a direct link to
/// the task definition ("View task"), and shows a clear unavailable state when the run or task is
/// gone (#1111). Demo data, with the tap handed over by `-test-scheduled-alert-tap`.
@MainActor
final class ScheduledAlertTapUITests: BighelpUITestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testScheduledAlertOpensSpecificRunResultAndLinksToTask() {
        opensSpecificRun(appearance: "light")
    }

    func testScheduledAlertOpensSpecificRunResultInDarkMode() {
        opensSpecificRun(appearance: "dark")
    }

    func testOlderScheduledAlertOpensThatOlderRunNotLatest() {
        let app = launch(tap: "older-run", appearance: "light")
        let screen = app.descendants(matching: .any)["scheduled-task.run-result.cron_task-finance-brief_1744790400"].firstMatch
        XCTAssertTrue(screen.waitForExistence(timeout: 15), "The older run's result screen opens")
        let output = app.descendants(matching: .any)["scheduled-task.run-result.output"].firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 10), "The older run's output renders")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Apr 16")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Apr 17")).firstMatch.exists)
        capture("Scheduled alert opens older run light")
    }

    func testPrunedRunShowsUnavailableStateWithTaskLink() {
        let app = launch(tap: "missing-run", appearance: "light")
        let unavailable = app.descendants(matching: .any)["scheduled-task.run-result.unavailable"].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 15), "Unavailable state shows when run was pruned")
        let preview = app.descendants(matching: .any)["scheduled-task.run-result.fallback-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "Verified notification summary stays visible")
        let viewTask = app.buttons["scheduled-task.run-result.toolbar.view-task"].firstMatch
        XCTAssertTrue(viewTask.waitForExistence(timeout: 5), "View task button stays reachable")
        capture("Scheduled alert missing run fallback light")
    }

    func testRemovedTaskAlertShowsUnavailableStateAndOpensScheduledTasks() {
        let app = launch(tap: "gone", appearance: "dark")
        let unavailable = app.descendants(matching: .any)["scheduled-task.run-result.unavailable"].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 15), "Unavailable state opens for removed task")
        XCTAssertFalse(app.alerts["Unable to open"].exists, "No dead end")
        XCTAssertFalse(app.staticTexts["This conversation is no longer on your computer."].exists)
        let allTasksButton = app.buttons["scheduled-task.run-result.view-all-tasks"].firstMatch
        XCTAssertTrue(allTasksButton.waitForExistence(timeout: 5), "Fallback links to Scheduled tasks")
        capture("Scheduled alert with a removed job dark")
    }

    private func opensSpecificRun(appearance: String) {
        let app = launch(tap: "run", appearance: appearance)
        let screen = app.descendants(matching: .any)["scheduled-task.run-result.cron_task-finance-brief_1744876800"].firstMatch
        XCTAssertTrue(screen.waitForExistence(timeout: 15), "The specific run's result opens")
        let output = app.descendants(matching: .any)["scheduled-task.run-result.output"].firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 10), "The full run result renders")
        XCTAssertFalse(app.alerts["Unable to open"].exists, "No dead end")
        capture("Scheduled alert opens specific run \(appearance)")

        let viewTask = app.buttons["scheduled-task.run-result.toolbar.view-task"].firstMatch
        XCTAssertTrue(viewTask.waitForExistence(timeout: 5), "View task action is shown")
        viewTask.tap()
        let taskDetail = app.descendants(matching: .any)["scheduled-task.detail.7:finance:task-finance-brief"].firstMatch
        XCTAssertTrue(taskDetail.waitForExistence(timeout: 15), "View task navigates to task definition")
    }

    private func launch(tap: String, appearance: String) -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays",
                               "-test-scheduled-alert-tap", tap, "-loopdy.demo.appearance", appearance]
        app.launch()
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
