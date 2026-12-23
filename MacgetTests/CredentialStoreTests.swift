import XCTest
@testable import Macget

final class CredentialStoreTests: XCTestCase {

    // Uses the in-memory session cache (no Keychain entitlement needed in tests).
    func test_sessionCredentialRoundTrips() {
        let host = "test-\(UUID().uuidString).example.com"
        XCTAssertNil(CredentialStore.shared.credential(forHost: host))

        CredentialStore.shared.saveSession(host: host, user: "alice", password: "s3cret")

        let cred = CredentialStore.shared.credential(forHost: host)
        XCTAssertEqual(cred?.user, "alice")
        XCTAssertEqual(cred?.password, "s3cret")
        XCTAssertEqual(CredentialStore.shared.username(forHost: host), "alice")
    }

    func test_emptyHostIsIgnored() {
        CredentialStore.shared.saveSession(host: "", user: "x", password: "y")
        XCTAssertNil(CredentialStore.shared.credential(forHost: ""))
    }

    /// The previous engine answered a proxy with the server's password.
    func test_aProxyAndAServerNeverGetEachOthersPassword() {
        let host = "test-\(UUID().uuidString).example.com"
        CredentialStore.shared.saveSession(host: SignIn.proxy(host: host, port: 8080).key, user: "p", password: "proxy")
        XCTAssertNil(CredentialStore.shared.credential(for: .server(host: host)))
        XCTAssertNil(CredentialStore.shared.credential(for: .proxy(host: host, port: 8081)))

        let server = URLCredential(user: "s", password: "server", persistence: .none)
        func answer(_ space: URLProtectionSpace) -> URLCredential? {
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                       failureResponse: nil, error: nil, sender: NoSender())
            return CredentialStore.shared.answer(to: challenge, server: server)
        }
        func proxy(_ port: Int) -> URLProtectionSpace {
            URLProtectionSpace(proxyHost: host, port: port, type: NSURLProtectionSpaceHTTPProxy, realm: "r",
                               authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        }
        XCTAssertEqual(answer(proxy(8080))?.password, "proxy")
        XCTAssertNil(answer(proxy(8081)))
        XCTAssertEqual(answer(URLProtectionSpace(host: host, port: 8080, protocol: "http", realm: "r",
                                                 authenticationMethod: NSURLAuthenticationMethodHTTPBasic))?.password, "server")
    }

    private final class NoSender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }
}

@MainActor
final class AuthPromptModelTests: XCTestCase {
    func test_downloadsWaitingForTheSamePasswordShareOnePrompt() {
        let model = AuthPromptModel()
        let (a, b, c) = (UUID(), UUID(), UUID())
        let proxy = SignIn.proxy(host: "p", port: 1)
        var submitted: [AuthPromptModel.Request] = []
        model.onSubmit = { request, _, _, _ in submitted.append(request) }
        model.present(downloadID: a, signIn: proxy, suggestedUser: "me")
        model.present(downloadID: b, signIn: proxy, suggestedUser: "me")
        model.present(downloadID: b, signIn: proxy, suggestedUser: "me")
        model.present(downloadID: c, signIn: .server(host: "p"), suggestedUser: "")
        XCTAssertEqual(model.request?.host, "p:1")
        XCTAssertEqual(model.request?.title, "Sign in to your proxy")
        model.submit(user: "me", password: "x", remember: false)
        XCTAssertEqual(submitted, [.init(downloadIDs: [a, b], signIn: proxy, suggestedUser: "me")])
        XCTAssertFalse(model.isPresented)
    }
}

final class AuthErrorClassificationTests: XCTestCase {

    func test_authRequiredErrorsAreRecognized() {
        XCTAssertTrue(DownloadCoordinator.isAuthRequired(ChunkError.authRequired(code: 401)))
        XCTAssertTrue(DownloadCoordinator.isAuthRequired(ChunkError.authRequired(code: 407)))
        XCTAssertTrue(DownloadCoordinator.isAuthRequired(RangeProbeError.authRequired(401)))
    }

    func test_otherErrorsAreNotAuth() {
        XCTAssertFalse(DownloadCoordinator.isAuthRequired(ChunkError.unexpectedStatus(404)))
        XCTAssertFalse(DownloadCoordinator.isAuthRequired(RangeProbeError.httpStatus(500)))
        XCTAssertFalse(DownloadCoordinator.isAuthRequired(CoordinatorError.stalled))
    }

    func test_authRequiredIsPermanent() {
        XCTAssertTrue(DownloadCoordinator.isPermanentChunkError(ChunkError.authRequired(code: 401)))
    }
}
