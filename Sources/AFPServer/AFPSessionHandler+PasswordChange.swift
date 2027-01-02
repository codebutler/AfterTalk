// AFPSessionHandler+PasswordChange.swift
// AFPServer
//
// FPChangePassword: checks the old password in one of four login methods, then saves the new one.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

/// Ends a password change with a reply to the client: an error, or the next round of a key exchange.
private struct PasswordChangeReply: Error {
    let response: AFPServerResponse

    init(_ response: AFPServerResponse) { self.response = response }
    init(_ code: AFPResultCode) { self.response = .error(code.rawValue) }
}

extension AFPSessionHandler {
    /// Handle `FPChangePassword` (`0x24` / `36`) across Cleartext, Randnum, DHCAST128 (2 round trips) and DHX2 (3).
    ///
    /// Spec & binary verification:
    /// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59; *AFP Version 2.1* pp. 4–5, 9–10, 28.
    /// - `docs/reverse-engineering/06-afp-appleshare.md`: AppleShare IP 5.0.3 to 6.3.3 require AFP 2.0 and
    ///   refuse "2-Way Randnum exchange" with `kFPBadUAM`.
    func handleChangePassword(_ payload: Data) async -> AFPServerResponse {
        // Requires authenticated (or restricted password-change) non-guest session
        guard isLoggedIn || awaitingPasswordChange else { return r(.userNotAuth) }
        guard !isGuest else { return r(.accessDenied) }
        guard config.supportsPasswordChange else { return r(.callNotSupported) }
        // AFP 1.1 does not support FPChangePassword (Inside AppleTalk p. 13-58; ASIP 6.2.0 @ 1007a9e8)
        guard isAFP20OrLater else { return r(.callNotSupported) }

        var newPassword: [UInt8] = []
        defer { newPassword.zeroFill() }
        do {
            var request = AFPRequestReader(payload, at: 2)
            let (method, userName) = try readMethodAndUserName(from: &request)
            let uam = try passwordChangeMethod(named: method)
            let user = try await userChangingPassword(named: userName)
            switch uam {
            case .cleartext: newPassword = try Self.newPasswordFromCleartext(&request, user: user)
            case .randnum: newPassword = try Self.newPasswordFromRandnum(&request, user: user)
            case .dhcast128: newPassword = try newPasswordFromDHCAST128(&request, user: user)
            case .dhx2: newPassword = try newPasswordFromDHX2(&request, user: user)
            case .guest, .twoWayRandnum: return r(.badUAM)
            }
            if isAFP3 && (uam == .dhcast128 || uam == .dhx2) {
                try Self.convertUTF8ToMacRoman(&newPassword)
            }
            try checkPasswordRules(newPassword, for: user)
            return await savePassword(newPassword, for: user)
        } catch let reply as PasswordChangeReply {
            return reply.response
        } catch {
            // The request block ended too early.
            return r(.paramErr)
        }
    }

    // MARK: - Reading the request

    /// The login method and the user name that the request names, in that order on the wire.
    private func readMethodAndUserName(
        from request: inout AFPRequestReader
    ) throws -> (method: String, userName: [UInt8]) {
        let method = try request.string()
        request.alignEven()
        var userName = try request.pascal()
        // AFP 3.0+ clients send an empty name and mean the user of the session (Netatalk, afp_changepw).
        if userName.isEmpty, isAFP3, let username { userName = Array(username.utf8) }
        guard !userName.isEmpty, isAFP3 || userName.count <= 31 else { throw PasswordChangeReply(.paramErr) }
        request.alignEven()
        return (method, userName)
    }

    /// The login method called `name`, if this server lets a password be changed with it.
    private func passwordChangeMethod(named name: String) throws -> AFPServerUAM {
        // ASIP 5.0.3/6.2.0/6.3.3 explicitly reject "2-Way Randnum exchange" with kFPBadUAM (-5002);
        // authentic clients fall back to "Randnum Exchange" (unshifted DES).
        guard let uam = AFPServerUAM(name: name), uam != .twoWayRandnum, uam != .guest else {
            throw PasswordChangeReply(.badUAM)
        }
        let advertised = config.advertisedUAMs(
            for: loginOrigin,
            transport: session.transportKind
        ).compactMap(AFPServerUAM.init(name:))
        // Allow "Randnum Exchange" fallback when server advertised "2-Way Randnum exchange"
        guard advertised.contains(uam) || (uam == .randnum && advertised.contains(.twoWayRandnum)) else {
            throw PasswordChangeReply(.badUAM)
        }
        return uam
    }

