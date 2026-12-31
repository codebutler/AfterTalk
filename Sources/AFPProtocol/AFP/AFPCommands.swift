// AFPCommands.swift
// AfterTalkFS
//
// AFP command codes and command builders for AFP 2.1/2.2
// Focused on Classic Mac OS (System 7/8/9) Personal File Sharing compatibility

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Shared
import Utilities

// MARK: - AFP Command Codes

/// AFP command codes (subset for AFP 2.1/2.2)
enum AFPCommand: UInt8 {
    // Session Commands
    case login = 18
    case loginCont = 19
    case logout = 20
    case getServerParams = 16
    case getServerInfo = 15
    /// `FPGetSrvrMsg` (`afpGetSrvrMsg`, 0x26) — AFP 2.1+ login greeting & server message retrieval (AFP 2.1 p. 13, 27).
    case getServerMessage = 38
    case changePassword = 36
    case loginExt = 63

    // Volume Commands
    case openVol = 24
    case closeVol = 2
    case getVolParams = 17
    case setVolParams = 32

    // Directory Commands
    case openDir = 25
    case closeDir = 3
    case enumerate = 9
    /// `FPEnumerateExt` (`afpEnumerateExt`, `0x42`) — AFP 3.0+ extended directory enumeration with UTF-8 names and 2-byte entry sizes (*Apple Filing Protocol Reference*).
    case enumerateExt = 66
    /// `FPEnumerateExt2` (`afpEnumerateExt2`, `0x44`) — AFP 3.1+ extended directory enumeration with 32-bit `StartIndex` and `MaxReplySize` (*Apple Filing Protocol Reference*).
    case enumerateExt2 = 68
    case createDir = 6
    case getFileDirParams = 34
    case setFileDirParams = 35
    case setDirParams = 29

    // File Commands
    case createFile = 7
    case delete = 8
    case rename = 28
    case moveAndRename = 23
    case copyFile = 5
    case setFileParams = 30

    // Fork Commands
    case openFork = 26
    case closeFork = 4
    case read = 27
    /// `FPReadExt` (`afpReadExt`, `0x3C`) — AFP 3.0+ 64-bit fork read (*Apple Filing Protocol Reference*).
    case readExt = 60
    case write = 33
    /// `FPWriteExt` (`afpWriteExt`, `0x3D`) — AFP 3.0+ 64-bit fork write (*Apple Filing Protocol Reference*).
    case writeExt = 61
    case flushFork = 11
    case getForkParams = 14
    case setForkParams = 31

    // Misc Commands
    case byteRangeLock = 1
    case flush = 10
    case mapID = 21
    case mapName = 22
    /// `FPCatSearch` (`afpCatSearch`, `0x2B`) — AFP 2.1+ server-side catalog search (*AFP Version 2.1* pp. 22–27).
    case catSearch = 43
    /// `FPCatSearchExt` (`afpCatSearchExt`, `0x43`) — AFP 3.0+ extended catalog search with UTF-8 names and 64-bit fork sizes (*Apple Filing Protocol Reference*).
    case catSearchExt = 67
    /// `FPSyncDir` (`afpSyncDir`, `0x4E`) — AFP 3.2+ durable directory metadata sync (*Apple Filing Protocol Reference*).
    case syncDir = 78
    /// `FPSyncFork` (`afpSyncFork`, `0x4F`) — AFP 3.2+ durable fork data/metadata sync (*Apple Filing Protocol Reference*).
    case syncFork = 79

    // Desktop Database Commands
    case openDT = 48      // 0x30 - Open desktop database
    case closeDT = 49     // 0x31 - Close desktop database
    case getIcon = 51     // 0x33 - Get icon by creator/type/iconType
    case getIconInfo = 52 // 0x34 - Enumerate icons for a creator
    case addAPPL = 53     // 0x35 - Add APPL mapping to desktop database
    case removeAPPL = 54  // 0x36 - Remove APPL mapping from desktop database
    case getAPPL = 55     // 0x37 - Get APPL mapping for a creator
    case addComment = 56  // 0x38 - Add Finder comment to desktop database
    case removeComment = 57 // 0x39 - Remove Finder comment from desktop database
    case getComment = 58  // 0x3A - Get Finder comment from desktop database
    case addIcon = 192    // 0xC0 - Add icon bitmap to desktop database (ASP/DSI Write)
}

// MARK: - AFP Command Builder

/// Builds AFP command packets for AFP 2.1/2.2
public struct AFPCommandBuilder {
    private var data: Data

    /// Create builder with automatic padding byte after command code.
    /// Use this for commands that have a Pad byte after CommandCode, such as:
    /// FPRead, FPCloseFork, FPFlushFork, FPCloseVol, FPCloseDir, FPDelete,
    /// FPRename, FPCreateDir, FPEnumerate, FPGetFileDirParams, FPOpenVol,
    /// FPGetVolParams, FPLogout, FPGetSrvrParams, FPLoginCont
    init(command: AFPCommand) {
        data = Data(capacity: 256)
        data.append(command.rawValue)
        data.append(0x00)  // Padding byte
    }

    /// Create builder WITHOUT automatic padding (command code only).
    /// Use this for commands that have a Flag/Flags byte immediately after CommandCode:
    /// FPLogin, FPWrite, FPByteRangeLock, FPOpenFork, FPCreateFile
    init(commandRaw: AFPCommand) {
        data = Data(capacity: 256)
        data.append(commandRaw.rawValue)
    }

    // MARK: - Writing Primitives

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeInt8(_ value: Int8) {
        data.append(UInt8(bitPattern: value))
    }

