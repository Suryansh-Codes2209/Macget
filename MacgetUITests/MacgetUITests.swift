//
//  MacgetUITests.swift
//  MacgetUITests
//
//  Created by Suryansh Chaudhary on 30/04/26.
//

import XCTest

final class MacgetUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        _ = launchDemo()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    /// Launches with sample data. Always launch this way: a UI test's app can't
    /// tell it is being tested, and demo mode is what keeps it off the user's
    /// real files (`AppSupport.isIsolated`).
    @MainActor
    private func launchDemo() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-MacgetDemoData", "YES", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        return app
    }

    @MainActor
    func testMainWindow_hasCommandBar_sidebarPages_andDownloadsPage() throws {
        let app = launchDemo()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.descendants(matching: .any)["commandBar"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.descendants(matching: .any)["sidebar"].exists)
        XCTAssertTrue(window.descendants(matching: .any)["downloadsPage"].exists)
        // Clicking a sidebar page switches the detail.
        window.descendants(matching: .any)["sidebar.finished"].click()
        XCTAssertTrue(window.descendants(matching: .any)["finishedPage"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testWindow_opensAtLeastAtMinimumSize() throws {
        let app = launchDemo()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(window.frame.width, 900)
        XCTAssertGreaterThanOrEqual(window.frame.height, 600)
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