    /// The user called `name`, who must be the one of this session: nobody changes another's password.
    private func userChangingPassword(named name: [UInt8]) async throws -> AFPServerUser {
        guard let user = await findUser(name, isUTF8: isAFP3) else { throw PasswordChangeReply(.paramErr) }
        guard let username, MacRomanFastRelString.equal(username, user.username) else {
            throw PasswordChangeReply(.userNotAuth)
        }
        return user
    }

    // MARK: - Checking the old password

    /// Cleartext: exactly 16 bytes, `oldPwd[8] || newPwd[8]`.
    private static func newPasswordFromCleartext(
        _ request: inout AFPRequestReader, user: AFPServerUser
    ) throws -> [UInt8] {
        guard request.remaining == 16 else { throw PasswordChangeReply(.paramErr) }
        var old = try request.take(8)
        var new = try request.take(8)
        defer {
            old.zeroFill()
            new.zeroFill()
        }
        guard constantTimeEqual(paddedPassword(user.passwordBytes), old) else {
            throw PasswordChangeReply(.userNotAuth)
        }
        return unpaddedPassword(new)
    }

    /// Randnum: each password is encrypted with the other one as an unshifted DES key
    /// (*Inside AppleTalk* p. 13-58 & RandnumUAM.pef FUN_10000114(..., 1)).
    ///
    /// - block 0: `DES_ECB(key: newPwd, oldPwd[8])`
    /// - block 1: `DES_ECB(key: oldPwd, newPwd[8])`
    private static func newPasswordFromRandnum(
        _ request: inout AFPRequestReader, user: AFPServerUser
    ) throws -> [UInt8] {
        guard request.remaining == 16 else { throw PasswordChangeReply(.paramErr) }
        let encryptedOld = try request.take(8)
        let encryptedNew = try request.take(8)
        let storedOld = paddedPassword(user.passwordBytes)
        guard var new = try? [UInt8](DESEncryptor.decrypt(Data(encryptedNew), key: Data(storedOld))) else {
            throw PasswordChangeReply(.miscErr)
        }
        defer { new.zeroFill() }
        guard var old = try? [UInt8](DESEncryptor.decrypt(Data(encryptedOld), key: Data(new))) else {
            throw PasswordChangeReply(.miscErr)
        }
        defer { old.zeroFill() }
        guard constantTimeEqual(old, storedOld) else { throw PasswordChangeReply(.userNotAuth) }
        return unpaddedPassword(new)
    }

    /// DHCAST128: two round trips of the same command (AppleShare Client 3.8.8/3.9.4,
    /// `uamc -4096 :: FUN_00000ba2`).
    ///
    /// 1. `ID(0)[2] || Ma[16]`, answered with `-5001` and `ID[2] || Mb[16] || enc[32]`
    /// 2. `ID[2] || CAST128-CBC(K, IV="LWallace", (nonce+1)[16] || newPwd[64] || oldPwd[64])`
    private func newPasswordFromDHCAST128(
        _ request: inout AFPRequestReader, user: AFPServerUser
    ) throws -> [UInt8] {
        let exchangeID = try request.u16()
        guard exchangeID != 0 else {
            guard request.remaining == DHCAST128Auth.keyLength else { throw PasswordChangeReply(.paramErr) }
            let clientKey = try request.take(DHCAST128Auth.keyLength)
            throw startDHCAST128PasswordChange(clientKey: clientKey, user: user)
        }

        var pending = try takePendingPasswordChange(id: exchangeID, uam: .dhcast128, user: user)
        defer { pending.zeroFill() }
        guard request.remaining == DHCAST128Auth.changePasswordStage2CiphertextLength else {
            throw PasswordChangeReply(.paramErr)
        }
        let ciphertext = try request.take(DHCAST128Auth.changePasswordStage2CiphertextLength)
        let exchange = DHCAST128Auth.ServerSession(
            id: pending.id,
            sessionKey: pending.sessionKey,
            serverNonce: pending.serverNonce
        )
        guard var passwords = try? DHCAST128Auth.decryptClientChangePasswordStage2(
            ciphertext: ciphertext,
            session: exchange
        ) else { throw PasswordChangeReply(.userNotAuth) }
        defer {
            passwords.newPassword.zeroFill()
            passwords.oldPassword.zeroFill()
        }
        let stored = Self.paddedPassword64(Self.expectedPasswordBytes(for: user, useUTF8: isAFP3))
        guard constantTimeEqual(stored, Self.paddedPassword64(passwords.oldPassword)) else {
            throw PasswordChangeReply(.userNotAuth)
        }
        return passwords.newPassword
    }

