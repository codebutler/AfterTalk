// AFPSessionHandler+Commands.swift
// AFPServer
//
// Login (every UAM the server offers), access control, the Desktop
// database calls, FPMoveAndRename, FPCopyFile and the smaller calls a
// Finder makes. Layouts are Inside AppleTalk ch. 13 and AFP 2.1.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Utilities

/// Reads a request block; every read past the end is ParamErr.
struct AFPRequestReader {
    let bytes: [UInt8]
    var offset: Int

    init(_ payload: Data, at offset: Int = 0) {
        self.bytes = [UInt8](payload)
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw AFPVolumeError(.paramErr) }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() throws -> UInt16 { UInt16(try u8()) << 8 | UInt16(try u8()) }
    mutating func u32() throws -> UInt32 { UInt32(try u16()) << 16 | UInt32(try u16()) }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw AFPVolumeError(.paramErr) }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func pascal() throws -> [UInt8] { try take(Int(try u8())) }

    /// A Pascal string in MacRoman.
    mutating func string() throws -> String {
        let raw = try pascal()
        return MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
    }

    /// PathType + Pathname, validated (`AFPPathname`).
    mutating func pathname() throws -> AFPPathname {
        let type = try u8()
        return try AFPPathname(type: type, bytes: try pascal())
    }

    /// PathType + a single name (FPRename's, FPMoveAndRename's and
    /// FPCopyFile's new name): nil when empty.
    mutating func newName() throws -> String? {
        let type = try u8()
        guard type == 1 || type == 2 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let raw = try pascal()
        if raw.isEmpty { return nil }
        return try AFPPathname.validatedName(raw, limit: AFPPathname.limit(forType: type))
    }

    /// Skip a pad byte that makes the next field start at an even offset
    /// of the request block.
    mutating func alignEven() {
        if offset % 2 != 0, offset < bytes.count { offset += 1 }
    }
}

/// A pathname as AFP sends it (Inside AppleTalk 13-17): elements
/// separated by single null bytes; each further consecutive null ascends one
/// level. Every element is validated here, the one place names enter the
/// server, by AFP's own rules for a name (Inside AppleTalk 13-11): 1-31
/// bytes (12 for short names), no null ($00) and no colon ($3A, HFS's
/// separator). Everything else is an ordinary name character: `/` is one
/// on a Mac (a volume backed by a POSIX directory maps it at its own
/// boundary), and `.` and `..` are names like any other, not syntax: the
/// only "parent" in AFP is a further null. Ascent is resolved by directory
/// ID (`AFPSessionHandler.resolve`), never written into a path, and a
/// volume is only ever handed one such element.
struct AFPPathname: Equatable {
    enum Step: Equatable {
        case up
        case name(String)
    }

    var steps: [Step]

    /// Whether, starting at the volume root (or its parent), the pathname
    /// ascends past the root: refused before any volume is asked.
    func ascendsPastRoot(from directoryID: UInt32) -> Bool {
        guard directoryID == 1 || directoryID == 2 else { return false }
        var depth = directoryID == 1 ? -1 : 0
        for step in steps {
            switch step {
            case .up: depth -= 1
            case .name: depth += 1
            }
            if depth < 0 && !(directoryID == 1 && depth == -1 && step == steps.first) { return true }
        }
        return false
    }

    static func limit(forType type: UInt8) -> Int { type == 1 ? 12 : 31 }

    init(steps: [Step]) { self.steps = steps }

    init(type: UInt8, bytes: [UInt8]) throws {
        guard type == 1 || type == 2 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let limit = Self.limit(forType: type)
        var tokens = bytes.split(separator: 0, omittingEmptySubsequences: false).map(Array.init)
        // A leading or trailing single null is only a separator.
        if tokens.first?.isEmpty == true { tokens.removeFirst() }
        if tokens.last?.isEmpty == true { tokens.removeLast() }
        steps = try tokens.map { $0.isEmpty ? .up : .name(try Self.validatedName($0, limit: limit)) }
    }

    static func validatedName(_ raw: [UInt8], limit: Int) throws -> String {
        guard !raw.isEmpty, raw.count <= limit, !raw.contains(0), !raw.contains(0x3A) else {
            throw AFPVolumeError(.paramErr, "bad name")
        }
        return MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
    }
}

/// Failed logins per client endpoint (AppleTalk `(net, node)` or TCP/DSI IP address),
/// shared by every session of a server: a station that keeps guessing passwords is locked
/// out for a while without affecting other TCP/AppleTalk clients.
final class AFPLoginThrottle: @unchecked Sendable {
    static let maxFailuresPerClient = 10
    static let window: Duration = .seconds(300)
    private let lock = ServerLock()
    private var failures: [String: (count: Int, since: ContinuousClock.Instant)] = [:]

    static func key(for address: AppleTalkAddress?) -> String {
        guard let address else { return "at:0.0" }
        return "at:\(address.network).\(address.node)"
    }

    func isLockedOut(_ clientKey: String) -> Bool {
        lock.withLock {
            guard let entry = failures[clientKey] else { return false }
            if ContinuousClock.now - entry.since > Self.window {
                failures[clientKey] = nil
                return false
            }
            return entry.count >= Self.maxFailuresPerClient
        }
    }

    func failed(_ clientKey: String) {
        lock.withLock {
            if let entry = failures[clientKey], ContinuousClock.now - entry.since <= Self.window {
                failures[clientKey] = (entry.count + 1, entry.since)
            } else {
                if failures.count >= 4096 { failures.removeAll() }
                failures[clientKey] = (1, .now)
            }
        }
    }

    /// Convenience overload for AppleTalk addresses.
    func isLockedOut(_ address: AppleTalkAddress?) -> Bool {
        isLockedOut(Self.key(for: address))
    }

    /// Convenience overload for AppleTalk addresses.
    func failed(_ address: AppleTalkAddress?) {
        failed(Self.key(for: address))
    }
}

extension AFPSessionHandler {
    /// Failed logins one session may make before its logins are refused.
    static let maxLoginFailuresPerSession = 5

    /// The only calls an unauthenticated session may make (FPGetSrvrInfo
    /// travels as ASP GetStatus and never reaches a session).
    static let preLoginCommands: Set<UInt8> = [0x12, 0x13]

    var isAFP21: Bool { negotiatedVersion.contains("2.1") || negotiatedVersion.contains("2.2") || negotiatedVersion.contains("2.3") }