    mutating func writeUInt16(_ value: UInt16) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt16(_ value: Int16) {
        writeUInt16(UInt16(bitPattern: value))
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    mutating func writeUInt64(_ value: UInt64) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt64(_ value: Int64) {
        writeUInt64(UInt64(bitPattern: value))
    }

    mutating func writeData(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    // MARK: - AFP String Types

    /// Write a Pascal-style string (length byte + string)
    /// Uses MacRoman encoding for Classic Mac OS compatibility, or UTF-8 when `useUTF8` is `true` (AFP 3.0+).
    mutating func writePascalString(_ string: String, useUTF8: Bool = false) {
        if useUTF8 {
            let encoded = Array(string.utf8.prefix(255))
            writeUInt8(UInt8(encoded.count))
            writeBytes(encoded)
            return
        }
        let encoded = MacRomanCodec.encodeWithReplacement(string)
        let length = min(encoded.count, 255)
        writeUInt8(UInt8(length))
        data.append(encoded.prefix(length))
    }

    /// Write a short name (up to 31 chars, MacRoman)
    /// This is the HFS filename limit
    mutating func writeShortName(_ name: String) throws {
        // Handle empty pathname specially - don't sanitize (which would convert to "Untitled")
        if name.isEmpty {
            writeUInt8(0)  // Empty string: just length byte 0
            return
        }
        let sanitized = name.asMacFilename(forHFSPlus: false)
        guard let encoded = MacRomanCodec.encode(sanitized) else { throw AFPError.nameNotSupported(name) }
        let length = min(encoded.count, 31)
        writeUInt8(UInt8(length))
        data.append(encoded.prefix(length))
    }

    /// Write an AFP pathname (`PathType` + encoded pathname).
    ///
    /// Wire layouts:
    /// - Type `1` (`kFPShortName`, *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-17): `type(1) | len(1) | MacRoman`
    /// - Type `2` (`kFPLongName`, *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-17): `type(1) | len(1) | MacRoman`
    /// - Type `3` (`kFPUTF8Name`, *Apple Filing Protocol Reference* AFP 3.0+, "Pathname"):
    ///   `type(1)=0x03 | TextEncodingHint(4)=0x08000103 | len(2 BE) | NFD UTF-8 bytes`
    ///
    /// Throws if the path doesn't fit the type. A replaced or cut name would name another file, which
    /// the command would then open, overwrite or delete.
    mutating func writePathname(_ path: String, type: PathnameType = .shortName) throws {
        writeUInt8(type.rawValue)

        switch type {
        case .shortName:
            try writeShortName(path)
        case .longName:
            // Long name: up to 255 chars, MacRoman
            guard let encoded = MacRomanCodec.encode(path), let length = UInt8(exactly: encoded.count) else {
                throw AFPError.nameNotSupported(path)
            }
            writeUInt8(length)
            writeData(encoded)
        case .utf8Name:
            // AFP 3.0+ UTF-8 pathname: 4-byte TextEncodingHint (Mac OS UTF-8 = 0x08000103)
            // + 2-byte big-endian byte length + NFD-normalized UTF-8 bytes.
            writeUInt32(0x0800_0103)
            let utf8Bytes = Array(UnicodeCanonicalNormalizer.toNFD(path).utf8)
            guard let length = UInt16(exactly: utf8Bytes.count) else { throw AFPError.nameNotSupported(path) }
            writeUInt16(length)
            writeBytes(utf8Bytes)
        }
    }

    /// Write an AFP 3.0+ typed UTF-8 name (type=3 + 2-byte big-endian length + UTF-8 bytes)
    mutating func writeUTF8TypedName(_ string: String) {
        let utf8Bytes = Array(string.utf8.prefix(Int(UInt16.max)))
        writeUInt8(PathnameType.utf8Name.rawValue)
        writeUInt16(UInt16(utf8Bytes.count))
        writeBytes(utf8Bytes)
    }

    /// Write a fixed-length password (8 bytes MacRoman, null-padded)
    mutating func writePassword(_ password: String) {
        data.append(AFPBinaryEncoder.encodePassword(password))
    }

    // MARK: - Padding

    mutating func pad(to boundary: Int) {
        let remainder = data.count % boundary
        if remainder != 0 {
            let padding = boundary - remainder
            for _ in 0..<padding {
                data.append(0)
            }
        }
    }

    mutating func padToEven() {
        if data.count % 2 != 0 {
            data.append(0)
        }
    }

    // MARK: - Build

    func build() -> Data {
        return data
    }

    var count: Int {
        return data.count
    }
}

// MARK: - Pre-built Commands for AFP 2.1/2.2

extension AFPCommandBuilder {

    // MARK: - Session Commands

    /// FPLogin - Guest login (No User Authent)
    static func loginGuest(afpVersion: String = "AFP2.2") -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString("No User Authent")
        return cmd.build()
    }

    /// FPLogin - Cleartext password login
    static func loginCleartext(afpVersion: String = "AFP2.2",
                                uamName: String = "Cleartxt Passwrd",
                                username: String,
                                password: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        cmd.padToEven()
        cmd.writePassword(password)
        return cmd.build()
    }

    /// FPLogin - Randnum Exchange login (Stage 1: send username)
    static func loginRandNumStage1(afpVersion: String = "AFP2.2",
                                    uamName: String = "Randnum Exchange",
                                    username: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        return cmd.build()
    }

    /// FPLoginCont - Randnum Exchange login (Stage 2: send encrypted response)
    static func loginRandNumStage2(encryptedChallenge: Data, contID: UInt16 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        // ID field (2 bytes) - continuation ID, typically 0 for Randnum Exchange
        cmd.writeUInt16(contID)
        cmd.writeData(encryptedChallenge)
        return cmd.build()
    }

    /// FPLogin - 2-Way Randnum Exchange login (Stage 1: send username)
    static func loginTwoWayRandNumStage1(afpVersion: String = "AFP2.2",
                                          uamName: String = "2-Way Randnum exchange",
                                          username: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        return cmd.build()
    }

    /// FPLoginCont - 2-Way Randnum Exchange (Stage 2: send encrypted challenge + our challenge)
    static func loginTwoWayRandNumStage2(encryptedServerChallenge: Data,
                                          clientChallenge: Data,
                                          contID: UInt16 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        // ID field (2 bytes) - continuation ID from server
        cmd.writeUInt16(contID)
        // Encrypted server challenge (8 bytes) + client challenge (8 bytes)
        cmd.writeData(encryptedServerChallenge)
        cmd.writeData(clientChallenge)
        return cmd.build()
    }

    /// FPLogin / FPLoginExt - DHX2 login (Stage 1: send username)
    static func loginDHX2Stage1(afpVersion: String = "AFP2.2",
                                uamName: String = "DHX2",
                                username: String,
                                useExtended: Bool = false) -> Data {
        if useExtended {
            var cmd = AFPCommandBuilder(command: .loginExt)
            cmd.writeUInt16(0) // Flags
            cmd.writePascalString(afpVersion)
            cmd.writePascalString(uamName)
            cmd.writeUTF8TypedName(username)
            cmd.writeUTF8TypedName("") // Empty directory service name
            return cmd.build()
        } else {
            var cmd = AFPCommandBuilder(commandRaw: .login)
            cmd.writePascalString(afpVersion)
            cmd.writePascalString(uamName)
            cmd.writePascalString(username)
            cmd.padToEven()
            return cmd.build()
        }
    }

    /// FPLoginCont - DHX2 login (Stage 2: send ID, Ma, and encrypted clientNonce)
    static func loginDHX2Stage2(contID: UInt16,
                                ma: [UInt8],
                                encryptedClientNonce: [UInt8]) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        cmd.writeUInt16(contID)
        cmd.writeBytes(ma)
        cmd.writeBytes(encryptedClientNonce)
        return cmd.build()
    }

