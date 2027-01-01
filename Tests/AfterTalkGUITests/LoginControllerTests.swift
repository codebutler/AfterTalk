// LoginControllerTests.swift
// AfterTalkGUITests

import AFPProtocol
import Foundation
import Testing
@testable import AfterTalkGUI

/// A server that never answers, or refuses the connection.
private actor FakeTransport: AFPTransport {
    enum Behavior { case refuse, hang }
    struct Refused: Error, LocalizedError { var errorDescription: String? { "Refused" } }

    private let behavior: Behavior
    private(set) var disconnects = 0
    private(set) var isConnecting = false

    init(_ behavior: Behavior) { self.behavior = behavior }

    func connect() async throws {
        isConnecting = true
        if behavior == .hang { try await Task.sleep(for: .seconds(3_600)) }
        throw Refused()
    }
    func disconnect() async { disconnects += 1 }
    func getServerStatus() async throws -> Data { throw Refused() }
    func openSession() async throws { throw Refused() }
    func sendAFPCommand(_ commandData: Data) async throws -> Data { throw Refused() }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data { throw Refused() }
}

@MainActor
private final class FakeHost: LoginHost {
    let transport: FakeTransport
    var saved: SavedLogin?
    var errors: [String] = []
    var cancels = 0

    init(_ behavior: FakeTransport.Behavior) { transport = FakeTransport(behavior) }

    func makeAFPTransport(for selection: ServerSelection) -> any AFPTransport { transport }
    func savedLogin(for selection: ServerSelection) -> SavedLogin? { saved }
    func loginWillBegin(for selection: ServerSelection) {}
    func loginDidCancel() { cancels += 1 }
    func loginDidSucceed(_ login: AuthenticatedLogin) async throws {}
    func showError(title: String, message: String) { errors.append(message) }
    func clearErrorAlert() { errors = [] }
}

@MainActor
@Suite("Login window")
struct LoginControllerTests {
    private let selection = ServerSelection(name: "Mac", transport: .tcp(host: "mac.example", port: 548))

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<2_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out")
    }

    @Test("The form is filled from the saved login, and cleared for a server without one")
    func formFollowsSavedLogin() {
        let host = FakeHost(.refuse)
        let login = LoginController()
        login.host = host
        host.saved = SavedLogin(isGuest: false, username: "eric", password: "pw", volumePassword: "vol")
        login.begin(for: selection)
        #expect(login.server?.name == "Mac")
        #expect(login.mode == 1)
        #expect(login.username == "eric")
        #expect(login.password == "pw")
        #expect(login.volumePassword == "vol")
        #expect(login.savePassword)

        host.saved = SavedLogin(isGuest: true, username: "", password: nil)
        login.begin(for: selection)
        #expect(login.mode == 0)
        #expect(login.password.isEmpty)
        #expect(!login.savePassword)

        host.saved = nil
        login.begin(for: selection)
        #expect(login.mode == 1)
        #expect(login.username.isEmpty)
        #expect(login.volumePassword.isEmpty)
    }

    @Test("A saved login without its password asks for it instead of connecting")
    func missingPasswordAsks() {
        let host = FakeHost(.hang)
        let login = LoginController()
        login.host = host
        login.begin(for: selection, with: SavedLogin(isGuest: false, username: "eric", password: nil))
        #expect(login.server != nil)
        #expect(!login.isConnecting)
    }

    @Test("A refused connection shows one error, closes the client and keeps the window open")
    func refusedConnection() async throws {
        let host = FakeHost(.refuse)
        let login = LoginController()
        login.host = host
        login.server = selection
        login.connect(to: selection)
        #expect(login.isConnecting)
        try await waitUntil { !login.isConnecting }
        #expect(host.errors.count == 1)
        #expect(login.server != nil)
        #expect(await host.transport.disconnects >= 1)
    }

    @Test("The window for another server ends the connection that is still being made")
    func nextServer() async throws {
        let host = FakeHost(.hang)
        let login = LoginController()
        login.host = host
        login.begin(for: selection)
        login.connect(to: selection)
        try await waitUntil { await host.transport.isConnecting }
        login.begin(for: ServerSelection(name: "Other", transport: .tcp(host: "other.example", port: 548)))
        #expect(!login.isConnecting)
        try await waitUntil { await host.transport.disconnects > 0 }
        #expect(login.server?.name == "Other")
        #expect(host.errors.isEmpty)
    }

    @Test("Cancelling a connection forgets the passwords and shows no error")
    func cancelWhileConnecting() async throws {
        let host = FakeHost(.hang)
        let login = LoginController()
        login.host = host
        login.server = selection
        login.password = "secret"
        login.connect(to: selection)
        try await waitUntil { await host.transport.isConnecting }
        login.cancel()
        #expect(!login.isConnecting)
        #expect(login.server == nil)
        #expect(login.password.isEmpty)
        #expect(host.cancels == 1)
        try await waitUntil { await host.transport.disconnects >= 1 }
        #expect(host.errors.isEmpty)
    }

    @Test("A name that cannot be resolved is an error, and a resolved one opens the window")
    func resolvingNames() async throws {
        let host = FakeHost(.refuse)
        let login = LoginController()
        login.host = host
        login.begin(name: "Mac", bonjourName: "mac") { nil }
        try await waitUntil { !login.isConnecting }
        #expect(host.errors == ["Could not resolve the network address for \"Mac\"."])
        #expect(login.server == nil)

        login.begin(name: "Mac", bonjourName: "mac") { ("10.0.0.2", 548) }
        try await waitUntil { login.server != nil }
        #expect(login.server?.bonjourName == "mac")
    }

    @Test("A password change is checked before anything is sent")
    func passwordChangeValidation() {
        let host = FakeHost(.hang)
        let login = LoginController()
        login.host = host
        login.server = selection
        login.password = "old"
        login.openChangePassword(reason: "Expired")
        #expect(login.changePassword.oldPassword == "old")
        #expect(login.changePassword.promptNote == "Expired")
        login.submitChangePassword()
        #expect(login.changePassword.errorMessage == "Enter your user name before changing your password.")
        login.username = "eric"
        login.submitChangePassword()
        #expect(login.changePassword.errorMessage == "Enter a new password.")
        login.changePassword.newPassword = "a"
        login.changePassword.verifyPassword = "b"
        login.submitChangePassword()
        #expect(login.changePassword.errorMessage == "The new passwords do not match.")
        #expect(!login.changePassword.isWorking)
        login.cancelChangePassword()
        #expect(!login.changePassword.isOpen)
        #expect(login.changePassword.newPassword.isEmpty)
    }

    @Test("A second unencrypted password question answers the first with no")
    func cleartextPromptIsReplaced() async throws {
        let login = LoginController()
        let first = Task { await login.confirmCleartextPassword(serverName: "One") }
        try await waitUntil { login.cleartextPasswordPrompt?.serverName == "One" }
        let second = Task { await login.confirmCleartextPassword(serverName: "Two") }
        #expect(await first.value == false)
        try await waitUntil { login.cleartextPasswordPrompt?.serverName == "Two" }
        login.answerCleartextPasswordPrompt(true)
        #expect(await second.value)
        #expect(login.cleartextPasswordPrompt == nil)
    }
}