    /// Whether the negotiated session speaks AFP 2.2+ (`"AFP2.2"` / `"AFP2.3"`), enabling
    /// 64-bit volume space bits (`0x0200`/`0x0400`) and allocation block size (`0x0800`)
    /// per `ASIP 6.2.0` (`AddVolParam__10AFPRequest @ 10078050`).
    var isAFP22: Bool { negotiatedVersion.contains("2.2") || negotiatedVersion.contains("2.3") }

    func r(_ code: AFPServerResultCode) -> AFPServerResponse { .error(code.rawValue) }

    /// The client's result for a failed call: a volume's AFP result code
    /// as it is, but never a number that is not one (an embedder's status,
    /// success, a positive value): that becomes MiscErr, which every AFP
    /// call may return (Inside AppleTalk 13-46).
    func failure(_ error: any Error, default code: AFPServerResultCode = .miscErr) -> AFPServerResponse {
        if let volumeError = error as? AFPVolumeError {
            guard let valid = AFPServerResultCode(rawValue: volumeError.resultCode), valid != .noError else { return r(.miscErr) }
            return r(valid)
        }
        return r(code)
    }

    /// Whether this session may change `volume`: not on a read-only volume,
    /// nor where per-peer/per-user/guest access marks the volume read-only.
    func isReadOnly(_ volume: AFPServerVolume) -> Bool {
        volume.isReadOnly || effectiveAccess(for: volume) != .readWrite
    }

    // MARK: - Names

    /// Resolve (directory ID, pathname) to the directory that holds the
    /// object and the object's single name ("" for the directory itself),
    /// walking each element and each ascent by directory ID. Ascending past
    /// the volume root is refused. Volumes only ever see one validated
    /// name, never a composed path.
    func resolve(_ volume: AFPServerVolume, _ directoryID: UInt32, _ pathname: AFPPathname) async throws -> (directoryID: UInt32, name: String) {
        var directory = directoryID
        var steps = pathname.steps[...]
        // Directory ID 1 is the root's parent: its one child is the volume
        // (matched with authentic ASIP 6.2.0 MacRoman FastRelString, s1[0x2904c]).
        if directory == 1 {
            guard case .name(let first)? = steps.first, MacRomanFastRelString.equal(first, volume.name) else {
                throw AFPVolumeError(.paramErr, "bad pathname")
            }
            directory = 2
            steps = steps.dropFirst()
        }
        var name = ""
        for (index, step) in zip(steps.indices, steps) {
            if !name.isEmpty {
                let info = try await volume.getFileDirParams(directoryID: directory, path: name)
                guard info.isDirectory else { throw AFPVolumeError(.objectNotFound) }
                directory = info.nodeID
                name = ""
            }
            switch step {
            case .up:
                guard directory != 2 else { throw AFPVolumeError(.paramErr, "ascends past the volume root") }
                directory = try await volume.getFileDirParams(directoryID: directory, path: "").parentDirectoryID
            case .name(let element):
                name = element
            }
            _ = index
        }
        return (directory, name)
    }

    // MARK: - Login

    func handleLogin(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        let version: String, uamName: String
        do {
            version = try reader.string()
            uamName = try reader.string()
        } catch {
            return r(.paramErr)
        }
        logger.debug("Login: version='\(version)' UAM='\(uamName)'")

        guard ["AFPVersion 2.0", "AFPVersion 2.1", "AFPVersion 2.2", "AFP2.0", "AFP2.1", "AFP2.2"].contains(version) else {
            return r(.badVersNum)
        }
        guard !isLoggedIn else { return r(.miscErr) }  // "User is already authenticated"
        guard !shared.isGoingDown else { return r(.serverGoingDown) }
        // Only a UAM this server advertised (FPGetSrvrInfo) for this run.
        guard let uam = AFPServerUAM(name: uamName),
              config.advertisedUAMs.contains(where: { AFPServerUAM(name: $0) == uam }) else {
            return r(.badUAM)
        }
        pendingLogin = nil
        // AFP 2.1: a login that has failed too often is refused as if the
        // account were disabled (afpParmErr). Keyed by per-client endpoint (IP for DSI,
        // net.node for AppleTalk) so distinct TCP clients do not share a single bucket.
        if loginFailures >= Self.maxLoginFailuresPerSession || loginThrottle.isLockedOut(session.clientThrottleKey) {
            return r(.paramErr)
        }

        switch uam {
        case .guest:
            return await completeLogin(user: nil, version: version)

        case .cleartext:
            let name: [UInt8], password: [UInt8]
            do {
                name = try reader.pascal()
                reader.alignEven()
                password = try reader.take(8)
            } catch {
                return r(.paramErr)
            }
            // The same work and the same answer whether or not the user
            // exists.
            let user = await findUser(name)
            let stored = Self.paddedPassword(user?.passwordBytes ?? Self.unknownUserPassword)
            let matches = Self.constantTimeEqual(stored, password) && user != nil
            guard matches, let user else { return loginFailed() }
            return await completeLogin(user: user, version: version)

        case .randnum, .twoWayRandnum:
            let name: [UInt8]
            do {
                name = try reader.pascal()
            } catch {
                return r(.paramErr)
            }
            var challenge = [UInt8](repeating: 0, count: 8)
            var rng = SystemRandomNumberGenerator()
            for index in challenge.indices { challenge[index] = rng.next() }
            let id = nextLoginID
            nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
            // An unknown user gets a challenge too, and fails at LoginCont.
            let user = await findUser(name)
            pendingLogin = PendingLogin(id: id, user: user, uam: uam, challenge: challenge, version: version)
            var reply = Data(id.bigEndianBytes)
            reply.append(contentsOf: challenge)
            return AFPServerResponse(errorCode: AFPServerResultCode.authContinue.rawValue, payload: reply)

        case .dhcast128:
            // Verified against AppleShare Client 3.8.8/3.9.4 (uamc -4096 :: FUN_000007e2) &
            // ASIP 6.2.0 Login passthrough (1007f708):
            //   [0x12] | pstr(version) | pstr("DHCAST128") | pstr(user) | [evenPad] | Ma[16]
            let name: [UInt8], ma: [UInt8]
            do {
                name = try reader.pascal()
                reader.alignEven()
                ma = try reader.take(DHCAST128Auth.keyLength)
            } catch {
                return r(.paramErr)
            }
            let id = nextLoginID
            nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
            let user = await findUser(name)
            do {
                let (dhSession, replyPayload) = try DHCAST128Auth.createServerChallenge(clientMa: ma, id: id)
                pendingLogin = PendingLogin(
                    id: id,
                    user: user,
                    uam: .dhcast128,
                    challenge: [],
                    dhcastKey: dhSession.sessionKey,
                    dhcastNonce: dhSession.serverNonce,
                    version: version
                )
                return AFPServerResponse(errorCode: AFPServerResultCode.authContinue.rawValue, payload: replyPayload)
            } catch {
                return r(.paramErr)
            }
        }
    }

