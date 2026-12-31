import Crypto
import Foundation
import HybridCrypto
import Testing

@Suite("PBKDF2")
struct PBKDF2Tests {
    @Test("PBKDF2-HMAC-SHA256 gives the published results")
    func pbkdf2Vectors() {
        // RFC 7914 section 11, first 32 bytes of each output.
        let vectors: [(String, String, Int, String)] = [
            ("passwd", "salt", 1, "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc"),
            ("Password", "NaCl", 80_000, "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56"),
        ]
        for (password, salt, iterations, expected) in vectors {
            let key = PBKDF2.sha256Key(
                password: Data(password.utf8), salt: Data(salt.utf8), iterations: iterations
            )
            #expect(key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } == expected)
        }
    }
}
