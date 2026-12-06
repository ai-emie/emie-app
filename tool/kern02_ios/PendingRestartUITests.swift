import XCTest

/// A real app lifecycle on an owned simulator against the local synthetic server.
/// The test holds the displayed action ID only for comparison; it never writes
/// that ID into the app's storage or reinstalls the app between launches.
final class PendingRestartUITests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "ai.emiso.emie")

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func field(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func labelContaining(_ value: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    private func marker(_ name: String, action: String? = nil) {
        let epochMilliseconds = Int(Date().timeIntervalSince1970 * 1000)
        let actionField = action.map { " action=\($0)" } ?? ""
        print("\(name) epoch_ms=\(epochMilliseconds)\(actionField)")
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 30) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: timeout), .completed)
    }

    private func openChat() {
        let tab = app.staticTexts["Chat"]
        XCTAssertTrue(tab.waitForExistence(timeout: 30))
        tab.tap()
    }

    private func displayedAction() -> String {
        let pending = app.buttons["Offene Anfragen"]
        waitEnabled(pending)
        pending.tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Anfrage: ")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let prefix = "Anfrage: "
        let label = row.label
        guard let prefixRange = label.range(of: prefix),
              let idRange = label[prefixRange.upperBound...].range(
                of: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}",
                options: .regularExpression) else {
            XCTFail("Pending dialog did not expose a valid action ID")
            return ""
        }
        let action = String(label[idRange])
        XCTAssertNotNil(UUID(uuidString: action))
        app.buttons["Schließen"].tap()
        return action
    }

    func testNativePendingSurvivesProcessRestart() {
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()

        let email = field("E-Mail")
        XCTAssertTrue(email.waitForExistence(timeout: 30))
        email.tap()
        email.typeText("kern02@example.invalid")
        let password = field("Passwort")
        XCTAssertTrue(password.waitForExistence(timeout: 10))
        password.tap()
        password.typeText("Kern02SyntheticOnly!")
        if app.keyboards.buttons["Done"].exists { app.keyboards.buttons["Done"].tap() }
        let login = app.buttons["Einloggen"]
        if !login.isHittable { app.swipeUp() }
        waitEnabled(login)
        login.tap()
        openChat()

        let inputView = app.textViews.firstMatch
        let input = inputView.waitForExistence(timeout: 10) ? inputView : app.textFields.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 20))
        input.tap()
        input.typeText("Synthetische KERN-02-Anfrage")
        let send = app.buttons["Nachricht senden"]
        waitEnabled(send)
        send.tap()

        let uncertain = labelContaining("Ausgang nicht bestätigt")
        XCTAssertTrue(uncertain.waitForExistence(timeout: 45))
        completePendingRestart()
    }

    private func completePendingRestart() {
        waitEnabled(app.buttons["Antwortstatus prüfen"])
        let original = displayedAction()
        marker("KERN02_UI_PENDING_BEFORE_STOP", action: original)

        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        marker("KERN02_UI_APP_TERMINATED")

        // Launch the same installed bundle again; there is no uninstall or
        // fixture restoration between these two application processes.
        app.launch()
        openChat()
        let restored = displayedAction()
        XCTAssertEqual(restored, original)
        marker("KERN02_UI_PENDING_AFTER_RESTART", action: restored)

        let check = app.buttons["Antwortstatus prüfen"]
        waitEnabled(check)
        marker("KERN02_UI_BEFORE_STATUS_TAP", action: original)
        check.tap()
        waitEnabled(check)
        XCTAssertEqual(displayedAction(), original)
        marker("KERN02_UI_EXPLICIT_STATUS_REQUEST", action: original)
    }
}