    /// FPLoginCont - DHX2 login (Stage 3: send ID2 and encrypted serverNonce+1 || password[256])
    static func loginDHX2Stage3(contID: UInt16,
                                encryptedCredentials: [UInt8]) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        cmd.writeUInt16(contID)
        cmd.writeBytes(encryptedCredentials)
        return cmd.build()
    }

    /// FPLogin / FPLoginExt - DHCAST128 login (Stage 1: send username + 16-byte Ma)
    static func loginDHCAST128Stage1(afpVersion: String = "AFP2.2",
                                     uamName: String = "DHCAST128",
                                     username: String,
                                     ma: [UInt8],
                                     useExtended: Bool = false) -> Data {
        if useExtended {
            var cmd = AFPCommandBuilder(command: .loginExt)
            cmd.writeUInt16(0) // Flags
            cmd.writePascalString(afpVersion)
            cmd.writePascalString(uamName)
            cmd.writeUTF8TypedName(username)
            cmd.writeUTF8TypedName("") // Empty directory service name
            cmd.padToEven()
            cmd.writeBytes(ma)
            return cmd.build()
        } else {
            var cmd = AFPCommandBuilder(commandRaw: .login)
            cmd.writePascalString(afpVersion)
            cmd.writePascalString(uamName)
            cmd.writePascalString(username)
            cmd.padToEven()
            cmd.writeBytes(ma)
            return cmd.build()
        }
    }

    /// FPLoginCont - DHCAST128 login (Stage 2: send ID and encrypted serverNonce+1 || password[64])
    static func loginDHCAST128Stage2(contID: UInt16,
                                     encryptedCredentials: [UInt8]) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        cmd.writeUInt16(contID)
        cmd.writeBytes(encryptedCredentials)
        return cmd.build()
    }

    /// Build an `FPChangePassword` (`0x24` / `36`) command with raw `UserAuthInfo`.
    ///
    /// Wire layout (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59; *AFP 2.1* pp. 4–5;
    /// verified against `ASIP 5.0.3/6.2.0/6.3.3` `1006d158`/`1007a9e8`/`1007d014` and
    /// `AppleShare Client 3.8.8/3.9.4` `AppleShareClientAPI @ 100009b0` & `uamc -4096 :: FUN_00000ba2`):
    /// - Byte 0: `0x24` (`FPChangePassword`)
    /// - Byte 1: `0x00` (Pad)
    /// - `UAM`: Pascal string (MacRoman) + pad to even offset
    /// - `UserName`: Pascal string (MacRoman, 1–31 bytes) + pad to even offset
    /// - `UserAuthInfo`: UAM-specific payload
    public static func changePassword(
        uamName: String,
        username: String,
        userAuthInfo: Data
    ) -> Data {
        var cmd = AFPCommandBuilder(command: .changePassword)
        cmd.writePascalString(uamName)
        cmd.padToEven()
        cmd.writePascalString(username)
        cmd.padToEven()
        cmd.writeData(userAuthInfo)
        return cmd.build()
    }

    /// Build an `FPChangePassword` (`0x24`) command for `"Cleartxt Passwrd"`.
    ///
    /// `UserAuthInfo` (16 bytes): `oldPassword[8] || newPassword[8]`, each MacRoman NUL-padded
    /// (`ASIP 6.2.0 @ 1007a9e8` & `10103fe4`, *Inside AppleTalk* p. 13-59).
    public static func changePasswordCleartext(
        uamName: String = "Cleartxt Passwrd",
        username: String,
        oldPassword: String,
        newPassword: String
    ) -> Data {
        var authInfo = Data(capacity: 16)
        authInfo.append(AFPBinaryEncoder.encodePassword(oldPassword))
        authInfo.append(AFPBinaryEncoder.encodePassword(newPassword))
        return changePassword(uamName: uamName, username: username, userAuthInfo: authInfo)
    }

    /// Build an `FPChangePassword` (`0x24`) command for `"Randnum Exchange"`.
    ///
    /// `UserAuthInfo` (16 bytes): `DES_ECB(key=unshifted(newPwd), oldPwd[8]) || DES_ECB(key=unshifted(oldPwd), newPwd[8])`.
    /// Note: `"2-Way Randnum exchange"` is rejected with `-5002` by AppleShare IP 5.0.3–6.3.3;
    /// clients MUST fall back to `"Randnum Exchange"` with unshifted DES keys (*AFP 2.1* pp. 4–5;
    /// `PACK -4096 @ 0x403f`, `ascd 43 @ 0x2c45`, `RandnumUAM.pef :: FUN_10000114(..., 1)`).
    public static func changePasswordRandNum(
        uamName: String = "Randnum Exchange",
        username: String,
        oldPassword: String,
        newPassword: String
    ) throws -> Data {
        let authInfo = try RandNumAuth.encryptChangePassword(
            oldPassword: oldPassword,
            newPassword: newPassword
        )
        return changePassword(uamName: uamName, username: username, userAuthInfo: authInfo)
    }

    /// Build Round-Trip 1 of `FPChangePassword` (`0x24`) for `"DHCAST128"`.
    ///
    /// Verified from `AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2`:
    /// BOTH DHCAST128 password-change round trips use command `0x24` (`FPChangePassword`), NOT `FPLoginCont`.
    /// RT 1 `UserAuthInfo` (18 bytes): `ID = 0x0000` (BE16) || `Ma = 7^Ra mod p` (16B BE).
    public static func changePasswordDHCAST128Stage1(
        uamName: String = "DHCAST128",
        username: String,
        ma: [UInt8]
    ) -> Data {
        var authInfo = Data(capacity: 18)
        authInfo.append(contentsOf: [0x00, 0x00]) // ID = 0x0000 signals Round-Trip 1
        authInfo.append(contentsOf: ma)
        return changePassword(uamName: uamName, username: username, userAuthInfo: authInfo)
    }

    /// Build Round-Trip 2 of `FPChangePassword` (`0x24`) for `"DHCAST128"`.
    ///
    /// Verified from `AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2 @ 0x0d40..0x0d66`:
    /// RT 2 `UserAuthInfo` (146 bytes): `ID` (BE16 echoed from RT 1) ||
    /// `CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] || newPassword[64] || oldPassword[64])`.
    public static func changePasswordDHCAST128Stage2(
        uamName: String = "DHCAST128",
        username: String,
        contID: UInt16,
        encryptedPayload: [UInt8]
    ) -> Data {
        var authInfo = Data(capacity: 2 + encryptedPayload.count)
        authInfo.append(contentsOf: contID.bigEndianBytes)
        authInfo.append(contentsOf: encryptedPayload)
        return changePassword(uamName: uamName, username: username, userAuthInfo: authInfo)
    }

    /// FPLogout
    static func logout() -> Data {
        let cmd = AFPCommandBuilder(command: .logout)
        return cmd.build()
    }

    /// FPGetSrvrParms - Get list of volumes
    static func getServerParams() -> Data {
        let cmd = AFPCommandBuilder(command: .getServerParams)
        return cmd.build()
    }

    /// Build an `FPGetSrvrMsg` (`afpGetSrvrMsg`, command `0x26` / `38`) request block.
    ///
    /// Spec: *AppleTalk Filing Protocol Version 2.1* (1992), pp. 13–14; *AFP Reference* (AFP 3.0+).
    /// Wire layout (6 bytes, all multi-byte integers big-endian):
    /// - Byte 0: `CommandCode` = `0x26` (38)
    /// - Byte 1: `Pad` = `0x00`
    /// - Bytes 2..3: `MessageType` (`0` = login greeting, `1` = server/shutdown message)
    /// - Bytes 4..5: `MessageBitmap` (`0x0001` = MacRoman `Str199`; `0x0003` = AFP 3.0+ UTF-8)
    ///
    /// Note: Sending bit 1 (`0x0002`, `kUTF8SrvrMsg`) to an AFP 2.1/2.2 server causes `afpBitmapError` (`-5004`).
    public static func getServerMessage(
        type: AFPServerMessageType,
        bitmap: AFPServerMessageBitmap = [.message]
    ) -> Data {
        // AFPCommandBuilder(command:) writes [0x26, 0x00] (CommandCode + Pad byte)
        var cmd = AFPCommandBuilder(command: .getServerMessage)
        // Offset 2..3: MessageType (BE16: 0 = login, 1 = server)
        cmd.writeUInt16(type.rawValue)
        // Offset 4..5: MessageBitmap (BE16: bit 0 = get message, bit 1 = UTF-8 on AFP 3.0+)
        cmd.writeUInt16(bitmap.rawValue)
        return cmd.build()
    }

    // MARK: - Volume Commands

    /// FPOpenVol - Open a volume
    /// Note: VolumeName is a Pascal string, NOT an AFP pathname (no type byte)
    static func openVolume(name: String, bitmap: VolumeBitmap = .basic, password: String? = nil, useUTF8: Bool = false) -> Data {
        var cmd = AFPCommandBuilder(command: .openVol)
        cmd.writeUInt16(bitmap.rawValue)
        cmd.writePascalString(name, useUTF8: useUTF8)  // Just Pascal string, no pathname type byte

        if let password = password {
            cmd.padToEven()
            cmd.writePassword(password)
        }

        return cmd.build()
    }

    /// FPCloseVol - Close a volume
    static func closeVolume(volumeID: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeVol)
        cmd.writeUInt16(volumeID)
        return cmd.build()
    }

    /// FPGetVolParms - Get volume parameters
    static func getVolumeParams(volumeID: UInt16, bitmap: VolumeBitmap = .full) -> Data {
        var cmd = AFPCommandBuilder(command: .getVolParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt16(bitmap.rawValue)
        return cmd.build()
    }

    /// `FPFlush` (`0x0A`) — Flush buffered volume writes/metadata (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-77).
    static func flush(volumeID: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .flush)
        cmd.writeUInt16(volumeID)
        return cmd.build()
    }

    /// `FPSyncDir` (`0x4E`, AFP 3.2+) — Durably sync directory metadata (*Apple Filing Protocol Reference*).
    static func syncDir(volumeID: UInt16, directoryID: UInt32) -> Data {
        var cmd = AFPCommandBuilder(command: .syncDir)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        return cmd.build()
    }

    // MARK: - Directory Commands

    /// FPEnumerate - List directory contents
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 11 (p. 11-11, App. C p. C-12) and Ch. 13
    /// (`FPEnumerate`, pp. 13-73–13-74), `maxReplySize` must not exceed the ASP reply quantum
    /// (`4624` bytes) on AppleTalk/ASP sessions; TCP/DSI sessions may request larger replies
    /// (default `AFPConstants.enumerateMaxReplySize` = `16384`).
    static func enumerate(volumeID: UInt16,
                          directoryID: UInt32,
                          fileBitmap: FileBitmap,
                          directoryBitmap: FileBitmap,
                          reqCount: UInt16 = 100,
                          startIndex: UInt16 = 1,
                          maxReplySize: UInt16 = AFPConstants.enumerateMaxReplySize,
                          path: String = "",
                          pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .enumerate)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        cmd.writeUInt16(reqCount)
        cmd.writeUInt16(startIndex)
        cmd.writeUInt16(maxReplySize)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// `FPEnumerateExt` (`0x42`, AFP 3.0+) — Extended directory enumeration supporting UTF-8 names and 2-byte entry sizes
    /// (*Apple Filing Protocol Reference*, `FPEnumerateExt`).
    static func enumerateExt(volumeID: UInt16,
                             directoryID: UInt32,
                             fileBitmap: FileBitmap,
                             directoryBitmap: FileBitmap,
                             reqCount: UInt16 = 100,
                             startIndex: UInt16 = 1,
                             maxReplySize: UInt16 = AFPConstants.enumerateMaxReplySize,
                             path: String = "",
                             pathType: PathnameType = .utf8Name) throws -> Data {
        var cmd = AFPCommandBuilder(command: .enumerateExt)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        cmd.writeUInt16(reqCount)
        cmd.writeUInt16(startIndex)
        cmd.writeUInt16(maxReplySize)
        try cmd.writePathname(path, type: pathType)
        return cmd.build()
    }

    /// `FPEnumerateExt2` (`0x44`, AFP 3.1+) — Extended directory enumeration with 32-bit `StartIndex` and `MaxReplySize`
    /// (*Apple Filing Protocol Reference*, `FPEnumerateExt2`).
    static func enumerateExt2(volumeID: UInt16,
                              directoryID: UInt32,
                              fileBitmap: FileBitmap,
                              directoryBitmap: FileBitmap,
                              reqCount: UInt16 = 100,
                              startIndex: Int32 = 1,
                              maxReplySize: Int32 = 65_536,
                              path: String = "",
                              pathType: PathnameType = .utf8Name) throws -> Data {
        var cmd = AFPCommandBuilder(command: .enumerateExt2)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        cmd.writeUInt16(reqCount)
        cmd.writeInt32(startIndex)
        cmd.writeInt32(maxReplySize)
        try cmd.writePathname(path, type: pathType)
        return cmd.build()
    }

    /// FPGetFileDirParms - Get file or directory parameters
    static func getFileDirParams(volumeID: UInt16,
                                  directoryID: UInt32,
                                  fileBitmap: FileBitmap,
                                  directoryBitmap: FileBitmap,
                                  path: String,
                                  pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .getFileDirParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// FPCreateDir - Create a directory
    static func createDirectory(volumeID: UInt16,
                                 directoryID: UInt32,
                                 name: String,
                                 pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .createDir)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(name, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    // MARK: - File Commands

    /// FPCreateFile - Create a new file
    /// Note: FPCreateFile has Flag byte immediately after command (no padding)
    static func createFile(volumeID: UInt16,
                           directoryID: UInt32,
                           name: String,
                           softCreate: Bool = true,
                           pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .createFile)
        cmd.writeUInt8(softCreate ? 0x00 : 0x80)  // Flag: 0x00=soft create, 0x80=hard create
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(name, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// FPDelete - Delete a file or empty directory
    static func delete(volumeID: UInt16,
                       directoryID: UInt32,
                       path: String,
                       pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .delete)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// FPRename - Rename a file or directory
    static func rename(volumeID: UInt16,
                       directoryID: UInt32,
                       oldPath: String,
                       newName: String,
                       pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .rename)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(oldPath, type: pathType)
        try cmd.writePathname(newName, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// FPMoveAndRename (cmd 23) - Move and/or rename a file or directory within the same volume
    static func moveAndRename(volumeID: UInt16,
                              sourceDirectoryID: UInt32,
                              destDirectoryID: UInt32,
                              sourcePath: String,
                              destPath: String = "",
                              newName: String,
                              pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .moveAndRename)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(sourceDirectoryID)
        cmd.writeUInt32(destDirectoryID)
        try cmd.writePathname(sourcePath, type: pathType)
        try cmd.writePathname(destPath, type: pathType)
        try cmd.writePathname(newName, type: pathType)
        cmd.padToEven()
        return cmd.build()
    }

    /// FPSetFileDirParms - Set file or directory parameters (e.g., FinderInfo, timestamps)
    /// Parameters must be written in bitmap order: creationDate, modificationDate, backupDate, finderInfo
    static func setFileDirParams(volumeID: UInt16,
                                  directoryID: UInt32,
                                  path: String,
                                  bitmap: FileBitmap,
                                  creationDate: Date? = nil,
                                  modificationDate: Date? = nil,
                                  backupDate: Date? = nil,
                                  finderInfo: Data? = nil,
                                  pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: .setFileDirParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(bitmap.rawValue)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()

        // Write parameters in bitmap order (bits 0, 1 = attributes, parentDirID not writable)
        // Bit 2: Creation Date
        if bitmap.contains(.creationDate), let date = creationDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 3: Modification Date
        if bitmap.contains(.modificationDate), let date = modificationDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 4: Backup Date
        if bitmap.contains(.backupDate), let date = backupDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 5: Finder Info
        if bitmap.contains(.finderInfo), let info = finderInfo {
            cmd.writeData(info)
        }
        return cmd.build()
    }

    /// FPSetFileParms (30) / FPSetDirParms (29) - Set or clear file/directory attributes (bitmap bit 0).
    /// Per Inside AppleTalk Ch. 13 (pp. 13-136, 13-139), bit 15 (0x8000) sets specified bits when 1 and clears them when 0.
    static func setAttributes(volumeID: UInt16,
                              directoryID: UInt32,
                              path: String,
                              isDirectory: Bool,
                              attributes: AFPFileInfo.FileAttributes,
                              set: Bool,
                              pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(command: isDirectory ? .setDirParams : .setFileParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(FileBitmap.attributes.rawValue)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()
        let mask = attributes.rawValue & ~AFPFileInfo.FileAttributes.setClear.rawValue
        let wireValue: UInt16 = set ? (mask | AFPFileInfo.FileAttributes.setClear.rawValue) : mask
        cmd.writeUInt16(wireValue)
        return cmd.build()
    }

    // MARK: - Fork Commands

    /// FPOpenFork - Open a file fork for reading/writing
    /// Note: FPOpenFork has Flag byte immediately after command (no padding)
    static func openFork(volumeID: UInt16,
                          directoryID: UInt32,
                          path: String,
                          resourceFork: Bool = false,
                          accessMode: ForkAccessMode,
                          pathType: PathnameType = .longName) throws -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .openFork)

        var flags: UInt8 = 0
        if resourceFork {
            flags |= 0x80  // Flag: 0x80 = resource fork, 0x00 = data fork
        }
        cmd.writeUInt8(flags)

        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)

        // Bitmap for fork parameters to return (0 = no extra params needed)
        // We already get file length from getFileDirParams
        let forkBitmap: UInt16 = 0x0000
        cmd.writeUInt16(forkBitmap)

        cmd.writeUInt16(accessMode.rawValue)
        try cmd.writePathname(path, type: pathType)
        cmd.padToEven()  // AFP 2.x requires even-byte alignment
        return cmd.build()
    }

    /// FPCloseFork - Close an open fork
    static func closeFork(forkRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeFork)
        cmd.writeUInt16(forkRefNum)
        return cmd.build()
    }

    /// `FPGetForkParms` (`0x0E`) — Retrieve live open-fork parameters (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-89).
    static func getForkParams(forkRefNum: UInt16, bitmap: FileBitmap) -> Data {
        var cmd = AFPCommandBuilder(command: .getForkParams)
        cmd.writeUInt16(forkRefNum)
        cmd.writeUInt16(bitmap.rawValue)
        return cmd.build()
    }

    /// FPRead - Read from a fork (32-bit offset/length for AFP 2.x)
    static func read(forkRefNum: UInt16,
                     offset: Int32,
                     length: Int32,
                     newLineMask: UInt8 = 0,
                     newLineChar: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .read)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        cmd.writeUInt8(newLineMask)
        cmd.writeUInt8(newLineChar)
        return cmd.build()
    }

    /// `FPReadExt` (`0x3C`, AFP 3.0+) — 64-bit fork read (*Apple Filing Protocol Reference*).
    static func readExt(forkRefNum: UInt16, offset: Int64, length: Int64) -> Data {
        var cmd = AFPCommandBuilder(command: .readExt)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt64(offset)
        cmd.writeInt64(length)
        return cmd.build()
    }

    /// FPWrite - Write to a fork (32-bit offset/length for AFP 2.x)
    /// Note: The actual data is sent via DSI Write, not in this command
    /// Note: FPWrite has Flag byte immediately after command (no padding)
    static func write(forkRefNum: UInt16,
                      offset: Int32,
                      length: Int32,
                      flag: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .write)
        cmd.writeUInt8(flag)  // Flag: 0x80 = offset relative to end of fork
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        return cmd.build()
    }

    /// `FPWriteExt` (`0x3D`, AFP 3.0+) — 64-bit fork write header (body sent via DSI Write;
    /// *Apple Filing Protocol Reference*).
    static func writeExt(forkRefNum: UInt16, offset: Int64, length: Int64, flag: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .writeExt)
        cmd.writeUInt8(flag)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt64(offset)
        cmd.writeInt64(length)
        return cmd.build()
    }

    /// FPFlushFork - Flush fork to disk
    static func flushFork(forkRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .flushFork)
        cmd.writeUInt16(forkRefNum)
        return cmd.build()
    }

    /// `FPSyncFork` (`0x4F`, AFP 3.2+) — Durably sync fork data and metadata (*Apple Filing Protocol Reference*).
    static func syncFork(forkRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .syncFork)
        cmd.writeUInt16(forkRefNum)
        return cmd.build()
    }

    /// FPSetForkParms - Set fork parameters (e.g., fork length for truncation)
    /// Data fork bitmaps: 0x0200 = DataForkLen (32-bit), 0x0800 = ExtDataForkLen (64-bit)
    /// Resource fork bitmaps: 0x0400 = RsrcForkLen (32-bit), 0x4000 = ExtRsrcForkLen (64-bit)
    static func setForkParams(forkRefNum: UInt16, dataForkLength: Int64, resourceFork: Bool = false) -> Data {
        var cmd = AFPCommandBuilder(command: .setForkParams)
        cmd.writeUInt16(forkRefNum)

        let clampedLength = max(Int64(0), dataForkLength)
        // Use 32-bit length for Classic Mac compatibility (AFP 2.x)
        // Only use 64-bit if length exceeds 32-bit max
        if clampedLength <= Int64(Int32.max) {
            cmd.writeUInt16(resourceFork ? 0x0400 : 0x0200)
            cmd.writeInt32(Int32(clampedLength))
        } else {
            cmd.writeUInt16(resourceFork ? 0x4000 : 0x0800)
            cmd.writeInt64(clampedLength)
        }
        return cmd.build()
    }

    // MARK: - Byte Range Lock

    /// FPByteRangeLock - Lock or unlock a range of bytes in a fork
    /// Note: FPByteRangeLock has Flags byte immediately after command (no padding)
    /// Per Inside AppleTalk Ch. 13: bit 0 (0x01) = Unlock (0=lock, 1=unlock), bit 7 (0x80) = StartEndFlag (0=from start, 1=from end)
    static func byteRangeLock(forkRefNum: UInt16,
                               offset: Int32,
                               length: Int32,
                               flags: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .byteRangeLock)
        cmd.writeUInt8(flags)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        return cmd.build()
    }

    // MARK: - Desktop Database Commands

    /// FPOpenDT - Open a volume's desktop database
    /// Returns a DTRefNum for use with other desktop database commands
    static func openDT(volumeID: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .openDT)
        cmd.writeUInt16(volumeID)
        return cmd.build()
    }

    /// FPCloseDT - Close a desktop database
    static func closeDT(dtRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeDT)
        cmd.writeUInt16(dtRefNum)
        return cmd.build()
    }

    /// FPGetIcon - Get icon data by creator/type/iconType
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from FPOpenDT
    ///   - creator: File creator code (e.g., 'ttxt' for SimpleText)
    ///   - fileType: File type code (e.g., 'TEXT')
    ///   - iconType: Icon type (1=ICN#, 2=icl4, 3=icl8, 4=ics#, 5=ics4, 6=ics8)
    ///   - length: Maximum bytes to return (should match expected icon size)
    static func getIcon(dtRefNum: UInt16,
                        creator: Utilities.FourCharCode,
                        fileType: Utilities.FourCharCode,
                        iconType: UInt8,
                        length: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .getIcon)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeData(fileType.data)
        cmd.writeUInt8(iconType)
        cmd.writeUInt8(0)  // Pad
        cmd.writeUInt16(length)
        return cmd.build()
    }

    /// FPGetIconInfo - Enumerate icons registered for a creator
    /// Call repeatedly with increasing iconIndex (starting at 1) until error
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from FPOpenDT
    ///   - creator: File creator code to enumerate icons for
    ///   - iconIndex: 1-based index of icon to retrieve (start at 1)
    static func getIconInfo(dtRefNum: UInt16,
                            creator: Utilities.FourCharCode,
                            iconIndex: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .getIconInfo)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeUInt16(iconIndex)
        return cmd.build()
    }

    /// Build an `FPAddIcon` (`0xC0` / `192`) 20-byte command block (bitmap travels via ASP/DSI Write).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-53–13-54; verified against `ASIP 6.2.0 AddIcon @ 10079a28`
    /// (`1 <= bitmapSize <= 1024`).
    static func addIcon(
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        fileType: Utilities.FourCharCode,
        iconType: UInt8,
        iconTag: UInt32,
        bitmapSize: UInt16
    ) -> Data {
        var cmd = AFPCommandBuilder(command: .addIcon)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeData(fileType.data)
        cmd.writeUInt8(iconType)
        cmd.writeUInt8(0) // Pad
        cmd.writeUInt32(iconTag)
        cmd.writeUInt16(bitmapSize)
        return cmd.build()
    }

    /// Build an `FPAddAPPL` (`0x35` / `53`) command block (*Inside AppleTalk* Ch. 13 pp. 13-51–13-52).
    static func addAPPL(
        dtRefNum: UInt16,
        directoryID: UInt32,
        creator: Utilities.FourCharCode,
        applTag: UInt32,
        path: String
    ) throws -> Data {
        var cmd = AFPCommandBuilder(command: .addAPPL)
        cmd.writeUInt16(dtRefNum)
        cmd.writeUInt32(directoryID)
        cmd.writeData(creator.data)
        cmd.writeUInt32(applTag)
        try cmd.writePathname(path, type: .longName)
        return cmd.build()
    }

    /// Build an `FPRemoveAPPL` (`0x36` / `54`) command block (*Inside AppleTalk* Ch. 13 pp. 13-128–13-129).
    static func removeAPPL(
        dtRefNum: UInt16,
        directoryID: UInt32,
        creator: Utilities.FourCharCode,
        path: String
    ) throws -> Data {
        var cmd = AFPCommandBuilder(command: .removeAPPL)
        cmd.writeUInt16(dtRefNum)
        cmd.writeUInt32(directoryID)
        cmd.writeData(creator.data)
        try cmd.writePathname(path, type: .longName)
        return cmd.build()
    }

    /// Build an `FPGetAPPL` (`0x37` / `55`) command block (*Inside AppleTalk* Ch. 13 pp. 13-79–13-80;
    /// verified against `ASIP 6.2.0 GetAPPL @ 1007d6fc`: `applIndex == 0` retrieves first mapping, `>= 1` enumerates).
    static func getAPPL(
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        applIndex: UInt16,
        bitmap: FileBitmap
    ) -> Data {
        var cmd = AFPCommandBuilder(command: .getAPPL)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeUInt16(applIndex)
        cmd.writeUInt16(bitmap.rawValue)
        return cmd.build()
    }

    /// Build an `FPAddComment` (`0x38` / `56`) command block (*Inside AppleTalk* Ch. 13 pp. 13-52–13-53;
    /// verified against `ASIP 6.2.0 AddComment @ 100792b8`: comment Pascal string aligned to even offset, max 199 bytes).
    static func addComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String,
        comment: String
    ) throws -> Data {
        var cmd = AFPCommandBuilder(command: .addComment)
        cmd.writeUInt16(dtRefNum)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(path, type: .longName)
        cmd.padToEven()
        let encoded = MacRomanCodec.encodeWithReplacement(comment).prefix(199)
        cmd.writeUInt8(UInt8(encoded.count))
        cmd.writeData(encoded)
        return cmd.build()
    }

    /// Build an `FPRemoveComment` (`0x39` / `57`) command block (*Inside AppleTalk* Ch. 13 pp. 13-129–13-130).
    static func removeComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String
    ) throws -> Data {
        var cmd = AFPCommandBuilder(command: .removeComment)
        cmd.writeUInt16(dtRefNum)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(path, type: .longName)
        return cmd.build()
    }

    /// Build an `FPGetComment` (`0x3A` / `58`) command block (*Inside AppleTalk* Ch. 13 pp. 13-81–13-82;
    /// verified against `ASIP 6.2.0 GetComment @ 1007dce4`).
    static func getComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String
    ) throws -> Data {
        var cmd = AFPCommandBuilder(command: .getComment)
        cmd.writeUInt16(dtRefNum)
        cmd.writeUInt32(directoryID)
        try cmd.writePathname(path, type: .longName)
        return cmd.build()
    }
}

