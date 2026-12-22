//
//  MacgetUITestsLaunchTests.swift
//  MacgetUITests
//
//  Created by Suryansh Chaudhary on 30/04/26.
//

import XCTest

final class MacgetUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        // Sample data, so the user's real files are never touched.
        app.launchArguments += ["-MacgetDemoData", "YES", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()

        // Insert steps here to perform after app launch but before taking a screenshot,
        // such as logging into a test account or navigating somewhere in the app
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
