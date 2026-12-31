// CPostQuantum.h
//
// ML-DSA-65 (FIPS 204) and ML-KEM-768 (FIPS 203) from the BoringSSL copy in swift-nio-ssl.
//
// swift-crypto has both, but on macOS it hands over to CryptoKit, where they need macOS 26. This
// shim gives every platform the same code. Private keys are passed as the seeds they come from.

#ifndef C_POST_QUANTUM_H
#define C_POST_QUANTUM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// FIPS 204, table 2 (sizes) and section 3.6.3 (32-byte seed as private key).
#define CPQ_MLDSA65_SEED_BYTES 32
#define CPQ_MLDSA65_PUBLIC_KEY_BYTES 1952
#define CPQ_MLDSA65_SIGNATURE_BYTES 3309

// FIPS 203, table 3 (sizes) and section 7.1 (64-byte seed d || z).
#define CPQ_MLKEM768_SEED_BYTES 64
#define CPQ_MLKEM768_PUBLIC_KEY_BYTES 1184
#define CPQ_MLKEM768_CIPHERTEXT_BYTES 1088
#define CPQ_MLKEM768_SHARED_SECRET_BYTES 32

// Every function returns false on failure and then leaves the output unspecified.

/// Derives the public key (FIPS 204 algorithm 6, ML-DSA.KeyGen_internal).
bool cpq_mldsa65_public_key(uint8_t out[CPQ_MLDSA65_PUBLIC_KEY_BYTES], const uint8_t seed[CPQ_MLDSA65_SEED_BYTES]);

/// Signs with fresh randomness (FIPS 204 algorithm 2, ML-DSA.Sign, "hedged"). `context` has at
/// most 255 bytes.
bool cpq_mldsa65_sign(uint8_t out[CPQ_MLDSA65_SIGNATURE_BYTES], const uint8_t seed[CPQ_MLDSA65_SEED_BYTES],
                      const uint8_t *message, size_t message_len, const uint8_t *context, size_t context_len);

/// Verifies a signature (FIPS 204 algorithm 3, ML-DSA.Verify). False too for a malformed key.
bool cpq_mldsa65_verify(const uint8_t signature[CPQ_MLDSA65_SIGNATURE_BYTES],
                        const uint8_t public_key[CPQ_MLDSA65_PUBLIC_KEY_BYTES],
                        const uint8_t *message, size_t message_len, const uint8_t *context, size_t context_len);

/// Derives the encapsulation key (FIPS 203 algorithm 16, ML-KEM.KeyGen_internal).
bool cpq_mlkem768_public_key(uint8_t out[CPQ_MLKEM768_PUBLIC_KEY_BYTES], const uint8_t seed[CPQ_MLKEM768_SEED_BYTES]);

/// Creates a shared secret for the owner of `public_key` (FIPS 203 algorithm 20). False if the key
/// fails the check of section 7.2.
bool cpq_mlkem768_encapsulate(uint8_t out_ciphertext[CPQ_MLKEM768_CIPHERTEXT_BYTES],
                              uint8_t out_secret[CPQ_MLKEM768_SHARED_SECRET_BYTES],
                              const uint8_t public_key[CPQ_MLKEM768_PUBLIC_KEY_BYTES]);

/// Recovers the shared secret (FIPS 203 algorithm 21). An altered ciphertext gives an unrelated
/// secret, not an error (implicit rejection).
bool cpq_mlkem768_decapsulate(uint8_t out_secret[CPQ_MLKEM768_SHARED_SECRET_BYTES],
                              const uint8_t ciphertext[CPQ_MLKEM768_CIPHERTEXT_BYTES],
                              const uint8_t seed[CPQ_MLKEM768_SEED_BYTES]);

#ifdef __cplusplus
}
#endif

#endif
