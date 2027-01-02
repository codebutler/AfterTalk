// LoginController.swift
// AfterTalkGUI
//
// Logging in to an AFP server: the login form, connecting, the alert before a password goes out
// unencrypted, and changing the password. Opening volumes afterwards is `AppState`'s job.

import Foundation
import SwiftImGui
import AFPProtocol
import AppleTalkCore
import Shared

/// Name and passwords saved for a server.
struct SavedLogin {
    var isGuest: Bool
    var username: String
    /// `nil` when no password is saved.
    var password: String?
    var volumePassword: String = ""
}

/// A client that has logged in, with what the user entered to get there.
struct AuthenticatedLogin {
    let client: AFPClient
    let selection: ServerSelection
    let username: String
    let password: String
    let volumePassword: String
    let isGuest: Bool
    let savePassword: Bool
}

/// What a login needs from the rest of the app.
@MainActor
protocol LoginHost: AnyObject {
    func makeAFPTransport(for selection: ServerSelection) throws -> any AFPTransport
    func savedLogin(for selection: ServerSelection) -> SavedLogin?
    /// The login window is about to open for `selection`.
    func loginWillBegin(for selection: ServerSelection)
    func loginDidCancel()
    /// Take over the connected client. If this throws, the login fails and the client is closed.
    func loginDidSucceed(_ login: AuthenticatedLogin) async throws
    func showError(title: String, message: String)
    func clearErrorAlert()
}

/// Fields and progress of the Change Password window.
@MainActor
final class ChangePasswordForm {
    @State var isOpen: Bool = false
    @State var oldPassword: String = ""
    @State var newPassword: String = ""
    @State var verifyPassword: String = ""
    @State var errorMessage: String = ""
    /// Why the server requires a change, when it does.
    @State var promptNote: String = ""
    @State var isWorking: Bool = false

    /// Clear the fields and close the window.
    func reset() {
        oldPassword = ""
        newPassword = ""
        verifyPassword = ""
        errorMessage = ""
        promptNote = ""
        isWorking = false
        isOpen = false
    }
}

/// Another AppleTalk server has the address of a saved one.
private struct SavedServerReplaced: LocalizedError {
    let savedName: String
    let name: String
    var errorDescription: String? {
        "\u{201C}\(name)\u{201D} now has the address of \u{201C}\(savedName)\u{201D}. Choose the server from the list in the Chooser."
    }
}

/// Logs in to an AFP server and changes its password.
@MainActor
final class LoginController {
    /// The server the login window is open for.
    var server: ServerSelection?
    /// 0 = guest, 1 = registered user.
    @State var mode: Int32 = 1
    @State var username: String = ""
    @State var password: String = ""
    @State var savePassword: Bool = false
    /// Saved volume password, kept from the login to the volume window.
    private(set) var volumePassword: String = ""
    @State var statusNote: String = ""
    @State var isConnecting: Bool = false
    @State var connectingServerName: String = ""
    /// The server advertises `SupportsChgPwd`, or requires a new password.
    @State var supportsChangePassword: Bool = false
    let changePassword = ChangePasswordForm()
    /// Login waiting for permission to send its password unencrypted.
    @State var cleartextPasswordPrompt: CleartextPasswordPrompt?

    weak var host: (any LoginHost)?
    private var probeTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var changePasswordTask: Task<Void, Never>?
    private var connectGeneration: UInt64 = 0
    /// The name of the saved AppleTalk server whose password the login window was filled in with.
    private var filledInServerName: String?
    /// Client kept open when the login returns -5041, -5042 or -5045, which allow only a password change.
    private var restrictedClient: AFPClient?

    // MARK: - Login Window

    /// Open the login window, filled in from the saved login if there is one.
    func begin(for selection: ServerSelection) {
        if let reason = PlatformBridge.validateServerSelection(selection) {
            host?.showError(title: "The connection could not be made.", message: reason)
            return
        }
        host?.loginWillBegin(for: selection)
        // The form belongs to this server now. An attempt that is still running must not use it.
        stopProbeAndPasswordChange()
        cancelConnecting()
        server = selection
        let saved = host?.savedLogin(for: selection)
        fillForm(from: saved)
        if saved?.password?.isEmpty == false, selection.transport.address != nil { filledInServerName = selection.name }
        SetWindowFocus.now(AfterTalkWindowID.login)
        probeCapabilities(of: selection)
    }

