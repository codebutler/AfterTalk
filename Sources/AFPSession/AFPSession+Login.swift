// AFPSession+Login.swift
// AFPSession

public import AFPProtocol
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AFPSession {
    /// Logs in with a chosen method, encoding the user name and password as the server expects them.
    ///
    /// *AppleTalk Filing Protocol 2.1 and 2.2*, "FPLogin", passes names as Pascal strings in the
    /// Macintosh character set. AFP 3.x servers read the DHCAST128 and DHX2 fields as UTF-8, as Mac OS X
    /// clients send them; the older methods stay MacRoman there too.
    public func login(method: AFPLoginMethod, username: String, password: String) async throws {
        let isUTF8 = await afpClient.afpVersion >= .afp30 && (method == .dhx2 || method == .dhcast128)
        func encoded(_ text: String) -> [UInt8] {
            isUTF8 ? Array(text.utf8) : Array(MacRomanCodec.encode(text) ?? Data(text.utf8))
        }
        var passwordBytes = encoded(password)
        defer { passwordBytes.zeroFill() }
        try await login(method: method, user: encoded(username), password: passwordBytes)
    }
}