    /// The server's half of the DHCAST128 key exchange.
    private func startDHCAST128PasswordChange(
        clientKey: [UInt8], user: AFPServerUser
    ) -> PasswordChangeReply {
        let id = newPasswordChangeID()
        guard let (exchange, payload) = try? DHCAST128Auth.createServerChallenge(clientMa: clientKey, id: id) else {
            return PasswordChangeReply(.paramErr)
        }
        pendingPasswordChange = PendingPasswordChange(
            id: id,
            uam: .dhcast128,
            user: user,
            sessionKey: exchange.sessionKey,
            serverNonce: exchange.serverNonce
        )
        return Self.continued(payload)
    }

    /// DHX2: three round trips of the same command (Apple AFP 3.1+ Reference / Netatalk uams_dhx2).
    ///
    /// 1. `ID(0)`, answered with `-5001` and `ID | g | len | p | Mb`
    /// 2. `ID || Ma[len] || encClientNonce[16]`, answered with `-5001` and `ID2 | enc[32]`
    /// 3. `ID2 || enc((serverNonce+1)[16] || newPwd[256] || oldPwd[256])`, 528 bytes encrypted
    private func newPasswordFromDHX2(
        _ request: inout AFPRequestReader, user: AFPServerUser
    ) throws -> [UInt8] {
        let exchangeID = try request.u16()
        guard exchangeID != 0 else { throw startDHX2PasswordChange(user: user) }

        var pending = try takePendingPasswordChange(id: exchangeID, uam: .dhx2, user: user)
        defer { pending.zeroFill() }
        if pending.dhx2Stage == 1, let stage1 = pending.dhx2Stage1 {
            throw try continueDHX2PasswordChange(stage1, &request, user: user)
        }
        guard pending.dhx2Stage == 2, let stage2 = pending.dhx2Stage2,
              request.remaining == DHX2Auth.changePasswordStage3CiphertextLength else {
            throw PasswordChangeReply(.paramErr)
        }
        let ciphertext = try request.take(DHX2Auth.changePasswordStage3CiphertextLength)
        guard var passwords = try? DHX2Auth.decryptClientChangePasswordStage3(
            ciphertext: ciphertext,
            session: stage2
        ) else { throw PasswordChangeReply(.userNotAuth) }
        defer {
            passwords.newPassword.zeroFill()
            passwords.oldPassword.zeroFill()
        }
        let stored = Self.paddedPassword256(Self.expectedPasswordBytes(for: user, useUTF8: isAFP3))
        guard constantTimeEqual(stored, Self.paddedPassword256(passwords.oldPassword)) else {
            throw PasswordChangeReply(.userNotAuth)
        }
        return passwords.newPassword
    }

    /// Round trip 1 of DHX2: the server sends its key.
    private func startDHX2PasswordChange(user: AFPServerUser) -> PasswordChangeReply {
        let id = newPasswordChangeID()
        guard let (stage1, payload) = try? DHX2Auth.createServerChallenge(id: id) else {
            return PasswordChangeReply(.paramErr)
        }
        pendingPasswordChange = PendingPasswordChange(
            id: id,
            uam: .dhx2,
            user: user,
            dhx2Stage: 1,
            dhx2Stage1: stage1
        )
        return Self.continued(payload)
    }

