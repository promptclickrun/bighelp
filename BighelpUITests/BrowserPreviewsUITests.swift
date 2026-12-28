import XCTest

/// Browser previews on the demo computer (docs/BROWSER_PREVIEWS.md): pages saved under their answers, a running
/// turn's page, and nothing of either with Link previews off. Screenshots go in the result bundle.
final class BrowserPreviewsUITests: BighelpUITestCase {
    @MainActor
    func testSavedResultsStayWithTheirAnswersAndOpenTheirPages() {
        for appearance in ["light", "dark"] {
            let app = launch(["-test-browser-results"], appearance: appearance)
            XCTAssertTrue(element("browser-result.item.1", in: app).waitForExistence(timeout: 15))
            XCTAssertTrue(message("a longer walk", in: app).exists, "The answer's words stay")
            save("browser-results-items-\(appearance)", app)
            let page = element("browser-result.open", in: app)
            for _ in 0..<4 where !(page.exists && page.isHittable) { app.swipeDown() }
            XCTAssertTrue(page.waitForExistence(timeout: 5))
            XCTAssertTrue(message("Breakfast costs extra", in: app).exists)
            XCTAssertTrue(element("browser-result.picture", in: app).waitForExistence(timeout: 5))
            save("browser-results-page-\(appearance)", app)
            if appearance == "light" {
                page.tap()
                let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
                XCTAssertTrue(browser.wait(for: .runningForeground, timeout: 15), "A tap opens the page itself")
                browser.terminate()
            }
            app.terminate()
        }
    }

    @MainActor
    func testPreviewsOffShowNoPictureNotEvenOneTheDeviceHas() {
        var app = launch(["-test-browser-results"], appearance: "light")
        for _ in 0..<4 where !element("browser-result.picture", in: app).exists { app.swipeDown() }
        XCTAssertTrue(element("browser-result.picture", in: app).waitForExistence(timeout: 5), "Kept on the device now")
        app.terminate()
        app = launch(["-test-browser-results", "-test-browser-live"], appearance: "light", previews: false)
        XCTAssertTrue(element("browser-result.item.1", in: app).waitForExistence(timeout: 15), "The facts and links stay")
        for _ in 0..<4 { app.swipeDown() }
        XCTAssertTrue(element("browser-result.open", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("browser-result.picture", in: app).exists)
        XCTAssertFalse(element("browser-preview.live", in: app).exists)
        save("browser-previews-off", app)
    }

    @MainActor
    func testARunningTurnsPageIsOnlyWatched() {
        for appearance in ["light", "dark"] {
            let app = launch(["-test-browser-live"], appearance: appearance)
            let live = app.buttons["browser-preview.live"]
            XCTAssertTrue(live.waitForExistence(timeout: 15))
            XCTAssertTrue(live.label.contains("Live") && live.label.contains("hotels.example"), live.label)
            save("browser-live-\(appearance)", app)
            live.tap()
            XCTAssertTrue(app.buttons["browser-preview.done"].waitForExistence(timeout: 5))
            save("browser-live-open-\(appearance)", app)
            app.buttons["browser-preview.done"].tap()
            app.terminate()
        }
        let app = launch(["-test-browser-live", "-test-browser-private"], appearance: "light")
        let live = app.buttons["browser-preview.live"]
        XCTAssertTrue(live.waitForExistence(timeout: 15))
        XCTAssertTrue(live.label.contains("No picture of this page"), live.label)
        save("browser-live-private", app)
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func message(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
    }

    @MainActor
    private func launch(_ extra: [String], appearance: String, previews: Bool = true) -> XCUIApplication {
        let app = makeApp()
        app.launchArguments = ["-use-demo-fixtures", "-disable-demo-delays", "-start-chat", "-loopdy.demo.appearance", appearance,
                               "-bighelp.chat.link-previews", previews ? "YES" : "NO"] + extra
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
