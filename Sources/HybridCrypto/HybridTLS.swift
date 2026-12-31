// HybridTLS.swift
// HybridCrypto
//
// Post-quantum key agreement for TLS 1.3 connections.

#if !os(WASI)

public import NIOSSL

extension TLSConfiguration {
    /// Offers X25519MLKEM768 (draft-ietf-tls-ecdhe-mlkem, group 0x11EC) first, so that traffic recorded
    /// today stays unreadable to a later quantum computer.
    ///
    /// NIOSSL's own list has only classical groups. Those follow as a fallback for servers and
    /// clients that lack the hybrid one: TLS negotiates the group under the protection of the
    /// handshake (RFC 8446 section 4.2.7), and the certificates are classical either way.
    public mutating func preferHybridKeyExchange() {
        curves = [.x25519_MLKEM768, .x25519, .secp256r1, .secp384r1]
    }

    /// NIOSSL's default client configuration with ``preferHybridKeyExchange()``.
    public static func makeHybridClientConfiguration() -> TLSConfiguration {
        var configuration = makeClientConfiguration()
        configuration.preferHybridKeyExchange()
        return configuration
    }
}

#endif
