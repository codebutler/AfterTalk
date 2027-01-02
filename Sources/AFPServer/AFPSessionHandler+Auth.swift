// AFPSessionHandler+Auth.swift
// AFPServer
//
// Authentication, session login/logout, user info,
// server parameters, and server message commands (Inside AppleTalk ch. 13 & AFP 2.1).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

extension AFPSessionHandler {
    /// Failed logins one session may make before its logins are refused.
    static let maxLoginFailuresPerSession = 5

    /// The only calls an unauthenticated session may make (`FPGetSrvrInfo` 0x0F
    /// normally travels via ASP/DSI GetStatus, but clients may also invoke it in-session).
    static let preLoginCommands: Set<UInt8> = [0x0F, 0x12, 0x13, 0x3F]

    // MARK: - Login & Logout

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

        guard let parsedVersion = AFPServerProtocolVersion(wireString: version) else {
            return r(.badVersNum)
        }
        // Per Apple's AFP 3.x specification, AFP 3.0/3.1/3.2 run exclusively over TCP/DSI.
        if parsedVersion.isAFP3 && !session.supportsAFP3 {
            return r(.badVersNum)
        }
        guard !isLoggedIn else { return r(.miscErr) }  // "User is already authenticated"
        guard !shared.isGoingDown else { return r(.serverGoingDown) }
        // Only a UAM this server advertised (FPGetSrvrInfo) for this session's origin and transport
        // (Netatalk #3280 per-transport UAM policy; verified P2P peers remain permitted Guest login).
        let origin = loginOrigin
        let transportKind = session.transportKind
        guard let uam = AFPServerUAM(name: uamName),
              config.advertisedUAMs(for: origin, transport: transportKind).contains(where: { AFPServerUAM(name: $0) == uam }) else {
            return r(.badUAM)
        }
        // Inside AppleTalk Ch. 13 pp. 13-29–13-30 & AFP 2.1 pp. 3–5: AFP 1.1 only defines
        // "No User Authent", "Cleartxt Passwrd", and "Randnum Exchange".
        if parsedVersion == .afp11 && (uam == .twoWayRandnum || uam == .dhcast128 || uam == .dhx2) {
            return r(.badUAM)
        }
        pendingLogin?.zeroFill()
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
            let matches = constantTimeEqual(stored, password) && user != nil
            guard matches, let user else { return loginFailed() }
            return await completeLogin(user: user, version: version)

        case .randnum, .twoWayRandnum:
            let name: [UInt8]
            do {
                name = try reader.pascal()
            } catch {
                return r(.paramErr)
            }
            return await startRandnumLogin(name: name, uam: uam, version: version, utf8Name: parsedVersion.isAFP3)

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
            return await startDHCAST128Login(name: name, ma: ma, version: version, utf8Name: parsedVersion.isAFP3)