// MARK: - Response Parsers (delegating to canonical AFPBinaryDecoder)

extension AFPCommandBuilder {

    /// Parse FPGetSrvrParms response - returns list of volume names
    static func parseServerParams(data: Data, useUTF8: Bool = false) throws -> (serverTime: Date, volumes: [(name: String, hasPassword: Bool)]) {
        let result = try AFPBinaryDecoder.parseServerParams(data, useUTF8: useUTF8)
        return (serverTime: result.serverTime, volumes: result.volumes)
    }

    /// Parse FPOpenVol response - returns volume ID and parameters
    static func parseOpenVolume(data: Data, bitmap: VolumeBitmap, useUTF8: Bool = false) throws -> AFPVolumeInfo {
        return try AFPBinaryDecoder.parseOpenVolume(data, bitmap: bitmap, useUTF8: useUTF8)
    }

    /// Parse `FPGetForkParms` (`0x0E`) reply extracting the requested fork length (32-bit or 64-bit).
    static func parseGetForkLength(data: Data) throws -> Int64 {
        return try AFPBinaryDecoder.parseGetForkLength(data)
    }

    /// Parse FPOpenFork response - returns fork reference number
    static func parseOpenFork(data: Data) throws -> (forkRefNum: UInt16, forkLength: Int64) {
        let result = try AFPBinaryDecoder.parseOpenFork(data)
        return (forkRefNum: result.forkRefNum, forkLength: result.forkLength)
    }