    /// Show the connecting window while `resolve` looks up the server's address, then open the login window.
    func begin(name: String, bonjourName: String, resolve: @escaping @MainActor () async -> (String, UInt16)?) {
        connectTask?.cancel()
        connectGeneration &+= 1
        let generation = connectGeneration
        isConnecting = true
        connectingServerName = name
        host?.clearErrorAlert()

        connectTask = Task { @MainActor [weak self] in
            let resolved = await resolve()
            guard let self, !Task.isCancelled, self.connectGeneration == generation else { return }
            self.isConnecting = false
            guard let (address, port) = resolved else {
                self.host?.showError(
                    title: "The server could not be found.",
                    message: "Could not resolve the network address for \"\(name)\"."
                )
                self.host?.loginDidCancel()
                return
            }
            self.begin(for: ServerSelection(
                name: name,
                transport: .tcp(host: address, port: port),
                bonjourName: bonjourName
            ))
        }
    }

    /// Log in with a saved login, asking for the password only when it is missing.
    func begin(for selection: ServerSelection, with saved: SavedLogin) {
        // The login window may be open for another server. Its form is used for this one now, and an
        // attempt that is still running must not close it again.
        stopProbeAndPasswordChange()
        cancelConnecting()
        close()
        fillForm(from: saved)
        host?.loginWillBegin(for: selection)
        if !saved.isGuest && password.isEmpty {
            server = selection
            SetWindowFocus.now(AfterTalkWindowID.login)
            return
        }
        connect(to: selection, onlyIfNamed: selection.transport.address == nil ? nil : selection.name)
    }

    private func fillForm(from saved: SavedLogin?) {
        filledInServerName = nil
        mode = saved?.isGuest == true ? 0 : 1
        username = saved?.username ?? ""
        password = saved?.password ?? ""
        volumePassword = saved?.volumePassword ?? ""
        savePassword = saved?.password != nil
    }

    func cancel() {
        stopProbeAndPasswordChange()
        cancelConnecting()
        isConnecting = false
        close()
        clearPasswords()
        host?.loginDidCancel()
    }

    /// Close the login window.
    func close() {
        server = nil
        supportsChangePassword = false
        statusNote = ""
    }

    /// Forget the passwords once they are no longer needed.
    func clearPasswords() {
        password = ""
        volumePassword = ""
    }

    func cancelConnecting() {
        connectTask?.cancel()
        connectTask = nil
        // An attempt that is already failing must not show its error after Cancel.
        connectGeneration &+= 1
        isConnecting = false
    }

    private func stopProbeAndPasswordChange() {
        probeTask?.cancel()
        probeTask = nil
        abandonPasswordChange()
        supportsChangePassword = false
        statusNote = ""
    }

    /// `FPGetSrvrInfo` when the login window opens, so that "Change Password..." appears for servers
    /// that advertise `SupportsChgPwd` (`0x0002`, *Inside AppleTalk* p. 13-95 / `ASIP 6.2.0 @ 1006ff9c`).
    private func probeCapabilities(of selection: ServerSelection) {
        guard let transport = try? host?.makeAFPTransport(for: selection) else { return }
        probeTask = Task { @MainActor [weak self] in
            do {
                try await transport.connect()
                let status = try await transport.getServerStatus()
                await transport.disconnect()
                guard !Task.isCancelled, let self else { return }
                let info = try AFPServerInfo(data: status)
                if self.server?.name == selection.name, self.server?.subtitle == selection.subtitle {
                    self.supportsChangePassword = info.serverFlags.contains(.supportsChangeablePasswords)
                }
            } catch {
                await transport.disconnect()
            }
        }
    }

    // MARK: - Connecting