        case .dhx2:
            // AFP 2.2 / 3.x DHX2 over FPLogin (0x12):
            //   [0x12] | pstr(version) | pstr("DHX2") | pstr(user) | [evenPad]
            let name: [UInt8]
            do {
                name = try reader.pascal()
            } catch {
                return r(.paramErr)
            }
            return await startDHX2Login(name: name, version: version, utf8Name: parsedVersion.isAFP3)
        }
    }

    /// Handle `FPLoginExt` (`0x3F` / `63`; *Apple Filing Protocol Reference*, AFP 3.0+).
    ///
    /// Wire request layout:
    /// - Byte 0: `0x3F` (`FPLoginExt`)
    /// - Byte 1: `Pad` (`0x00`)
    /// - Bytes 2..3: `Flags` (`UInt16` BE, `0x0000`)
    /// - `AFPVersion`: Pascal string (must be AFP 3.0+: `"AFPX03"`, `"AFP3.1"`, `"AFP3.2"`)
    /// - `UAM`: Pascal string
    /// - `UserName`: Typed string (`type 3`: `UInt16 BE len + UTF-8`, no 4B hint; or type 1/2 Pascal)
    /// - `PathName`: Typed string (directory service name, typically empty `[0x03, 0x00, 0x00]`)
    /// - `[evenPad] + UserAuthInfo`: UAM-specific authentication payload
    ///
    /// Preserves verified P2P peer Guest (`"No User Authent"`) bypass identically to `FPLogin`.
    func handleLoginExt(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        let version: String, uamName: String
        let userNameTyped: (type: UInt8, bytes: [UInt8])
        do {
            _ = try reader.u16() // Flags (reserved = 0x0000)
            version = try reader.string()
            uamName = try reader.string()
            userNameTyped = try reader.typedLoginName()
            _ = try reader.typedLoginName() // PathName (optional directory service name)
        } catch {
            return r(.paramErr)
        }
        logger.debug("LoginExt: version='\(version)' UAM='\(uamName)'")

        guard let parsedVersion = AFPServerProtocolVersion(wireString: version),
              parsedVersion.isAFP3,
              session.supportsAFP3 else {
            return r(.badVersNum)
        }
        guard !isLoggedIn else { return r(.miscErr) }
        guard !shared.isGoingDown else { return r(.serverGoingDown) }

        // Enforce per-origin & per-transport UAM policy (Netatalk #3280; honors verified P2P peer Guest bypass).
        let origin = loginOrigin
        let transportKind = session.transportKind
        guard let uam = AFPServerUAM(name: uamName),
              config.advertisedUAMs(for: origin, transport: transportKind).contains(where: { AFPServerUAM(name: $0) == uam }) else {
            return r(.badUAM)
        }
        pendingLogin?.zeroFill()
        pendingLogin = nil

        if loginFailures >= Self.maxLoginFailuresPerSession || loginThrottle.isLockedOut(session.clientThrottleKey) {
            return r(.paramErr)
        }

        let isUTF8Name = userNameTyped.type == 3
        switch uam {
        case .guest:
            return await completeLogin(user: nil, version: version)

        case .cleartext:
            let password: [UInt8]
            do {
                reader.alignEven()
                password = try reader.take(8)
            } catch {
                return r(.paramErr)
            }
            let user = await findUser(userNameTyped.bytes, isUTF8: isUTF8Name)
            let stored = Self.paddedPassword(Self.expectedPasswordBytes(for: user, useUTF8: true))
            let matches = constantTimeEqual(stored, password) && user != nil
            guard matches, let user else { return loginFailed() }
            return await completeLogin(user: user, version: version)

        case .randnum, .twoWayRandnum:
            return await startRandnumLogin(name: userNameTyped.bytes, uam: uam, version: version, utf8Name: isUTF8Name)

        case .dhcast128:
            let ma: [UInt8]
            do {
                reader.alignEven()
                ma = try reader.take(DHCAST128Auth.keyLength)
            } catch {
                return r(.paramErr)
            }
            return await startDHCAST128Login(name: userNameTyped.bytes, ma: ma, version: version, utf8Name: isUTF8Name)

        case .dhx2:
            return await startDHX2Login(name: userNameTyped.bytes, version: version, utf8Name: isUTF8Name)
        }
    }

    private func startRandnumLogin(
        name: [UInt8],
        uam: AFPServerUAM,
        version: String,
        utf8Name: Bool
    ) async -> AFPServerResponse {
        var challenge = [UInt8](repeating: 0, count: 8)
        var rng = SystemRandomNumberGenerator()
        for index in challenge.indices { challenge[index] = rng.next() }
        let id = nextLoginID
        nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
        // An unknown user gets a challenge too, and fails at LoginCont.
        let user = await findUser(name, isUTF8: utf8Name)
        pendingLogin = PendingLogin(id: id, user: user, uam: uam, challenge: challenge, version: version)
        var reply = Data(id.bigEndianBytes)
        reply.append(contentsOf: challenge)
        return AFPServerResponse(errorCode: AFPResultCode.authContinue.rawValue, payload: reply)
    }

    private func startDHCAST128Login(
        name: [UInt8],
        ma: [UInt8],
        version: String,
        utf8Name: Bool
    ) async -> AFPServerResponse {
        let id = nextLoginID
        nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
        let user = await findUser(name, isUTF8: utf8Name)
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
            return AFPServerResponse(errorCode: AFPResultCode.authContinue.rawValue, payload: replyPayload)
        } catch {
            return r(.paramErr)
        }
    }

    private func startDHX2Login(
        name: [UInt8],
        version: String,
        utf8Name: Bool
    ) async -> AFPServerResponse {
        let id = nextLoginID
        nextLoginID = nextLoginID == UInt16.max ? 1 : nextLoginID + 1
        // Unknown users receive a real DHX2 challenge and fail at Stage 3 to avoid username enumeration.
        let user = await findUser(name, isUTF8: utf8Name)
        do {
            let (stage1, replyPayload) = try DHX2Auth.createServerChallenge(id: id)
            pendingLogin = PendingLogin(
                id: id,
                user: user,
                uam: .dhx2,
                challenge: [],
                dhx2Stage: 1,
                dhx2Stage1: stage1,
                version: version
            )
            return AFPServerResponse(errorCode: AFPResultCode.authContinue.rawValue, payload: replyPayload)
        } catch {
            return r(.paramErr)
        }
    }

    /// `FPLoginCont`: the next step of the login that `FPLogin` or `FPLoginExt` began.
    func handleLoginCont(_ payload: Data) async -> AFPServerResponse {
        guard var pending = pendingLogin else { return r(.paramErr) }
        pendingLogin = nil
        defer { pending.zeroFill() }

        var reader = AFPRequestReader(payload, at: 2)
        do {
            switch pending.uam {
            case .dhx2:
                if pending.dhx2Stage == 1, let stage1 = pending.dhx2Stage1 {
                    return try continueDHX2Login(pending, stage1: stage1, &reader)
                }
                guard pending.dhx2Stage == 2, let stage2 = pending.dhx2Stage2 else { return r(.paramErr) }
                return try await finishDHX2Login(pending, stage2: stage2, &reader)
            case .dhcast128:
                return try await finishDHCAST128Login(pending, &reader)
            default:
                return try await finishRandnumLogin(pending, &reader)
            }
        } catch {
            // The request block ended too early.
            return r(.paramErr)
        }
    }

    /// DHX2 stage 2 (Apple AFP 3.1+ Reference / Netatalk uams_dhx2):
    /// `[0x13, 0x00] | ID(2) | Ma(keyLength) | CAST128-CBC(K, C2SIV, clientNonce[16])(16)`.
    ///
    /// The reply is `kFPAuthContinue` (-5001) with 34 bytes:
    /// `ID2(2, ID &+ 1) | CAST128-CBC(K, S2CIV, (clientNonce+1)[16] || serverNonce[16])(32)`.
    private func continueDHX2Login(
        _ pending: PendingLogin, stage1: DHX2Auth.ServerStage1Session, _ reader: inout AFPRequestReader
    ) throws -> AFPServerResponse {
        let id = try reader.u16()
        let ma = try reader.take(stage1.keyLength)
        let encryptedClientNonce = try reader.take(DHX2Auth.stage2EncryptedNonceLength)
        guard id == pending.id,
              let (stage2, replyPayload) = try? DHX2Auth.processClientStage2(
                  clientMa: ma,
                  encryptedClientNonce: encryptedClientNonce,
                  stage1: stage1
              ) else { return loginFailed() }
        pendingLogin = PendingLogin(
            id: stage2.id,
            user: pending.user,
            uam: .dhx2,
            challenge: [],
            dhx2Stage: 2,
            dhx2Stage2: stage2,
            version: pending.version
        )
        return AFPServerResponse(errorCode: AFPResultCode.authContinue.rawValue, payload: replyPayload)
    }

    /// DHX2 stage 3: `[0x13, 0x00] | ID2(2) | CAST128-CBC(K, C2SIV, (serverNonce+1)[16] || password[256])(272)`.
    private func finishDHX2Login(
        _ pending: PendingLogin, stage2: DHX2Auth.ServerStage2Session, _ reader: inout AFPRequestReader
    ) async throws -> AFPServerResponse {
        let id = try reader.u16()
        let ciphertext = try reader.take(DHX2Auth.loginStage3CiphertextLength)
        guard id == pending.id,
              var password = try? DHX2Auth.decryptClientLoginStage3(ciphertext: ciphertext, session: stage2)
        else { return loginFailed() }
        defer { password.zeroFill() }
        let stored = Self.paddedPassword256(expectedPassword(of: pending))
        return await finishLogin(pending, matches: constantTimeEqual(stored, Self.paddedPassword256(password)))
    }

    /// DHCAST128 stage 2 (`uamc -4096 :: FUN_000007e2`):
    /// `[0x13, 0x00] | ID(2) | CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] || password[64])(80)`.
    private func finishDHCAST128Login(
        _ pending: PendingLogin, _ reader: inout AFPRequestReader
    ) async throws -> AFPServerResponse {
        let id = try reader.u16()
        let ciphertext = try reader.take(DHCAST128Auth.loginStage2CiphertextLength)
        let exchange = DHCAST128Auth.ServerSession(
            id: pending.id,
            sessionKey: pending.dhcastKey,
            serverNonce: pending.dhcastNonce
        )
        guard id == pending.id,
              var password = try? DHCAST128Auth.decryptClientLoginStage2(ciphertext: ciphertext, session: exchange)
        else { return loginFailed() }
        defer { password.zeroFill() }
        // The full width of the DHCAST128 password field.
        let stored = Self.paddedPassword64(expectedPassword(of: pending))
        return await finishLogin(pending, matches: constantTimeEqual(stored, Self.paddedPassword64(password)))
    }

    /// Randnum: the client's answer to the server's random number, encrypted with the password.
    /// In 2-Way Randnum the client also sent a number, and the server proves that it knows the password.
    private func finishRandnumLogin(
        _ pending: PendingLogin, _ reader: inout AFPRequestReader
    ) async throws -> AFPServerResponse {
        let isTwoWay = pending.uam == .twoWayRandnum
        let id = try reader.u16()
        let answer = try reader.take(8)
        let clientRandom = isTwoWay ? try reader.take(8) : []
        guard id == pending.id else { return loginFailed() }
        let key = Self.desKey(pending.user?.passwordBytes ?? Self.unknownUserPassword, shift: isTwoWay)
        guard let expected = try? DESEncryptor.encrypt(Data(pending.challenge), key: key) else { return r(.miscErr) }
        let matches = constantTimeEqual([UInt8](expected), answer)
        guard isTwoWay, matches, pending.user != nil else { return await finishLogin(pending, matches: matches) }
        guard let proof = try? DESEncryptor.encrypt(Data(clientRandom), key: key) else { return r(.miscErr) }
        let result = await finishLogin(pending, matches: true)
        return AFPServerResponse(errorCode: result.errorCode, payload: proof)
    }

    /// What the password of a login in progress has to be, in the encoding of its AFP version.
    private func expectedPassword(of pending: PendingLogin) -> [UInt8] {
        let useUTF8 = AFPServerProtocolVersion(wireString: pending.version)?.isAFP3 ?? false
        return Self.expectedPasswordBytes(for: pending.user, useUTF8: useUTF8)
    }

    /// Logs the user in if the password was right and the user exists.
    private func finishLogin(_ pending: PendingLogin, matches: Bool) async -> AFPServerResponse {
        guard matches, let user = pending.user else { return loginFailed() }
        return await completeLogin(user: user, version: pending.version)
    }

    func handleLogout() async -> AFPServerResponse {
        logger.info("Logout")
        // Whoever logs in next on this session must not inherit the volumes, forks, locks and
        // desktop databases this user opened.
        await closeForks()
        desktopRefs.removeAll()
        isLoggedIn = false
        await session.noteLogin(false)
        awaitingPasswordChange = false
        isGuest = false
        username = nil
        pendingLogin?.zeroFill()
        pendingLogin = nil
        pendingPasswordChange?.zeroFill()
        pendingPasswordChange = nil
        shared.removeSessionTokens(for: id)
        sessionToken = nil
        return .success()
    }

    // MARK: - AFP 3.1+ Session Management (`FPGetSessionToken`, `FPDisconnectOldSession`, `FPZzzzz`)

    /// Handle `FPGetSessionToken` (`0x40` / `64`; *Apple Filing Protocol Reference*, AFP 3.0/3.1+).
    ///
    /// Wire request:
    /// - Byte 0: `0x40`, Byte 1: `0x00` (Pad)
    /// - Bytes 2..3: `Type` (`UInt16` BE: `0` = `kLoginWithoutID`, `1` = `kLoginWithID`,
    ///   `2` = `kReconnWithID`, `3` = `kLoginWithTimeAndID`, `4` = `kReconnWithTimeAndID`, etc.)
    /// - Optional for `Type != 0`: `IDLength` (`UInt32` BE), optional `TimeStamp` (`UInt32` BE
    ///   when `Type == 3 || Type == 4`), and `ID` (`IDLength` bytes).
    ///
    /// Wire reply (`kFPNoErr`): `TokenLength` (`UInt32` BE = `16`) + opaque 16-byte `Token`.
    /// Mac OS X 10.2–10.6 Finder routinely calls `FPGetSessionToken(kLoginWithTimeAndID = 3)`
    /// immediately after AFP 3.1/3.2 login; returning a valid 16-byte opaque token lets mount
    /// proceed cleanly without warnings.
    func handleGetSessionToken(_ payload: Data) async -> AFPServerResponse {
        guard isAFP3 else { return r(.callNotSupported) }
        var reader = AFPRequestReader(payload, at: 2)
        let tokenType: UInt16
        do {
            tokenType = try reader.u16()
            switch tokenType {
            case 0: // kLoginWithoutID
                break
            case 1, 2: // kLoginWithID, kReconnWithID
                // Compare in UInt32 space before converting to Int so wire values >= 0x8000_0000
                // never trap on 32-bit WASI targets.
                let rawIDLen = try reader.u32()
                guard rawIDLen <= 4096 else { return r(.paramErr) }
                _ = try reader.take(Int(rawIDLen))
            case 3, 4: // kLoginWithTimeAndID, kReconnWithTimeAndID (AFP 3.1+)
                let rawIDLen = try reader.u32()
                _ = try reader.u32() // TimeStamp
                guard rawIDLen <= 4096 else { return r(.paramErr) }
                _ = try reader.take(Int(rawIDLen))
            case 5, 6, 7, 8:
                // Reconnect/Kerberos token types (we do not advertise supportsReconnect or Kerberos)
                return r(.callNotSupported)
            default:
                return r(.paramErr)
            }
        } catch {
            return r(.paramErr)
        }

        // Reuse or mint a 16-byte opaque session token bound to this session.
        let token: Data
        if let existing = sessionToken {
            token = existing
        } else {
            var bytes = [UInt8](repeating: 0, count: 16)
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices { bytes[i] = rng.next() }
            let minted = Data(bytes)
            sessionToken = minted
            shared.registerSessionToken(minted, sessionID: id, username: username ?? "", isGuest: isGuest)
            token = minted
        }

        var response = Data(capacity: 4 + token.count)
        response.append(contentsOf: UInt32(token.count).bigEndianBytes)
        response.append(token)
        return .success(response)
    }

    /// Handle `FPDisconnectOldSession` (`0x41` / `65`; *Apple Filing Protocol Reference*, AFP 3.0+).
    ///
    /// Wire request: `cmd(1) | pad(1) | Type(2) | TokenLength(4) | Token(TokenLength)`.
    /// Enforces same-user authorization before disconnecting the prior session (rejecting
    /// cross-user or guest-to-registered disconnect attempts with `kFPMiscErr -5014`,
    /// verified against Netatalk `afp_spectest` `FPDisconnectOldSession:test370`) and
    /// immediately drains/closes the matched old session so its open forks and locks are released.
    func handleDisconnectOldSession(_ payload: Data) async -> AFPServerResponse {
        guard isAFP3 else { return r(.callNotSupported) }
        var reader = AFPRequestReader(payload, at: 2)
        let token: [UInt8]
        do {
            _ = try reader.u16() // Type
            let rawTokenLen = try reader.u32()
            guard rawTokenLen <= 4096 else { return r(.paramErr) }
            token = try reader.take(Int(rawTokenLen))
        } catch {
            return r(.paramErr)
        }
        let tokenData = Data(token)
        if let record = shared.sessionTokenRecord(for: tokenData) {
            let sameUser: Bool
            if record.isGuest || isGuest {
                sameUser = record.isGuest && isGuest
            } else {
                sameUser = MacRomanFastRelString.equal(record.username, username ?? "")
            }
            guard sameUser else {
                return r(.miscErr)
            }
            _ = shared.consumeSessionToken(tokenData)
            if record.sessionID != id {
                await shared.disconnectSession(id: record.sessionID)
            }
        }
        return .success()
    }

    /// Handle `FPZzzzz` (`0x7A` / `122`; *Apple Filing Protocol Reference*, AFP 3.2+).
    ///
    /// Wire request: `cmd(1) | pad(1) | Flags(4)`. Bit 0 asks for extended sleep (Mac OS X 10.4 and later), bit 1
    /// says that the client woke up from it, and no bit is normal sleep. No Apple document in `docs/specs` has these
    /// flags; this is how Netatalk reads them (`AFPZZZ_EXT_SLEEP` and `AFPZZZ_EXT_WAKEUP`, `include/atalk/afp.h`).
    /// Wire reply (`kFPNoErr`): 4-byte big-endian `SleepTime` (in hours) during which the server
    /// suspends DSI tickle/idle timeout for this session until the client sends its next command.
    func handleZzzzz(_ payload: Data) async -> AFPServerResponse {
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 6 else { return r(.paramErr) }
        let flags = payload.readUInt32(at: 2)
        let sleepHours: UInt32 = (flags & 0x0000_0001) != 0 ? 24 : 1
        let hasWokenUp = (flags & 0x0000_0002) != 0
        await session.setSleepMode(duration: hasWokenUp ? nil : .seconds(Int64(sleepHours) * 3600))
        return .success(Data(sleepHours.bigEndianBytes))
    }

    /// Handle in-session `FPGetSrvrInfo` (`0x0F` / `15`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-95;
    /// *Apple Filing Protocol Reference*).
    ///
    /// Returns the exact server status block advertised by `ASPGetStatus` / `DSIGetStatus` for
    /// this session's transport (TCP/DSI vs AppleTalk/ASP) and origin (local LAN vs P2P).
    func handleGetServerInfo() async -> AFPServerResponse {
        let isTCP = session.transportKind == .tcp || (session.workstationAddress == nil && session.supportsAFP3)
        if let cached = shared.serverInfo(on: isTCP ? .tcp : session.transportKind, isP2P: loginOrigin.isVerifiedP2PPeer) {
            return .success(cached)
        }
        // Fallback for standalone AFPSessionHandler instances constructed in unit tests without AFPServerCore.
        // Always includes the 256-byte defaultVolumeIcon at volumeIconOffset >= 0x2A so AppleShare
        // 3.7.4/3.8.8 FSMT 1801's `lea (-0x2a, A2), A1` register typo can never dereference NULL.
        var fallback = Data()
        let nameBytes = config.macEncoding.encodeTruncated(config.serverName, maxBytes: 31)
        let namePascal = Data([UInt8(nameBytes.count)]) + nameBytes
        let machineBytes = config.macEncoding.encodeTruncated(config.machineType, maxBytes: 31)
        let machinePascal = Data([UInt8(machineBytes.count)]) + machineBytes
        let versions = config.supportedVersions
        var versionsData = Data([UInt8(versions.count)])
        for v in versions {
            let b = MacRomanCodec.encodeWithReplacement(v).prefix(31)
            versionsData.append(UInt8(b.count))
            versionsData.append(b)
        }
        let uams = config.advertisedUAMs(for: loginOrigin, transport: session.transportKind)
        var uamsData = Data([UInt8(uams.count)])
        for u in uams {
            let b = MacRomanCodec.encodeWithReplacement(u).prefix(31)
            uamsData.append(UInt8(b.count))
            uamsData.append(b)
        }
        let machineOff = UInt16(10 + namePascal.count)
        let verOff = machineOff + UInt16(machinePascal.count)
        let uamOff = verOff + UInt16(versionsData.count)
        let uamEnd = Int(uamOff) + uamsData.count
        let iconPadBytes = max(0, AFPServerCore.minimumSafeVolumeIconOffset - uamEnd)
        let iconOff = UInt16(uamEnd + iconPadBytes)
        fallback.append(contentsOf: machineOff.bigEndianBytes)
        fallback.append(contentsOf: verOff.bigEndianBytes)
        fallback.append(contentsOf: uamOff.bigEndianBytes)
        fallback.append(contentsOf: iconOff.bigEndianBytes)
        fallback.append(contentsOf: config.serverFlags.bigEndianBytes)
        fallback.append(namePascal)
        fallback.append(machinePascal)
        fallback.append(versionsData)
        fallback.append(uamsData)
        if iconPadBytes > 0 {
            fallback.append(Data(count: iconPadBytes))
        }
        fallback.append(AFPServerCore.defaultVolumeIcon)
        return .success(fallback)
    }

    // MARK: - User Info, Server Params & Server Messages

    /// `FPGetUserInfo` (`0x25` / `37`, added in AFP 2.0; *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-100–13-101;
    /// *Apple Filing Protocol Reference* `FPGetUserInfo`).
    ///
    /// Wire request is a **fixed 8-byte block**:
    /// - Byte 0: `0x25` (`FPGetUserInfo`)
    /// - Byte 1: `Flags` (bit 0 `0x01` = `ThisUser`; must be set, else returns `kFPParamErr -5019`)
    /// - Bytes 2..5: `UserID` (`UInt32` BE — always present on the wire; ignored when `ThisUser` is set)
    /// - Bytes 6..7: `Bitmap` (`UInt16` BE: bit 0 `0x0001` = `UserID`, bit 1 `0x0002` = `PrimaryGroupID`)
    ///
    /// Wire reply (`kFPNoErr`): echoed 2-byte `Bitmap` followed by requested 4-byte fields in bit order.
    /// Returns `kFPCallNotSupported (-5024)` on AFP 1.1 sessions.
    func handleGetUserInfo(_ payload: Data) async -> AFPServerResponse {
        guard isAFP20OrLater else { return r(.callNotSupported) }
        var reader = AFPRequestReader(payload, at: 1)
        let flags: UInt8
        let bitmap: UInt16
        do {
            flags = try reader.u8()
            _ = try reader.u32() // UserID (always present on wire; ignored when ThisUser bit is set)
            bitmap = try reader.u16()
        } catch {
            return r(.paramErr)
        }
        // Inside AppleTalk p. 13-100: ThisUser bit (bit 0) must be set; otherwise kFPParamErr (-5019).
        // Apple Filing Protocol Reference (AFP 3.2): adds bit 2 (0x0004) for 16-byte User UUID
        // (requested automatically on mount by macOS 10.4+ afpfs and GNOME gvfsd-afp on AFP3.2).
        guard (flags & 0x01) != 0 else { return r(.paramErr) }
        let validBitmap: UInt16 = protocolVersion >= .afp32 ? 0x0007 : 0x0003
        guard (bitmap & ~validBitmap) == 0 else { return r(.bitmapErr) }
        let effectiveUID: UInt32 = isGuest ? 0 : userID
        var response = Data(bitmap.bigEndianBytes)
        // Return UID/GID consistent with buildFileDirEntry (OwnerID = isGuest ? 0 : userID, GroupID = 0)
        // and FPMapID so GNOME gvfsd-afp, macOS afpfs, and Netatalk afp_spectest agree on ownership.
        if bitmap & 0x0001 != 0 { response.append(contentsOf: effectiveUID.bigEndianBytes) }
        if bitmap & 0x0002 != 0 { response.append(contentsOf: UInt32(0).bigEndianBytes) }
        if bitmap & 0x0004 != 0 {
            // Standard Apple Open Directory compatibility UUID prefix FFFFEEEE-DDDD-CCCC-BBBB-AAAA + 32-bit UID.
            response.append(contentsOf: [
                0xFF, 0xFF, 0xEE, 0xEE, 0xDD, 0xDD, 0xCC, 0xCC,
                0xBB, 0xBB, 0xAA, 0xAA,
            ])
            response.append(contentsOf: effectiveUID.bigEndianBytes)
        }
        return .success(response)
    }

    func handleGetServerParams() async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        var response = Data()

        // Server time (AFP epoch: Jan 1, 2000)
        let now = Date()
        let timestamp = AFPDateConverter.toAFPTimestamp(now)
        response.append(contentsOf: timestamp.bigEndianBytes)

        // Volume count (one byte: at most 255 volumes are listed, read live from shared state
        // so newly added or removed folders appear immediately for existing and new sessions;
        // *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-98–13-99).
        let liveVolumes = shared.allVolumes()
        let visibleVolumes = liveVolumes.filter { entry in
            if case .localLAN = resolvedSessionOrigin {
                // Local LAN preserves classic AFP behavior: all volumes listed in FPGetSrvrParms
                // unless explicitly hidden via userOverrides.
                if !isGuest, let name = username,
                   entry.access.userOverrides.first(where: { MacRomanFastRelString.equal($0.key, name) })?.value == .hidden {
                    return false
                }
                return true
            }
            return effectiveAccess(for: entry) != .hidden
        }
        let listed = visibleVolumes.prefix(Int(UInt8.max))
        response.append(UInt8(listed.count))

        // Volume list
        for entry in listed {
            // Volume flags byte (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-98–13-99):
            // - Bit 7 (0x80): HasPassword
            // - Bit 0 (0x01): HasConfigInfo (AFP 2.0+ flag marking the Apple II boot/config volume;
            //   bits 6..0 are reserved 0 in AFP 1.1).
            var flags: UInt8 = entry.access.password == nil ? 0x00 : 0x80
            if isAFP20OrLater && entry.access.hasConfigInfo {
                flags |= 0x01
            }
            response.append(flags)

            appendVolumeName(of: entry, to: &response)
        }

        return .success(response)
    }

    /// `FPGetSrvrMsg` (`0x26` / `38`): message type `0` login, `1` server.
    /// - AFP 2.1/2.2: bitmap bit 0 (`0x0001`) returns 1-byte length + MacRoman string (max 199B);
    ///   bit 1 (`0x0002`) is rejected with `kFPBitmapErr (-5004)`.
    /// - AFP 3.0+: bitmap bit 1 (`0x0002`, `kUTF8SrvrMsg`) returns 2-byte big-endian length + UTF-8 string
    ///   (*Apple Filing Protocol Reference* `FPGetSrvrMsg`).
    func handleGetServerMessage(_ payload: Data) async -> AFPServerResponse {
        guard isAFP21 else { return r(.callNotSupported) }
        var reader = AFPRequestReader(payload, at: 2)
        guard let type = try? reader.u16(), let bitmap = try? reader.u16() else { return r(.paramErr) }
        let validBitmap: UInt16 = isAFP3 ? 0x0003 : 0x0001
        guard bitmap & ~validBitmap == 0 else { return r(.bitmapErr) }
        guard type <= 1 else { return r(.paramErr) }
        var response = Data(type.bigEndianBytes)
        response.append(contentsOf: bitmap.bigEndianBytes)
        if bitmap & 0x0001 != 0 {
            let text = type == 1 ? shared.serverMessage : shared.loginMessage
            if isAFP3 && (bitmap & 0x0002 != 0) {
                let utf8Bytes = Array(text.utf8.prefix(Int(UInt16.max)))
                response.append(contentsOf: UInt16(utf8Bytes.count).bigEndianBytes)
                response.append(contentsOf: utf8Bytes)
            } else {
                let bytes = config.macEncoding.encodeTruncated(text, maxBytes: 199)
                response.append(UInt8(bytes.count))
                response.append(bytes)
            }
        }
        return .success(response)
    }

    // MARK: - UAM Authentication Helpers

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
        protocolVersion = AFPServerProtocolVersion(wireString: version) ?? .afp21
        if let user {
            let all = await allUsers()
            if let index = all.firstIndex(where: { MacRomanFastRelString.equal($0.username, user.username) }) {
                // AFP 2.1: 0 is the guest, 1 the administrator.
                userID = UInt32(index) + 2
            } else {
                userID = 2
            }
            // AFP 2.1 p. 9 & AppleShare 3.8.8 PACK -4096 @ 0x0c62: check forced password-change flags
            // when server supports FPChangePassword and AFP >= 2.1. A user who can't change the password
            // would never get in.
            if config.supportsPasswordChange && user.canChangePassword && isAFP21 {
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
        await session.noteLogin(true)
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

    /// Look up a user by MacRoman or UTF-8 username bytes using `FastRelString` equality.
    func findUser(_ name: [UInt8], isUTF8: Bool = false) async -> AFPServerUser? {
        let wanted: String
        if isUTF8 {
            wanted = String(decoding: name, as: UTF8.self)
        } else {
            wanted = MacRomanCodec.decode(name) ?? String(decoding: name, as: UTF8.self)
        }
        if let store = config.userStore {
            let macBytes = Array(MacRomanCodec.encode(wanted) ?? Data(name))
            if let found = await store.findUser(macRomanName: macBytes) {
                return found
            }
            return await store.allUsers().first { MacRomanFastRelString.equal($0.username, wanted) }
        }
        return shared.users(fallback: config.users).first { MacRomanFastRelString.equal($0.username, wanted) }
    }

    /// Return the expected password bytes for `user` in either UTF-8 (AFP 3.x) or MacRoman (AFP 1.1–2.x).
    /// Falls back to `unknownUserPassword` when `user == nil` so unknown-user timing matches real users.
    static func expectedPasswordBytes(for user: AFPServerUser?, useUTF8: Bool) -> [UInt8] {
        guard let user else { return Self.unknownUserPassword }
        if useUTF8 {
            return Array(user.password.utf8)
        }
        return user.passwordBytes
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

    /// Zero-pad a password to 256 bytes for constant-time DHX2 password comparisons.
    static func paddedPassword256(_ password: [UInt8]) -> [UInt8] {
        var bytes = Array(password.prefix(DHXConstants.dhx2PasswordLength))
        while bytes.count < DHXConstants.dhx2PasswordLength { bytes.append(0) }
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
}