    func handleLoginCont(_ payload: Data) async -> AFPServerResponse {
        guard var pending = pendingLogin else { return r(.paramErr) }
        pendingLogin = nil
        defer {
            for index in pending.challenge.indices { pending.challenge[index] = 0 }
            pending.dhcastKey.zeroFill()
            pending.dhcastNonce.zeroFill()
        }

        var reader = AFPRequestReader(payload, at: 2)

        if pending.uam == .dhcast128 {
            // DHCAST128 Stage 2 (uamc -4096 :: FUN_000007e2):
            //   [0x13, 0x00] | ID(2) | CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] || password[64]) (80B)
            let id: UInt16, ciphertext: [UInt8]
            do {
                id = try reader.u16()
                ciphertext = try reader.take(DHCAST128Auth.loginStage2CiphertextLength)
            } catch {
                return r(.paramErr)
            }
            guard id == pending.id else { return loginFailed() }
            let dhSession = DHCAST128Auth.ServerSession(
                id: pending.id,
                sessionKey: pending.dhcastKey,
                serverNonce: pending.dhcastNonce
            )
            var candidatePwd: [UInt8]
            do {
                candidatePwd = try DHCAST128Auth.decryptClientLoginStage2(ciphertext: ciphertext, session: dhSession)
            } catch {
                return loginFailed()
            }
            defer { candidatePwd.zeroFill() }

            // Constant-time comparison padded to 64 bytes (full DHCAST128 password field width)
            let stored = Self.paddedPassword64(pending.user?.passwordBytes ?? Self.unknownUserPassword)
            let presented = Self.paddedPassword64(candidatePwd)
            let matches = Self.constantTimeEqual(stored, presented) && pending.user != nil
            guard matches, let user = pending.user else { return loginFailed() }
            return await completeLogin(user: user, version: pending.version)
        }

        let id: UInt16, answer: [UInt8]
        var clientRandom: [UInt8] = []
        do {
            id = try reader.u16()
            answer = try reader.take(8)
            if pending.uam == .twoWayRandnum { clientRandom = try reader.take(8) }
        } catch {
            return r(.paramErr)
        }
        guard id == pending.id else { return loginFailed() }
        let shift = pending.uam == .twoWayRandnum
        let key = Self.desKey(pending.user?.passwordBytes ?? Self.unknownUserPassword, shift: shift)
        guard let expected = try? DESEncryptor.encrypt(Data(pending.challenge), key: key) else { return r(.miscErr) }
        let matches = Self.constantTimeEqual([UInt8](expected), answer) && pending.user != nil
        guard matches, let user = pending.user else { return loginFailed() }
        if shift {
            guard let proof = try? DESEncryptor.encrypt(Data(clientRandom), key: key) else { return r(.miscErr) }
            let loginResult = await completeLogin(user: user, version: pending.version)
            if loginResult.errorCode == 0 {
                return .success(proof)
            }
            return AFPServerResponse(errorCode: loginResult.errorCode, payload: proof)
        }
        return await completeLogin(user: user, version: pending.version)
    }

