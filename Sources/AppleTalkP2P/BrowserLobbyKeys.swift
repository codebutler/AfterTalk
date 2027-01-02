#if os(WASI)
import AfterTalkChat
import Foundation

@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_lobby_crypto")
private func lobbyCrypto(
    _ operation: Int32, _ input: UnsafeRawPointer?, _ length: Int32,
    _ keys: UnsafeRawPointer?, _ keyLength: Int32, _ signature: UnsafeRawPointer?, _ signatureLength: Int32,
    _ output: UnsafeMutableRawPointer?, _ capacity: Int32
) -> Int32

/// The browser keeps the peer seed and the derived Lobby keys in JavaScript (§11.1 of docs/P2P_PROTOCOL.md).
struct BrowserLobbyKeys: LobbyKeys {
    // Matches lobbyCrypto in crypto/hybrid.mjs.
    private enum Operation: Int32 { case bundle, hash, author, sign, verify, seal, open }

    private static func call(
        _ operation: Operation, _ data: Data = Data(), keys: Data = Data(), signature: Data = Data(), capacity: Int = 4096
    ) -> Data? {
        var output = Data(count: capacity)
        let count = output.withUnsafeMutableBytes { result in
            data.withUnsafeBytes { input in
                keys.withUnsafeBytes { bundle in
                    signature.withUnsafeBytes { sig in
                        lobbyCrypto(
                            operation.rawValue, input.baseAddress, Int32(input.count), bundle.baseAddress, Int32(bundle.count),
                            sig.baseAddress, Int32(sig.count), result.baseAddress, Int32(result.count)
                        )
                    }
                }
            }
        }
        guard count >= 0 else { return nil }
        output.count = Int(count)
        return output
    }

    let publicKeys: Data
    let author: Data

    init() {
        publicKeys = Self.call(.bundle) ?? Data()
        author = Self.call(.author, keys: publicKeys, capacity: 32) ?? Data()
    }

    func author(of publicKeys: Data) -> Data? { Self.call(.author, keys: publicKeys, capacity: 32) }
    func hash(_ data: Data) -> Data { Self.call(.hash, data, capacity: 32) ?? Data() }

    func sign(_ content: Data) throws -> Data {
        guard let result = Self.call(.sign, content) else { throw LobbyService.Problem.isOff }
        return result
    }

    func isValid(_ signature: Data, for content: Data, publicKeys: Data) -> Bool {
        Self.call(.verify, content, keys: publicKeys, signature: signature, capacity: 1)?.first == 1
    }

    func seal(_ plaintext: Data, to publicKeys: Data) throws -> Data {
        guard let result = Self.call(.seal, plaintext, keys: publicKeys, capacity: plaintext.count + 1137)
        else { throw LobbyService.Problem.hasLeft }
        return result
    }

    func open(_ sealed: Data) -> Data? { Self.call(.open, sealed, capacity: sealed.count) }
}

extension NodeIdentity {
    var lobbyKeys: BrowserLobbyKeys { BrowserLobbyKeys() }
}
#endif