    /// Round trip 2 of DHX2: the client's key and nonce, answered with the server's nonce.
    private func continueDHX2PasswordChange(
        _ stage1: DHX2Auth.ServerStage1Session, _ request: inout AFPRequestReader, user: AFPServerUser
    ) throws -> PasswordChangeReply {
        let clientKey = try request.take(stage1.keyLength)
        let encryptedNonce = try request.take(DHX2Auth.stage2EncryptedNonceLength)
        guard let (stage2, payload) = try? DHX2Auth.processClientStage2(
            clientMa: clientKey,
            encryptedClientNonce: encryptedNonce,
            stage1: stage1
        ) else { return PasswordChangeReply(.userNotAuth) }
        pendingPasswordChange = PendingPasswordChange(
            id: stage2.id,
            uam: .dhx2,
            user: user,
            dhx2Stage: 2,
            dhx2Stage2: stage2
        )
        return Self.continued(payload)
    }

    /// Forgets an exchange that was not finished, and gives the next one its ID.
    private func newPasswordChangeID() -> UInt16 {
        pendingPasswordChange?.zeroFill()
        pendingPasswordChange = nil
        let id = nextLoginID
        nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
        return id
    }

    /// The exchange that the client continues. Each step can be tried once.
    private func takePendingPasswordChange(
        id: UInt16, uam: AFPServerUAM, user: AFPServerUser
    ) throws -> PendingPasswordChange {
        guard var pending = pendingPasswordChange else { throw PasswordChangeReply(.paramErr) }
        pendingPasswordChange = nil
        guard pending.uam == uam, id == pending.id,
              MacRomanFastRelString.equal(pending.user.username, user.username) else {
            pending.zeroFill()
            throw PasswordChangeReply(.userNotAuth)
        }
        return pending
    }

    /// `kFPAuthContinue`: the client has to send the next step.
    private static func continued(_ payload: Data) -> PasswordChangeReply {
        PasswordChangeReply(AFPServerResponse(errorCode: AFPResultCode.authContinue.rawValue, payload: payload))
    }

    // MARK: - Saving the new password

    /// DHCAST128 and DHX2 carry UTF-8 on AFP 3.x (`expectedPasswordBytes(for:useUTF8:)`); users are
    /// stored in MacRoman (`AFPServerUser`), which every login converts from. Stored unconverted, a
    /// password with a non-ASCII character would lock its user out. One MacRoman cannot hold is refused.
    private static func convertUTF8ToMacRoman(_ password: inout [UInt8]) throws {
        guard let converted = MacRomanCodec.encode(String(decoding: password, as: UTF8.self)) else {
            throw PasswordChangeReply(.pwdPolicyErr)
        }
        password = [UInt8](converted)
    }

    /// Password change policies (ASIP 6.2.0 ChangePassword__6FPUser @ 10103fe4 & AFP 2.1 pp. 9–10).
    private func checkPasswordRules(_ password: [UInt8], for user: AFPServerUser) throws {
        guard user.canChangePassword else {
            throw PasswordChangeReply(.accessDenied) // -5000 (OAMErrPasswordChangeDisabled)
        }
        if config.minimumPasswordLength > 0 && password.count < config.minimumPasswordLength {
            throw PasswordChangeReply(.pwdTooShortErr) // -5041
        }
        let forbidSame = config.disallowSamePassword || user.passwordExpired || user.passwordNeedsChange
            || awaitingPasswordChange
        if forbidSame && constantTimeEqual(
            Self.paddedPassword256(password),
            Self.paddedPassword256(user.passwordBytes)
        ) {
            throw PasswordChangeReply(.pwdSameErr) // -5040
        }
    }

    /// Saves the password where the users are kept, and ends the restricted state of a forced change.
    private func savePassword(_ password: [UInt8], for user: AFPServerUser) async -> AFPServerResponse {
        do {
            if let store = config.userStore {
                try await store.updatePassword(username: user.username, newPasswordBytes: password)
            } else if let handler = config.passwordChangeHandler {
                try await handler(user.username, password)
                shared.updateUserPassword(
                    username: user.username,
                    newPasswordBytes: password,
                    fallbackUsers: config.users
                )
            } else {
                return r(.callNotSupported)
            }
        } catch {
            return failure(error, default: .miscErr)
        }

        // AFP 2.1 p. 9: if the session was in restricted password-change state, unlock full commands now.
        if awaitingPasswordChange {
            awaitingPasswordChange = false
            isLoggedIn = true
            await session.noteLogin(true)
        }
        logger.info("Session \(id): password changed successfully")
        return .success()
    }
}