    /// Handle `FPChangePassword` (`0x24` / `36`) across Cleartext, Randnum, and 2-round-trip DHCAST128.
    ///
    /// Spec & binary verification:
    /// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59; *AFP Version 2.1* pp. 4–5, 9–10, 28.
    /// - `ASIP 5.0.3` (`1006d158`), `ASIP 6.2.0` (`1007a9e8`, `10103fe4`), `ASIP 6.3.3` (`1007d014`):
    ///   - Requires AFP >= 2.0 (`AFPVersion 1.1` → `kFPCallNotSupported -5024`).
    ///   - Explicitly rejects `"2-Way Randnum exchange"` with `kFPBadUAM (-5002)`!
    ///   - Cleartext `UserAuthInfo` (16B): `oldPwd[8] || newPwd[8]`.
    ///   - Randnum `UserAuthInfo` (16B): `DES_ECB(unshifted(newPwd), oldPwd) || DES_ECB(unshifted(oldPwd), newPwd)`.
    /// - `AppleShare Client 3.8.8/3.9.4` (`uamc -4096 :: FUN_00000ba2 @ 0x0ba2`, `0x0d40..0x0d66`):
    ///   - DHCAST128 uses **2 round trips of command `0x24`**:
    ///     - RT 1 (`ID == 0`): `ID(0x0000)[2] || Ma[16]` → returns `-5001` + 50B `ID[2] || Mb[16] || enc[32]`.
    ///     - RT 2 (`ID != 0`): `ID[2] || CAST128-CBC(K, IV="LWallace", (nonce+1)[16] || newPwd[64] || oldPwd[64])`.
    func handleChangePassword(_ payload: Data) async -> AFPServerResponse {
        // Requires authenticated (or restricted password-change) non-guest session
        guard isLoggedIn || awaitingPasswordChange else { return r(.userNotAuth) }
        guard !isGuest else { return r(.accessDenied) }
        guard config.supportsPasswordChange else { return r(.callNotSupported) }
        // AFP 1.1 does not support FPChangePassword (ASIP 6.2.0 @ 1007a9e8)
        guard !negotiatedVersion.contains("1.1") else { return r(.callNotSupported) }

        var reader = AFPRequestReader(payload, at: 2)
        let uamName: String, userNameBytes: [UInt8]
        do {
            uamName = try reader.string()
            reader.alignEven()
            userNameBytes = try reader.pascal()
            guard !userNameBytes.isEmpty, userNameBytes.count <= 31 else {
                return r(.paramErr)
            }
            reader.alignEven()
        } catch {
            return r(.paramErr)
        }

        // ASIP 5.0.3/6.2.0/6.3.3 explicitly reject "2-Way Randnum exchange" with kFPBadUAM (-5002);
        // authentic clients fall back to "Randnum Exchange" (unshifted DES).
        guard let uam = AFPServerUAM(name: uamName), uam != .twoWayRandnum, uam != .guest else {
            return r(.badUAM)
        }
        let advertised = config.advertisedUAMs.compactMap(AFPServerUAM.init(name:))
        let uamAllowed: Bool = {
            if advertised.contains(uam) { return true }
            // Allow "Randnum Exchange" fallback when server advertised "2-Way Randnum exchange"
            if uam == .randnum && advertised.contains(.twoWayRandnum) { return true }
            return false
        }()
        guard uamAllowed else { return r(.badUAM) }

        // Look up target user via MacRoman FastRelString and ensure caller only changes their own password
        guard let targetUser = await findUser(userNameBytes) else {
            return r(.paramErr)
        }
        guard let currentUser = username, MacRomanFastRelString.equal(currentUser, targetUser.username) else {
            return r(.userNotAuth)
        }

        var newPasswordBytes: [UInt8] = []
        defer { newPasswordBytes.zeroFill() }

        switch uam {
        case .cleartext:
            // Cleartext: exactly 16 bytes = oldPwd[8] || newPwd[8]
            guard reader.remaining == 16 else { return r(.paramErr) }
            var oldPwd: [UInt8], newPwdBlock: [UInt8]
            do {
                oldPwd = try reader.take(8)
                newPwdBlock = try reader.take(8)
            } catch {
                return r(.paramErr)
            }
            defer {
                oldPwd.zeroFill()
                newPwdBlock.zeroFill()
            }
            let stored = Self.paddedPassword(targetUser.passwordBytes)
            guard Self.constantTimeEqual(stored, oldPwd) else { return r(.userNotAuth) }
            newPasswordBytes = Self.unpaddedPassword(newPwdBlock)

        case .randnum:
            // Randnum (unshifted DES keys, Inside AppleTalk p. 13-58 & RandnumUAM.pef FUN_10000114(..., 1)):
            //   block0 = DES_ECB(key=unshifted(newPwd), oldPwd[8])
            //   block1 = DES_ECB(key=unshifted(oldPwd), newPwd[8])
            guard reader.remaining == 16 else { return r(.paramErr) }
            let encOld: [UInt8], encNew: [UInt8]
            do {
                encOld = try reader.take(8)
                encNew = try reader.take(8)
            } catch {
                return r(.paramErr)
            }
            let storedOld = Self.paddedPassword(targetUser.passwordBytes)
            let oldKey = Data(storedOld)
            guard var recoveredNewBlock = try? [UInt8](DESEncryptor.decrypt(Data(encNew), key: oldKey)) else {
                return r(.miscErr)
            }
            defer { recoveredNewBlock.zeroFill() }

            let newKey = Data(recoveredNewBlock)
            guard var recoveredOldBlock = try? [UInt8](DESEncryptor.decrypt(Data(encOld), key: newKey)) else {
                return r(.miscErr)
            }
            defer { recoveredOldBlock.zeroFill() }

            guard Self.constantTimeEqual(recoveredOldBlock, storedOld) else {
                return r(.userNotAuth)
            }
            newPasswordBytes = Self.unpaddedPassword(recoveredNewBlock)

        case .dhcast128:
            // 2-round-trip DHCAST128 FPChangePassword (uamc -4096 :: FUN_00000ba2):
            //   RT 1: ID == 0x0000 || Ma[16] (18B) -> -5001 + 50B (ID[2] || Mb[16] || enc[32])
            //   RT 2: ID != 0x0000 || ciphertext[144] (146B) -> (nonce+1)[16] || newPwd[64] || oldPwd[64]
            let contID: UInt16
            do {
                contID = try reader.u16()
            } catch {
                return r(.paramErr)
            }

            if contID == 0 {
                // Round-Trip 1: key exchange
                guard reader.remaining == DHCAST128Auth.keyLength else { return r(.paramErr) }
                let ma: [UInt8]
                do {
                    ma = try reader.take(DHCAST128Auth.keyLength)
                } catch {
                    return r(.paramErr)
                }
                pendingPasswordChange?.zeroFill()
                pendingPasswordChange = nil
                let id = nextLoginID
                nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
                do {
                    let (dhSession, replyPayload) = try DHCAST128Auth.createServerChallenge(clientMa: ma, id: id)
                    pendingPasswordChange = PendingPasswordChange(
                        id: id,
                        user: targetUser,
                        sessionKey: dhSession.sessionKey,
                        serverNonce: dhSession.serverNonce
                    )
                    return AFPServerResponse(errorCode: AFPServerResultCode.authContinue.rawValue, payload: replyPayload)
                } catch {
                    return r(.paramErr)
                }
            } else {
                // Round-Trip 2: decrypt (nonce+1)[16] || newPwd[64] || oldPwd[64]
                guard var pending = pendingPasswordChange else { return r(.paramErr) }
                pendingPasswordChange = nil
                defer { pending.zeroFill() }
                guard contID == pending.id,
                      MacRomanFastRelString.equal(pending.user.username, targetUser.username) else {
                    return r(.userNotAuth)
                }
                guard reader.remaining == DHCAST128Auth.changePasswordStage2CiphertextLength else {
                    return r(.paramErr)
                }
                let ciphertext: [UInt8]
                do {
                    ciphertext = try reader.take(DHCAST128Auth.changePasswordStage2CiphertextLength)
                } catch {
                    return r(.paramErr)
                }
                let dhSession = DHCAST128Auth.ServerSession(
                    id: pending.id,
                    sessionKey: pending.sessionKey,
                    serverNonce: pending.serverNonce
                )
                var decryptedNew: [UInt8]
                var decryptedOld: [UInt8]
                do {
                    (decryptedNew, decryptedOld) = try DHCAST128Auth.decryptClientChangePasswordStage2(
                        ciphertext: ciphertext,
                        session: dhSession
                    )
                } catch {
                    return r(.userNotAuth)
                }
                defer {
                    decryptedNew.zeroFill()
                    decryptedOld.zeroFill()
                }
                let stored64 = Self.paddedPassword64(targetUser.passwordBytes)
                let presentedOld64 = Self.paddedPassword64(decryptedOld)
                guard Self.constantTimeEqual(stored64, presentedOld64) else {
                    return r(.userNotAuth)
                }
                newPasswordBytes = decryptedNew
            }

        case .guest, .twoWayRandnum:
            return r(.badUAM)
        }

        // Enforce password change policies (ASIP 6.2.0 ChangePassword__6FPUser @ 10103fe4 & AFP 2.1 pp. 9–10)
        guard targetUser.canChangePassword else {
            return r(.accessDenied) // -5000 (OAMErrPasswordChangeDisabled)
        }
        if config.minimumPasswordLength > 0 && newPasswordBytes.count < config.minimumPasswordLength {
            return r(.pwdTooShortErr) // -5041
        }
        let forbidSame = config.disallowSamePassword || targetUser.passwordExpired || targetUser.passwordNeedsChange || awaitingPasswordChange
        if forbidSame && Self.constantTimeEqual(Self.paddedPassword64(newPasswordBytes), Self.paddedPassword64(targetUser.passwordBytes)) {
            return r(.pwdSameErr) // -5040
        }

        // Persist password update
        do {
            if let store = config.userStore {
                try await store.updatePassword(username: targetUser.username, newPasswordBytes: newPasswordBytes)
            } else if let handler = config.passwordChangeHandler {
                try await handler(targetUser.username, newPasswordBytes)
                shared.updateUserPassword(
                    username: targetUser.username,
                    newPasswordBytes: newPasswordBytes,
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
        }
        logger.info("Session \(id): password changed successfully")
        return .success()
    }

    /// UserNotAuth for a wrong password or an unknown user alike (the spec
    /// answers ParamErr for an unknown user; this server does not tell the
    /// two apart). The ASP session stays open: the AFP session simply is not
    /// established, and the workstation may try again.
    func loginFailed() -> AFPServerResponse {
        loginFailures += 1
        loginThrottle.failed(session.clientThrottleKey)
        logger.info("Login failed (session \(id))")
        return r(.userNotAuth)
    }

    /// Finalize authentication, reset `loginFailures = 0` (`ASIP 6.2.0 Login @ 1007f708`),
    /// and check whether the user must change an expired / too-short / flagged password
    /// (entering AFP 2.1 p. 9 restricted password-change state and returning `-5042`/`-5045`/`-5041`).
    func completeLogin(user: AFPServerUser?, version: String) async -> AFPServerResponse {
        loginFailures = 0
        isGuest = user == nil
        username = user?.username ?? "guest"
        negotiatedVersion = version
        if let user {
            let all = await allUsers()
            if let index = all.firstIndex(where: { MacRomanFastRelString.equal($0.username, user.username) }) {
                // AFP 2.1: 0 is the guest, 1 the administrator.
                userID = UInt32(index) + 2
            } else {
                userID = 2
            }
            // AFP 2.1 p. 9 & AppleShare 3.8.8 PACK -4096 @ 0x0c62: check forced password-change flags
            // when server supports FPChangePassword and AFP >= 2.1.
            if config.supportsPasswordChange && isAFP21 {
                if user.passwordExpired {
                    isLoggedIn = false
                    awaitingPasswordChange = true
                    logger.info("Session \(id): user password expired; entering restricted FPChangePassword state")
                    return r(.pwdExpiredErr)
                }
                if user.passwordNeedsChange {
                    isLoggedIn = false
                    awaitingPasswordChange = true
                    logger.info("Session \(id): user password needs change; entering restricted FPChangePassword state")
                    return r(.pwdNeedsChangeErr)
                }
                if config.minimumPasswordLength > 0 && user.passwordBytes.count < config.minimumPasswordLength {
                    isLoggedIn = false
                    awaitingPasswordChange = true
                    logger.info("Session \(id): user password too short; entering restricted FPChangePassword state")
                    return r(.pwdTooShortErr)
                }
            }
        } else {
            userID = 0
        }
        isLoggedIn = true
        awaitingPasswordChange = false
        logger.info("Session \(id): logged in as \(isGuest ? "guest" : "a registered user")")
        return .success()
    }

    func allUsers() async -> [AFPServerUser] {
        if let store = config.userStore {
            return await store.allUsers()
        }
        return shared.users(fallback: config.users)
    }

    /// Look up a user by MacRoman username bytes using authentic ASIP 6.2.0 `FastRelString` (`s1[0x2904c]`).
    func findUser(_ name: [UInt8]) async -> AFPServerUser? {
        if let store = config.userStore {
            return await store.findUser(macRomanName: name)
        }
        let wanted = MacRomanCodec.decode(name) ?? String(decoding: name, as: UTF8.self)
        return shared.users(fallback: config.users).first { MacRomanFastRelString.equal($0.username, wanted) }
    }

    /// Compared against when the user is unknown, so the work done is the same.
    static let unknownUserPassword: [UInt8] = [0xA5, 0x5A, 0xC3, 0x3C, 0x96, 0x69, 0x0F, 0xF0]

    static func paddedPassword(_ password: [UInt8]) -> [UInt8] {
        var bytes = Array(password.prefix(8))
        while bytes.count < 8 { bytes.append(0) }
        return bytes
    }

    /// Zero-pad a password to 64 bytes for constant-time DHCAST128 password comparisons.
    static func paddedPassword64(_ password: [UInt8]) -> [UInt8] {
        var bytes = Array(password.prefix(DHXConstants.dhcast128PasswordLength))
        while bytes.count < DHXConstants.dhcast128PasswordLength { bytes.append(0) }
        return bytes
    }

    /// Strip trailing NUL bytes from a fixed-width AFP password block.
    static func unpaddedPassword(_ block: [UInt8]) -> [UInt8] {
        let end = block.firstIndex(of: 0) ?? block.count
        return Array(block[0..<end])
    }

    /// The DES key: the password, null-padded to 8 bytes; for 2-Way
    /// Randnum each byte shifted left one bit (AFP 2.1).
    static func desKey(_ password: [UInt8], shift: Bool) -> Data {
        Data(paddedPassword(password).map { shift ? $0 << 1 : $0 })
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    func handleGetUserInfo(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        let bitmap: UInt16
        do {
            let flags = try reader.u8()
            if flags & 0x01 == 0 {
                let other = try reader.u32()
                guard other == userID else { return r(.itemNotFound) }
            }
            bitmap = try reader.u16()
        } catch {
            return r(.paramErr)
        }
        guard bitmap & ~0x0003 == 0 else { return r(.bitmapErr) }
        var response = Data(bitmap.bigEndianBytes)
        if bitmap & 0x0001 != 0 { response.append(contentsOf: (isGuest ? UInt32(0xFFFF_FFFF) : userID).bigEndianBytes) }
        if bitmap & 0x0002 != 0 { response.append(contentsOf: UInt32(0xFFFF_FFFF).bigEndianBytes) }
        return .success(response)
    }

    /// FPMapID: subfunction 1 user ID → name, 2 group ID → name.
    func handleMapID(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        guard let function = try? reader.u8(), let mapID = try? reader.u32() else { return r(.paramErr) }
        switch function {
        case 1:
            if mapID == 0 { return .success(Data([0])) }
            let users = await allUsers()
            let index = Int(mapID) - 2
            guard index >= 0, index < users.count else { return r(.itemNotFound) }
            let name = MacRomanCodec.encodeWithReplacement(users[index].username).prefix(31)
            return .success(Data([UInt8(name.count)]) + name)
        case 2:
            return mapID == 0 ? .success(Data([0])) : r(.itemNotFound)
        default:
            return r(.paramErr)
        }
    }

    /// FPMapName: subfunction 3 user name → ID, 4 group name → ID.
    func handleMapName(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        guard let function = try? reader.u8(), let name = try? reader.pascal() else { return r(.paramErr) }
        switch function {
        case 3:
            if name.isEmpty { return .success(Data(UInt32(0).bigEndianBytes)) }
            let users = await allUsers()
            guard let user = await findUser(name),
                  let index = users.firstIndex(where: { MacRomanFastRelString.equal($0.username, user.username) }) else {
                return r(.itemNotFound)
            }
            return .success(Data((UInt32(index) + 2).bigEndianBytes))
        case 4:
            return name.isEmpty ? .success(Data(UInt32(0).bigEndianBytes)) : r(.itemNotFound)
        default:
            return r(.paramErr)
        }
    }

    // MARK: - Server message

    /// FPGetSrvrMsg (AFP 2.1): message type 0 login, 1 server; bitmap bit 0
    /// asks for the message string (at most 199 bytes).
    func handleGetServerMessage(_ payload: Data) async -> AFPServerResponse {
        guard isAFP21 else { return r(.callNotSupported) }
        var reader = AFPRequestReader(payload, at: 2)
        guard let type = try? reader.u16(), let bitmap = try? reader.u16() else { return r(.paramErr) }
        guard bitmap & ~0x0001 == 0 else { return r(.bitmapErr) }
        guard type <= 1 else { return r(.paramErr) }
        var response = Data(type.bigEndianBytes)
        response.append(contentsOf: bitmap.bigEndianBytes)
        if bitmap & 0x0001 != 0 {
            let text = type == 1 ? shared.serverMessage : shared.loginMessage
            let bytes = MacRomanCodec.encodeWithReplacement(text).prefix(199)
            response.append(UInt8(bytes.count))
            response.append(bytes)
        }
        return .success(response)
    }

    // MARK: - Volumes

    /// FPSetVolParms: only the backup date may be set. Volumes keep no
    /// backup date, so the call is accepted and kept nowhere.
    func handleSetVolParms(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let volumeID = try? reader.u16(), let bitmap = try? reader.u16(), (try? reader.u32()) != nil else {
            return r(.paramErr)
        }
        guard let volume = openVolumes[volumeID] else { return r(.paramErr) }
        guard bitmap == 0x0010 else { return r(.bitmapErr) }
        return isReadOnly(volume) ? r(.volLocked) : .success()
    }

    // MARK: - Desktop database

    func desktopVolume(_ ref: UInt16) -> AFPServerVolume? {
        guard let volumeID = desktopRefs[ref] else { return nil }
        return openVolumes[volumeID]
    }

    /// Runs `body` on the volume's own Desktop database storage; if that
    /// declines (callNotSupported) or there is none, on the server's
    /// in-memory one.
    func withDesktop<T>(_ volume: AFPServerVolume, _ body: (any AFPDesktopDatabase) async throws -> T) async throws -> T {
        if let own = volume.desktopDatabase {
            do {
                return try await body(own)
            } catch let error as AFPVolumeError where error.resultCode == AFPServerResultCode.callNotSupported.rawValue {
                logger.debug("Desktop database storage declined; using the in-memory one")
            }
        }
        return try await body(shared.fallbackDesktop(for: volume.volumeID))
    }

    /// FPOpenDT always succeeds on an open volume: a Finder that cannot open
    /// it falls back to an invisible Desktop file in the volume root.
    func handleOpenDT(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let volumeID = try? reader.u16(), openVolumes[volumeID] != nil else { return r(.paramErr) }
        // AFP 2.1: the DTRefNum is the volume ID.
        desktopRefs[volumeID] = volumeID
        return .success(Data(volumeID.bigEndianBytes))
    }

    func handleCloseDT(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), desktopRefs.removeValue(forKey: ref) != nil else { return r(.paramErr) }
        return .success()
    }

    func handleGetIcon(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let type = try? reader.u32(),
              let iconType = try? reader.u8(), (try? reader.u8()) != nil, let length = try? reader.u16() else {
            return r(.paramErr)
        }
        // ASIP 6.2.0 GetIcon @ 1007e958: rejects signed negative (short)length < 0 (length > 32767) with kFPParamErr
        guard Int16(bitPattern: length) >= 0 else { return r(.paramErr) }
        guard let volume = desktopVolume(ref) else { return r(.paramErr) }
        do {
            guard let icon = try await withDesktop(volume, { try await $0.icon(creator: creator, fileType: type, iconType: iconType) }) else {
                return r(.itemNotFound)
            }
            return .success(icon.bitmap.prefix(Int(length)))
        } catch {
            return failure(error)
        }
    }

    func handleGetIconInfo(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let index = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let volume = desktopVolume(ref) else { return r(.paramErr) }
        // ASIP 6.2.0 GetIconInfo @ 1007eb14: rejects (short)index < 1 with kFPItemNotFound (-5012)
        guard Int16(bitPattern: index) >= 1 else { return r(.itemNotFound) }
        do {
            guard let info = try await withDesktop(volume, { try await $0.iconInfo(creator: creator, index: index) }) else {
                return r(.itemNotFound)
            }
            var response = Data(info.tag.bigEndianBytes)
            response.append(contentsOf: info.fileType.bigEndianBytes)
            response.append(info.iconType)
            response.append(0)
            response.append(contentsOf: info.size.bigEndianBytes)
            return .success(response)
        } catch {
            return failure(error)
        }
    }

    /// FPAddIcon: the 20-byte command block; the bitmap arrives as the ASP/DSI Write data.
    ///
    /// Verified against `ASIP 6.2.0 AddIcon @ 10079a28`:
    /// - Enforces `size <= 1024` (`0x400`) → else `kFPParamErr (-5019)`
    /// - Enforces `size >= 1` → else `kFPIconTypeErr (-5030)`
    /// - Enforces `size == dataSize` → else `kFPParamErr (-5019)`
    func handleAddIcon(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let type = try? reader.u32(),
              let iconType = try? reader.u8(), (try? reader.u8()) != nil, let tag = try? reader.u32(),
              let size = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let volume = desktopVolume(ref) else { return r(.paramErr) }
        guard size >= 1 else { return r(.iconTypeErr) }
        guard Int(size) <= AFPDesktopLimits.maxIconBytes, let bitmap = writeData, bitmap.count == Int(size) else {
            return r(.paramErr)
        }
        if isReadOnly(volume) { return r(.accessDenied) }
        do {
            try await withDesktop(volume) {
                try await $0.addIcon(creator: creator, fileType: type, iconType: iconType, icon: AFPDesktopIcon(tag: tag, bitmap: bitmap))
            }
            return .success()
        } catch {
            return failure(error)
        }
    }

    /// The volume and directory a Desktop call names (DTRefNum, Directory ID).
    func desktopTarget(_ reader: inout AFPRequestReader) throws -> (AFPServerVolume, UInt32, String) {
        let ref = try reader.u16()
        let directoryID = try reader.u32()
        guard let volume = desktopVolume(ref) else { throw AFPVolumeError(.paramErr) }
        return (volume, directoryID, "")
    }

    /// The object (directory ID, pathname) names, as its own parameters.
    func lookUp(_ volume: AFPServerVolume, _ directoryID: UInt32, _ pathname: AFPPathname) async throws -> ServerFileInfo {
        let (directory, name) = try await resolve(volume, directoryID, pathname)
        return try await volume.getFileDirParams(directoryID: directory, path: name)
    }

    func handleAddAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (volume, directoryID, _) = try desktopTarget(&reader)
            let creator = try reader.u32()
            let tag = try reader.u32()
            let path = try reader.pathname()
            if isReadOnly(volume) { return r(.accessDenied) }
            let file = try await lookUp(volume, directoryID, path)
            guard !file.isDirectory else { return r(.objectTypeErr) }
            try await withDesktop(volume) {
                try await $0.addAPPL(creator: creator, mapping: AFPApplMapping(directoryID: file.parentDirectoryID, name: file.name, tag: tag))
            }
            return .success()
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleRemoveAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (volume, directoryID, _) = try desktopTarget(&reader)
            let creator = try reader.u32()
            let path = try reader.pathname()
            if isReadOnly(volume) { return r(.accessDenied) }
            let file = try await lookUp(volume, directoryID, path)
            let removed = try await withDesktop(volume) {
                try await $0.removeAPPL(creator: creator, directoryID: file.parentDirectoryID, name: file.name)
            }
            return removed ? .success() : r(.itemNotFound)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    /// FPGetAPPL: index 0 returns the first/most-recent mapping; index >= 1 enumerates;
    /// signed negative `(short)index < 0` (i.e. `index > 32767`) returns `kFPItemNotFound (-5012)`
    /// (`ASIP 6.2.0 GetAPPL @ 1007d6fc`).
    func handleGetAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let index = try? reader.u16(),
              let bitmap = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let volume = desktopVolume(ref) else { return r(.paramErr) }
        guard bitmap & ~Self.fileBitmapBits == 0 else { return r(.bitmapErr) }
        // ASIP 6.2.0 GetAPPL @ 1007d6fc: rejects signed negative (short)index < 0 with kFPItemNotFound
        guard Int16(bitPattern: index) >= 0 else { return r(.itemNotFound) }
        do {
            guard let mapping = try await withDesktop(volume, { try await $0.appl(creator: creator, index: max(1, index)) }) else {
                return r(.itemNotFound)
            }
            guard let file = try? await volume.getFileDirParams(directoryID: mapping.directoryID, path: mapping.name),
                  !file.isDirectory else {
                return r(.itemNotFound)
            }
            var response = Data(bitmap.bigEndianBytes)
            response.append(contentsOf: mapping.tag.bigEndianBytes)
            response.append(fileParameters(item: file, bitmap: bitmap))
            return .success(response)
        } catch {
            return failure(error)
        }
    }

    /// The file bitmap bits this server returns (0-10).
    static let fileBitmapBits: UInt16 = 0x07FF

    func handleAddComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (volume, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname()
            reader.alignEven()
            let comment = try reader.pascal()
            if isReadOnly(volume) { return r(.accessDenied) }
            let node = try await lookUp(volume, directoryID, path)
            _ = try await withDesktop(volume) {
                try await $0.setComment(nodeID: node.nodeID, comment: Data(comment.prefix(AFPDesktopLimits.maxCommentLength)))
            }
            return .success()
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleRemoveComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (volume, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname()
            if isReadOnly(volume) { return r(.accessDenied) }
            let node = try await lookUp(volume, directoryID, path)
            let existed = try await withDesktop(volume) { try await $0.setComment(nodeID: node.nodeID, comment: nil) }
            return existed ? .success() : r(.itemNotFound)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleGetComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (volume, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname()
            let node = try await lookUp(volume, directoryID, path)
            guard let comment = try await withDesktop(volume, { try await $0.comment(nodeID: node.nodeID) }) else {
                return r(.itemNotFound)
            }
            let bytes = comment.prefix(AFPDesktopLimits.maxCommentLength)
            return .success(Data([UInt8(bytes.count)]) + bytes)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    // MARK: - Move and copy

    /// FPMoveAndRename: volume, source directory, destination directory,
    /// source path, destination path (the new parent), new name (empty:
    /// keep the name).
    func handleMoveAndRename(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let volumeID = try reader.u16()
            let sourceDir = try reader.u32()
            let destinationDir = try reader.u32()
            let sourcePath = try reader.pathname()
            let destinationPath = try reader.pathname()
            let newName = try reader.newName()
            if sourcePath.ascendsPastRoot(from: sourceDir) || destinationPath.ascendsPastRoot(from: destinationDir) { return r(.paramErr) }
            guard let volume = openVolumes[volumeID] else { return r(.paramErr) }
            if isReadOnly(volume) { return r(.volLocked) }
            let (sourceParent, sourceName) = try await resolve(volume, sourceDir, sourcePath)
            guard !sourceName.isEmpty || sourceParent != 2 else { return r(.cantMove) }  // the root
            let destination = try await lookUp(volume, destinationDir, destinationPath)
            guard destination.isDirectory else { return r(.objectTypeErr) }
            try await volume.move(directoryID: sourceParent, path: sourceName, to: destination.nodeID, newName: newName)
            return .success()
        } catch {
            return failure(error)
        }
    }

    /// FPCopyFile: copies a file's data and resource forks, Finder info and
    /// dates, within one volume or between two this session has open (the
    /// destination writable by this session), through the volumes'
    /// ordinary calls, if the destination reports room for it.
    func handleCopyFile(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let sourceVolumeID = try reader.u16()
            let sourceDir = try reader.u32()
            let destinationVolumeID = try reader.u16()
            let destinationDir = try reader.u32()
            let sourcePath = try reader.pathname()
            let destinationPath = try reader.pathname()
            let newName = try reader.newName()
            if sourcePath.ascendsPastRoot(from: sourceDir) || destinationPath.ascendsPastRoot(from: destinationDir) { return r(.paramErr) }
            guard let source = openVolumes[sourceVolumeID], let destination = openVolumes[destinationVolumeID] else {
                return r(.paramErr)
            }
            if isReadOnly(destination) { return r(.volLocked) }
            let file = try await lookUp(source, sourceDir, sourcePath)
            guard !file.isDirectory else { return r(.objectTypeErr) }
            // CopyProtect (bit 10) files may not be copied.
            if file.attributes & 0x0400 != 0 { return r(.accessDenied) }
            let parent = try await lookUp(destination, destinationDir, destinationPath)
            guard parent.isDirectory else { return r(.objectTypeErr) }
            let needed = UInt64(max(0, file.dataForkLength)) + UInt64(max(0, file.resourceForkLength))
            guard try await destination.getVolumeInfo().freeBytes >= needed else { return r(.diskFull) }
            let name = newName ?? file.name
            try await destination.createFile(directoryID: parent.nodeID, name: name)
            for resource in [false, true] {
                try await copyFork(from: source, file: file, resource: resource, to: destination, parent: parent.nodeID, name: name)
            }
            var params = SettableFileDirParams()
            params.bitmap = SettableFileDirParams.creationDateBit | SettableFileDirParams.modificationDateBit
                | SettableFileDirParams.finderInfoBit
            params.creationDate = file.creationDate
            params.modificationDate = file.modificationDate
            params.finderInfo = file.finderInfo
            try await destination.setFileDirParams(directoryID: parent.nodeID, path: name, params: params)
            return .success()
        } catch {
            return failure(error)
        }
    }

    private func copyFork(
        from source: AFPServerVolume, file: ServerFileInfo, resource: Bool, to destination: AFPServerVolume,
        parent: UInt32, name: String
    ) async throws {
        let length = resource ? file.resourceForkLength : file.dataForkLength
        guard length > 0 else { return }
        let input = try await source.openFork(directoryID: file.parentDirectoryID, path: file.name, resourceFork: resource, accessMode: 0x0001)
        let output: ForkHandle
        do {
            output = try await destination.openFork(directoryID: parent, path: name, resourceFork: resource, accessMode: 0x0003)
        } catch {
            try? await input.close(reason: .cleanup)
            throw error
        }
        // Both forks are closed (awaited, in order) before the reply, so no
        // host call of this command lands after it.
        var failure: (any Error)?
        do {
            var offset: Int64 = 0
            let chunk: Int32 = 64 * 1024
            while offset < length {
                let data = try await input.read(offset: offset, length: chunk)
                if data.isEmpty { break }
                _ = try await output.write(offset: offset, data: data)
                offset += Int64(data.count)
            }
        } catch {
            failure = error
        }
        // A close the volume refused fails the copy (the data may not have
        // reached storage), after both closes were tried.
        do { try await input.close(reason: .client) } catch { failure = failure ?? error }
        do { try await output.close(reason: failure == nil ? .client : .cleanup) } catch { failure = failure ?? error }
        if let failure { throw failure }
    }

    // MARK: - Parameters

    /// File parameters in bitmap order, without the File/Dir flag; name
    /// offsets are measured from the start of these parameters.
    func fileParameters(item: ServerFileInfo, bitmap: UInt16) -> Data {
        var params = Data()
        if bitmap & 0x0001 != 0 { params.append(contentsOf: item.attributes.bigEndianBytes) }
        if bitmap & 0x0002 != 0 { params.append(contentsOf: item.parentDirectoryID.bigEndianBytes) }
        if bitmap & 0x0004 != 0 { params.append(contentsOf: item.creationDate.bigEndianBytes) }
        if bitmap & 0x0008 != 0 { params.append(contentsOf: item.modificationDate.bigEndianBytes) }
        if bitmap & 0x0010 != 0 { params.append(contentsOf: UInt32(0x8000_0000).bigEndianBytes) }
        if bitmap & 0x0020 != 0 { params.append(Self.finderInfo32(item.finderInfo)) }
        var longNameAt: Int?
        var shortNameAt: Int?
        if bitmap & 0x0040 != 0 { longNameAt = params.count; params.append(contentsOf: [0, 0]) }
        if bitmap & 0x0080 != 0 { shortNameAt = params.count; params.append(contentsOf: [0, 0]) }
        if bitmap & 0x0100 != 0 { params.append(contentsOf: item.nodeID.bigEndianBytes) }
        if bitmap & 0x0200 != 0 { params.append(contentsOf: Self.forkLength(item.dataForkLength).bigEndianBytes) }
        if bitmap & 0x0400 != 0 { params.append(contentsOf: Self.forkLength(item.resourceForkLength).bigEndianBytes) }
        let name = MacRomanCodec.encodeWithReplacement(item.name)
        for (at, limit) in [(longNameAt, 31), (shortNameAt, 12)] {
            guard let at else { continue }
            let offset = UInt16(params.count)
            params[params.startIndex + at] = UInt8(offset >> 8)
            params[params.startIndex + at + 1] = UInt8(offset & 0xFF)
            let bytes = name.prefix(limit)
            params.append(UInt8(bytes.count))
            params.append(bytes)
        }
        return params
    }

    static func finderInfo32(_ info: Data) -> Data {
        var bytes = Data(info.prefix(32))
        if bytes.count < 32 { bytes.append(Data(count: 32 - bytes.count)) }
        return bytes
    }

    /// AFP 2.x fork lengths are 4 bytes; offsets are signed, so lengths
    /// clamp to 2^31 - 1.
    static func forkLength(_ length: Int64) -> UInt32 {
        UInt32(clamping: min(max(0, length), Int64(Int32.max)))
    }

    /// FPGetVolParms bytes free/total: 4 bytes in AFP 2.x. The spec calls
    /// them unsigned, and System 7 is reported to read them as signed, so
    /// both clamp to 2^31 - 1. Free space is kept as far as it fits (a
    /// Finder checks it before copying); the space used (total - free) is
    /// kept as far as it then fits; total = free + used.
    public static func volumeSizes(free: UInt64, total: UInt64) -> (free: UInt32, total: UInt32) {
        let cap = UInt64(Int32.max)
        let total = max(total, free)
        let shownFree = min(free, cap)
        let shownUsed = min(total - free, cap - shownFree)
        return (UInt32(shownFree), UInt32(shownFree + shownUsed))
    }
}