    /// Parse FPOpenDT response - returns desktop database reference number
    static func parseOpenDT(data: Data) throws -> UInt16 {
        return try AFPBinaryDecoder.parseOpenDT(data)
    }

    /// Parse FPGetIcon response - returns actual icon data
    static func parseGetIcon(data: Data) throws -> Data {
        return AFPBinaryDecoder.parseGetIcon(data)
    }

    /// Icon info returned by FPGetIconInfo
    public typealias IconInfo = AFPBinaryDecoder.IconInfo

    /// Parse FPGetIconInfo response - returns icon metadata
    public static func parseGetIconInfo(data: Data) throws -> IconInfo {
        return try AFPBinaryDecoder.parseGetIconInfo(data)
    }

    /// Parse an `FPGetSrvrMsg` (`afpGetSrvrMsg`, command `0x26`) reply block.
    ///
    /// Spec: *AppleTalk Filing Protocol Version 2.1* (1992), pp. 13–14; *AFP Reference* (AFP 3.0+).
    /// Reply wire layout (big-endian):
    /// - Bytes 0..1: `MessageType` (`0` = login greeting, `1` = server message)
    /// - Bytes 2..3: `MessageBitmap` (bit 0 `0x0001` = message present; bit 1 `0x0002` = UTF-8 encoding)
    /// - Bytes 4...: Present only when bit 0 (`0x0001`) is set:
    ///   - Bit 1 clear (AFP 2.1/2.2 MacRoman): 1-byte unsigned length (`UInt8`, max 199 bytes / `Str199`) + MacRoman bytes.
    ///   - Bit 1 set (AFP 3.0+ UTF-8): 2-byte big-endian unsigned length (`UInt16`) + UTF-8 bytes.
    ///   - Zero length (`0x00` or `0x00 0x00`) signals no message available under `kFPNoErr` (`0`).
    public static func parseServerMessage(data: Data) throws -> AFPServerMessageReply {
        // Fixed reply header is 4 bytes: MessageType (2) + MessageBitmap (2)
        guard data.count >= 4 else {
            throw AFPError.protocolError("FPGetSrvrMsg reply too short (\(data.count) bytes, need at least 4)")
        }
        let base = data.startIndex
        // Offset 0..1: Echoed MessageType (only 0 = login and 1 = server are defined by AFP 2.1 p. 14)
        let rawType = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        guard let msgType = AFPServerMessageType(rawValue: rawType) else {
            throw AFPError.protocolError("FPGetSrvrMsg reply has invalid MessageType \(rawType)")
        }
        // Offset 2..3: Echoed MessageBitmap
        let rawBitmap = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let bitmap = AFPServerMessageBitmap(rawValue: rawBitmap)

        // If bit 0 (0x0001) is clear, no ServerMessage string follows in the reply block
        guard bitmap.contains(.message) else {
            return AFPServerMessageReply(type: msgType, bitmap: bitmap, message: "", rawBytes: Data())
        }

        let offset = base + 4
        let rawBytes: Data
        let decoded: String

        if bitmap.contains(.utf8Message) {
            // AFP 3.0+ kUTF8SrvrMsg (bitmap bit 1 = 0x0002): 2-byte big-endian length prefix + UTF-8 bytes
            guard data.count >= 6 else {
                throw AFPError.protocolError("FPGetSrvrMsg UTF-8 reply truncated (missing 2-byte length)")
            }
            let length = Int(UInt16(data[offset]) << 8 | UInt16(data[offset + 1]))
            let payloadStart = offset + 2
            guard data.endIndex - payloadStart >= length else {
                throw AFPError.protocolError("FPGetSrvrMsg UTF-8 reply truncated (expected \(length) bytes, got \(data.endIndex - payloadStart))")
            }
            rawBytes = Data(data[payloadStart..<(payloadStart + length)])
            decoded = String(decoding: rawBytes, as: UTF8.self)
        } else {
            // AFP 2.1/2.2 MacRoman (bitmap bit 1 clear): 1-byte Pascal length (Str199) + MacRoman bytes
            guard data.count >= 5 else {
                throw AFPError.protocolError("FPGetSrvrMsg MacRoman reply truncated (missing 1-byte length)")
            }
            let length = Int(data[offset])
            let payloadStart = offset + 1
            guard data.endIndex - payloadStart >= length else {
                throw AFPError.protocolError("FPGetSrvrMsg MacRoman reply truncated (expected \(length) bytes, got \(data.endIndex - payloadStart))")
            }
            rawBytes = Data(data[payloadStart..<(payloadStart + length)])
            decoded = MacRomanCodec.decode(rawBytes) ?? String(decoding: rawBytes, as: UTF8.self)
        }

        // Classic Mac OS AppleShare servers separate lines with CR (0x0D); normalize CRLF and CR to LF.
        // Pure-Swift scalar pass keeps WASI (FoundationEssentials, no NSString bridging) green.
        var normalized = ""
        normalized.reserveCapacity(decoded.count)
        var prevWasCR = false
        for scalar in decoded.unicodeScalars {
            if scalar == "\r" {
                normalized.append("\n")
                prevWasCR = true
            } else if scalar == "\n" && prevWasCR {
                prevWasCR = false
            } else {
                normalized.unicodeScalars.append(scalar)
                prevWasCR = false
            }
        }

        return AFPServerMessageReply(
            type: msgType,
            bitmap: bitmap,
            message: normalized,
            rawBytes: rawBytes
        )
    }
}