    /// Connect and log in with what is in the form.
    ///
    /// - Parameter savedName: The name of a saved AppleTalk server. Another Mac can have its address by now, and
    ///   must not get the password.
    func connect(to selection: ServerSelection, onlyIfNamed savedName: String? = nil) {
        guard let host else { return }
        // A second tunnel to one remote router does not work while the first is open.
        let probe: Task<Void, Never>? = selection.transport.network.link?.isTunnel == true ? probeTask : nil
        probeTask?.cancel()
        probeTask = nil
        connectTask?.cancel()
        isConnecting = true
        statusNote = ""
        host.clearErrorAlert()
        connectingServerName = selection.name

        let isGuest = mode == 0
        let username = username
        let password = password
        let volumePassword = volumePassword
        let savePassword = savePassword
        let savedName = savedName ?? filledInServerName

        connectGeneration &+= 1
        let generation = connectGeneration
        connectTask = Task { @MainActor [weak self] in
            await probe?.value
            guard let self else { return }
            var createdClient: AFPClient?
            do {
                try self.checkCurrent(generation)
                let client = try AFPClient(transport: host.makeAFPTransport(for: selection))
                createdClient = client
                try await client.connect()
                try self.checkCurrent(generation)
                if let savedName {
                    let name = await client.serverName
                    guard name.caseInsensitiveCompare(savedName) == .orderedSame else {
                        throw SavedServerReplaced(savedName: savedName, name: name)
                    }
                }
                if isGuest {
                    try await client.loginGuest()
                } else {
                    do {
                        try await self.login(client, serverName: selection.name, username: username, password: password)
                    } catch let error as AFPError {
                        // AFP 2.1 p. 9 / AppleShare 3.8.8 PACK -4096 @ 0x0c62:
                        // -5041/-5042/-5045 keep the session open for immediate FPChangePassword.
                        guard await client.requiresPasswordChange else { throw error }
                        try self.checkCurrent(generation)
                        self.restrictedClient = client
                        // A saved login has no login window yet, and Change Password opens over it.
                        self.server = selection
                        self.supportsChangePassword = true
                        self.isConnecting = false
                        self.openChangePassword(reason: Self.requiredChangeReason(error))
                        return
                    }
                }
                try self.checkCurrent(generation)
                try await self.finish(AuthenticatedLogin(
                    client: client, selection: selection, username: username, password: password,
                    volumePassword: volumePassword, isGuest: isGuest, savePassword: savePassword
                ))
            } catch {
                await createdClient?.disconnect()
                if self.connectGeneration == generation {
                    // Not after the user refused to send the password unencrypted.
                    if !(error is CancellationError) {
                        self.host?.showError(
                            title: "The connection could not be made.", message: error.localizedDescription
                        )
                    }
                    // Without a login window there is nothing left to try again from.
                    if self.server == nil { self.host?.loginDidCancel() }
                }
            }
            if self.connectGeneration == generation {
                self.isConnecting = false
            }
        }
    }

    /// Throws `CancellationError` when this attempt was cancelled or a newer one has started.
    private func checkCurrent(_ generation: UInt64) throws {
        guard !Task.isCancelled, connectGeneration == generation else { throw CancellationError() }
    }

    private func finish(_ login: AuthenticatedLogin) async throws {
        guard let host else { throw CancellationError() }
        try await host.loginDidSucceed(login)
        // The login window may be open for another server by now.
        if !Task.isCancelled { close() }
    }

    /// Log in, asking first when the server takes passwords only unencrypted. The answer holds for
    /// this connection only. Cancelling the alert throws `CancellationError`.
    private func login(
        _ client: AFPClient, serverName: String, username: String, password: String
    ) async throws {
        try await CleartextLogin.run(
            login: { try await client.login(username: username, password: password, allowCleartext: $0) },
            confirm: { await self.confirmCleartextPassword(serverName: serverName) }
        )
    }

