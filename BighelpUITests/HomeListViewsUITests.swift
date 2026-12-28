import XCTest

/// The Bots and Chats views' View options (#1143) on demo data: equal compact rows, chats under their bot,
/// projects, the filters, and picks that survive a relaunch. Screenshots go in the result bundle.
final class HomeListViewsUITests: BighelpUITestCase {
    @MainActor
    func testBotsListHoldsThePrimaryBotAndOpensToItsChats() {
        for appearance in ["light", "dark"] {
            var app = launch(landing: "bots", appearance: appearance)
            XCTAssertTrue(app.primaryBot.waitForExistence(timeout: 15), "The faces are the first launch's view")
            pick("Bots only", in: app, menu: "simple-bots.view-options")
            let travel = app.buttons["simple-bots.bot.travel"]
            XCTAssertTrue(travel.waitForExistence(timeout: 5))
            XCTAssertFalse(app.primaryBot.exists, "No bot stands apart")
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "simple-bots.bot."))
            let widths = Set((0..<min(rows.count, 5)).map { Int(rows.element(boundBy: $0).frame.width) })
            XCTAssertEqual(widths.count, 1, "Every row is the same size")
            XCTAssertFalse(app.buttons["simple-bots.chats.travel"].exists)
            save("bots-only-\(appearance)", app)

            pick("Bots and chats", in: app, menu: "simple-bots.view-options")
            let open = app.buttons["simple-bots.chats.travel"]
            XCTAssertTrue(open.waitForExistence(timeout: 5))
            if (open.value as? String)?.hasPrefix("Collapsed") == true { open.tap() }
            let chat = app.buttons["simple-bots.chat.here/demo-travel"]
            XCTAssertTrue(chat.waitForExistence(timeout: 5), "The bot's own chats are under it")
            save("bots-and-chats-\(appearance)", app)

            // The view, and the bot that's open, are there after a relaunch.
            app.terminate()
            app = launch(landing: "bots", appearance: appearance)
            XCTAssertTrue(app.buttons["simple-bots.chat.here/demo-travel"].waitForExistence(timeout: 15))
            app.buttons["simple-bots.chat.here/demo-travel"].tap()
            XCTAssertTrue(app.buttons["chat.identity"].waitForExistence(timeout: 10), "A chat opens from its bot")
            app.buttons["chat.back"].tap()
            app.buttons["simple-bots.chats.travel"].tap()
            pick("Faces on top", in: app, menu: "simple-bots.view-options")
            XCTAssertTrue(app.primaryBot.waitForExistence(timeout: 5))
        }
    }

    @MainActor
    func testRunFiltersAddScheduledRunsAndKanbanWorkers() {
        let app = launch(landing: "chats", appearance: "light")
        let run = app.buttons["chats.row.here/demo-scheduled-run"], worker = app.buttons["chats.row.here/demo-kanban-worker"]
        XCTAssertTrue(app.buttons["chats.view-options"].waitForExistence(timeout: 15))
        XCTAssertFalse(run.exists || worker.exists)
        let search = app.descendants(matching: .any)["chats.search"].firstMatch
        search.tap()
        search.typeText("Compare rail")
        pick("Kanban workers", in: app, menu: "chats.view-options")
        XCTAssertTrue(worker.waitForExistence(timeout: 5))
        save("chats-kanban", app)
        pick("Kanban workers", in: app, menu: "chats.view-options")
        XCTAssertTrue(worker.waitForNonExistence(timeout: 5))
        pick("Scheduled runs", in: app, menu: "chats.view-options")
        search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + "Morning fare")
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        pick("Scheduled runs", in: app, menu: "chats.view-options")
        XCTAssertTrue(run.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testChatsByProjectCloseAndStayClosed() {
        var app = launch(landing: "chats", appearance: "dark")
        XCTAssertTrue(app.buttons["chats.view-options"].waitForExistence(timeout: 15))
        pick("By project", in: app, menu: "chats.view-options")
        let project = app.buttons["chats.section.project.demo-travel"]
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        save("chats-by-project", app)
        let chat = app.buttons["chats.row.here/demo-travel"]
        project.tap()
        XCTAssertEqual(project.value as? String, "Collapsed")
        app.terminate()
        app = launch(landing: "chats", appearance: "dark")
        XCTAssertTrue(app.buttons["chats.section.project.demo-travel"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons["chats.section.project.demo-travel"].value as? String, "Collapsed")
        XCTAssertFalse(chat.exists)
        app.buttons["chats.section.project.demo-travel"].tap()
        pick("By date", in: app, menu: "chats.view-options")
    }

    @MainActor
    private func pick(_ title: String, in app: XCUIApplication, menu: String) {
        app.buttons[menu].tap()
        let item = app.buttons[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is in the menu")
        item.tap()
        _ = item.waitForNonExistence(timeout: 5)
    }

    @MainActor
    private func launch(landing: String, appearance: String) -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays", "-preview-ui-v3",
                               "-loopdy.home.landing", landing, "-loopdy.demo.appearance", appearance]
        app.launch()
        return app
    }

    @MainActor
    private func save(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
