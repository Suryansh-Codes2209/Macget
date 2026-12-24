import Foundation
import Observation

/// Drives the username/password sheet shown when a server or proxy wants one.
/// `AppEnvironment` wires `onSubmit` to store the credential and resume.
@MainActor
@Observable
final class AuthPromptModel {
    struct Request: Equatable {
        /// Everything that waits for this password.
        var downloadIDs: [UUID]
        let signIn: SignIn
        let suggestedUser: String

        var host: String {
            switch signIn {
            case .server(let host): host
            case .proxy(let host, let port): "\(host):\(port)"
            }
        }

        var title: String {
            switch signIn {
            case .server: "Sign in"
            case .proxy: "Sign in to your proxy"
            }
        }
    }

    var request: Request?
    var isPresented: Bool { request != nil }

    /// Called with the entered credentials and whether to persist them.
    var onSubmit: ((_ request: Request, _ user: String, _ password: String, _ remember: Bool) -> Void)?

    func present(downloadID: UUID, signIn: SignIn, suggestedUser: String) {
        // One prompt at a time. Downloads that wait for the same password join
        // it (a proxy stops them all at once); others are ignored.
        if let open = request {
            if open.signIn == signIn, !open.downloadIDs.contains(downloadID) { request?.downloadIDs.append(downloadID) }
            return
        }
        request = Request(downloadIDs: [downloadID], signIn: signIn, suggestedUser: suggestedUser)
    }

    func submit(user: String, password: String, remember: Bool) {
        if let request { onSubmit?(request, user, password, remember) }
        reset()
    }

    func cancel() { reset() }

    private func reset() {
        request = nil
        onSubmit = nil
    }
}