    /// Ask whether `serverName` may receive the password unencrypted.
    func confirmCleartextPassword(serverName: String) async -> Bool {
        answerCleartextPasswordPrompt(false)
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                cleartextPasswordPrompt = CleartextPasswordPrompt(
                    id: id, serverName: serverName, answer: continuation
                )
                SetWindowFocus.now(AfterTalkWindowID.cleartextPassword)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.cleartextPasswordPrompt?.id == id else { return }
                self.answerCleartextPasswordPrompt(false)
            }
        }
    }

    /// Close the unencrypted password alert, if it is open, and resume the login that waits for it.
    func answerCleartextPasswordPrompt(_ allowed: Bool) {
        guard let prompt = cleartextPasswordPrompt else { return }
        cleartextPasswordPrompt = nil
        prompt.answer.resume(returning: allowed)
    }

    // MARK: - Changing the Password

    /// Open the Change Password window over the login window.
    func openChangePassword(reason: String = "") {
        changePasswordTask?.cancel()
        changePasswordTask = nil
        changePassword.reset()
        changePassword.oldPassword = password
        changePassword.promptNote = reason
        changePassword.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.changePassword)
    }

    /// Close the Change Password window and forget what was typed in it.
    func cancelChangePassword() {
        abandonPasswordChange()
        if server != nil {
            SetWindowFocus.now(AfterTalkWindowID.login)
        }
    }

    private func abandonPasswordChange() {
        changePasswordTask?.cancel()
        changePasswordTask = nil
        if let client = restrictedClient {
            restrictedClient = nil
            Task { await client.disconnect() }
        }
        changePassword.reset()
    }

    /// Send AFP `FPChangePassword` (`0x24`) with what is in the Change Password window.
    func submitChangePassword() {
        guard let selection = server, let host else { return }
        let form = changePassword
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else {
            form.errorMessage = "Enter your user name before changing your password."
            return
        }
        guard !form.newPassword.isEmpty else {
            form.errorMessage = "Enter a new password."
            return
        }
        guard form.newPassword == form.verifyPassword else {
            form.errorMessage = "The new passwords do not match."
            return
        }

        changePasswordTask?.cancel()
        form.isWorking = true
        form.errorMessage = ""
        let oldPassword = form.oldPassword
        let newPassword = form.newPassword
        let volumePassword = volumePassword
        let savePassword = savePassword
        let requiredChangeClient = restrictedClient

        changePasswordTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Set while this task owns the connection and must close it on any error.
            var ownedClient: AFPClient?
            var hasChanged = false
            do {
                let client: AFPClient
                if let requiredChangeClient {
                    client = requiredChangeClient
                } else {
                    client = try AFPClient(transport: host.makeAFPTransport(for: selection))
                    ownedClient = client
                    try await client.connect()
                    try Task.checkCancellation()
                    do {
                        try await self.login(
                            client, serverName: selection.name, username: username, password: oldPassword
                        )
                    } catch let error as AFPError {
                        guard await client.requiresPasswordChange else { throw error }
                    }
                    try Task.checkCancellation()
                }

                try await client.changePassword(
                    username: username, oldPassword: oldPassword, newPassword: newPassword
                )
                hasChanged = true
                try Task.checkCancellation()
                self.password = newPassword
                form.reset()

                if requiredChangeClient != nil {
                    self.restrictedClient = nil
                    ownedClient = client
                    try await self.finish(AuthenticatedLogin(
                        client: client, selection: selection, username: username, password: newPassword,
                        volumePassword: volumePassword, isGuest: false, savePassword: savePassword
                    ))
                } else {
                    await client.disconnect()
                    self.statusNote = "Password changed. Click Connect to sign in."
                    SetWindowFocus.now(AfterTalkWindowID.login)
                }
            } catch {
                await ownedClient?.disconnect()
                guard !(error is CancellationError) else {
                    form.isWorking = false
                    return
                }
                if hasChanged {
                    // The Change Password window is closed, and trying it again with the old password would fail.
                    self.host?.showError(
                        title: "The connection could not be made.",
                        message: "Your password was changed. Use the new one to connect again. "
                            + error.localizedDescription
                    )
                } else {
                    form.isWorking = false
                    form.errorMessage = Self.changePasswordErrorMessage(error)
                }
            }
        }
    }

    private static func requiredChangeReason(_ error: AFPError) -> String {
        switch error.resultCode.flatMap(AFPResultCode.init(rawValue:)) {
        case .pwdExpiredErr:
            return "Your password has expired and must be changed."
        case .pwdTooShortErr:
            return "Your password is too short and must be changed."
        default:
            return "You must change your password before connecting."
        }
    }

    static func changePasswordErrorMessage(_ error: any Error) -> String {
        switch (error as? AFPError)?.resultCode.flatMap(AFPResultCode.init(rawValue:)) {
        case .userNotAuth:
            return "Your current password is incorrect."
        case .pwdSameErr:
            return "Your new password must be different from your old password."
        case .pwdTooShortErr:
            return "Your new password is too short for this server."
        case .accessDenied:
            return "You are not allowed to change your password on this server."
        case .callNotSupported:
            return "This server does not support changing passwords."
        case .badUAM:
            return "This server does not support password changes with its authentication method."
        default:
            return error.localizedDescription
        }
    }
}
