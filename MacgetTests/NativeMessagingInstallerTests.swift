import XCTest
@testable import Macget

/// `NativeMessagingInstaller` against a temp stand-in for
/// `~/Library/Application Support`.
final class NativeMessagingInstallerTests: XCTestCase {

    private var appSupport: URL!
    private var hostPath: String!

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NMInstallerTests-\(UUID().uuidString)", isDirectory: true)
        appSupport = root.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let host = root.appendingPathComponent("MacgetCaptureHost")
        try Data("#!/bin/sh\n".utf8).write(to: host)
        hostPath = host.path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: appSupport.deletingLastPathComponent())
    }

    private func installBrowsers(_ folders: [String]) throws {
        for folder in folders {
            try FileManager.default.createDirectory(at: appSupport.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
        }
    }

    private func manifestURL(_ folder: String) -> URL {
        appSupport.appendingPathComponent(folder)
            .appendingPathComponent("NativeMessagingHosts/com.suryansh.macget.json")
    }

    private func manifest(_ folder: String) throws -> [String: Any] {
        let data = try Data(contentsOf: manifestURL(folder))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func test_writesManifest_forEveryInstalledChromiumBrowser() throws {
        let browsers = ["Arc/User Data", "Vivaldi", "BraveSoftware/Brave-Browser-Beta", "Google/Chrome"]
        try installBrowsers(browsers)
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath)
        for browser in browsers {
            XCTAssertEqual(try manifest(browser)["path"] as? String, hostPath, browser)
        }
    }

    func test_skipsBrowsersThatAreNotInstalled() throws {
        try installBrowsers(["Vivaldi"])
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath)
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: appSupport.appendingPathComponent("Google").path))
        XCTAssertFalse(fm.fileExists(atPath: appSupport.appendingPathComponent("Microsoft Edge").path))
        XCTAssertFalse(fm.fileExists(atPath: appSupport.appendingPathComponent("Mozilla").path))
        XCTAssertTrue(fm.fileExists(atPath: manifestURL("Vivaldi").path))
    }

    func test_writesFirefoxManifest_whenFirefoxIsInstalled() throws {
        try installBrowsers(["Mozilla"])
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath)
        XCTAssertEqual(try manifest("Mozilla")["allowed_extensions"] as? [String], ["macget@suryansh"])
    }

    func test_uninstall_removesEveryManifestItWrote() throws {
        let browsers = ["Arc/User Data", "Microsoft Edge Beta", "com.operasoftware.Opera", "Mozilla"]
        try installBrowsers(browsers)
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath)
        NativeMessagingInstaller.uninstall(appSupport: appSupport)
        for browser in browsers {
            XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(browser).path), browser)
            // The browser's own folder is left alone.
            XCTAssertTrue(FileManager.default.fileExists(atPath: appSupport.appendingPathComponent(browser).path))
        }
    }

    func test_chromiumManifest_allowsBothExtensionIDs() throws {
        try installBrowsers(["Google/Chrome"])
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath)
        let origins = try XCTUnwrap(try manifest("Google/Chrome")["allowed_origins"] as? [String])
        XCTAssertEqual(Set(origins), [
            "chrome-extension://knccbiljmilfmhfellkfbdmilpbdkgni/",
            "chrome-extension://ldmhmgglgemkoogpokfcgplbpfokcejl/",
        ])
    }

    func test_missingHostBinary_writesNothing() throws {
        try installBrowsers(["Google/Chrome"])
        NativeMessagingInstaller.install(appSupport: appSupport, hostPath: hostPath + "-missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("Google/Chrome").path))
    }
}
