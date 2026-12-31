#include "CPostQuantum.h"

#include <CNIOBoringSSL.h>
#include <CNIOBoringSSL_mldsa.h>
#include <CNIOBoringSSL_mlkem.h>

// The expanded private keys take up to 32 KB. They live on the heap, because the threads that call
// this may have small stacks (512 KB on macOS), and are wiped before they are released.

static struct MLDSA65_private_key *mldsa65_expand(const uint8_t *seed) {
    struct MLDSA65_private_key *key = OPENSSL_malloc(sizeof(*key));
    if (key != NULL && !MLDSA65_private_key_from_seed(key, seed, CPQ_MLDSA65_SEED_BYTES)) {
        OPENSSL_free(key);
        key = NULL;
    }
    return key;
}

static struct MLKEM768_private_key *mlkem768_expand(const uint8_t *seed) {
    struct MLKEM768_private_key *key = OPENSSL_malloc(sizeof(*key));
    if (key != NULL && !MLKEM768_private_key_from_seed(key, seed, CPQ_MLKEM768_SEED_BYTES)) {
        OPENSSL_free(key);
        key = NULL;
    }
    return key;
}

// OPENSSL_free clears the memory itself; the explicit call does not depend on that.
static void wipe_and_free(void *key, size_t size) {
    OPENSSL_cleanse(key, size);
    OPENSSL_free(key);
}

bool cpq_mldsa65_public_key(uint8_t *out, const uint8_t *seed) {
    struct MLDSA65_private_key *key = mldsa65_expand(seed);
    struct MLDSA65_public_key *public_key = OPENSSL_malloc(sizeof(*public_key));
    CBB cbb;
    size_t written = 0;
    bool ok = key != NULL && public_key != NULL &&
              MLDSA65_public_from_private(public_key, key) &&
              CBB_init_fixed(&cbb, out, CPQ_MLDSA65_PUBLIC_KEY_BYTES) &&
              MLDSA65_marshal_public_key(&cbb, public_key) &&
              CBB_finish(&cbb, NULL, &written) &&
              written == CPQ_MLDSA65_PUBLIC_KEY_BYTES;
    if (key != NULL) wipe_and_free(key, sizeof(*key));
    OPENSSL_free(public_key);
    return ok;
}

bool cpq_mldsa65_sign(uint8_t *out, const uint8_t *seed, const uint8_t *message, size_t message_len,
                      const uint8_t *context, size_t context_len) {
    struct MLDSA65_private_key *key = mldsa65_expand(seed);
    if (key == NULL) return false;
    bool ok = MLDSA65_sign(out, key, message, message_len, context, context_len) == 1;
    wipe_and_free(key, sizeof(*key));
    return ok;
}

bool cpq_mldsa65_verify(const uint8_t *signature, const uint8_t *public_key_bytes, const uint8_t *message,
                        size_t message_len, const uint8_t *context, size_t context_len) {
    struct MLDSA65_public_key *public_key = OPENSSL_malloc(sizeof(*public_key));
    if (public_key == NULL) return false;
    CBS cbs;
    CBS_init(&cbs, public_key_bytes, CPQ_MLDSA65_PUBLIC_KEY_BYTES);
    bool ok = MLDSA65_parse_public_key(public_key, &cbs) == 1 && CBS_len(&cbs) == 0 &&
              MLDSA65_verify(public_key, signature, CPQ_MLDSA65_SIGNATURE_BYTES, message, message_len,
                             context, context_len) == 1;
    OPENSSL_free(public_key);
    return ok;
}

bool cpq_mlkem768_public_key(uint8_t *out, const uint8_t *seed) {
    struct MLKEM768_private_key *key = mlkem768_expand(seed);
    if (key == NULL) return false;
    struct MLKEM768_public_key *public_key = OPENSSL_malloc(sizeof(*public_key));
    CBB cbb;
    size_t written = 0;
    bool ok = false;
    if (public_key != NULL) {
        MLKEM768_public_from_private(public_key, key);
        ok = CBB_init_fixed(&cbb, out, CPQ_MLKEM768_PUBLIC_KEY_BYTES) &&
             MLKEM768_marshal_public_key(&cbb, public_key) &&
             CBB_finish(&cbb, NULL, &written) &&
             written == CPQ_MLKEM768_PUBLIC_KEY_BYTES;
    }
    wipe_and_free(key, sizeof(*key));
    OPENSSL_free(public_key);
    return ok;
}

bool cpq_mlkem768_encapsulate(uint8_t *out_ciphertext, uint8_t *out_secret, const uint8_t *public_key_bytes) {
    struct MLKEM768_public_key *public_key = OPENSSL_malloc(sizeof(*public_key));
    if (public_key == NULL) return false;
    CBS cbs;
    CBS_init(&cbs, public_key_bytes, CPQ_MLKEM768_PUBLIC_KEY_BYTES);
    bool ok = MLKEM768_parse_public_key(public_key, &cbs) == 1 && CBS_len(&cbs) == 0;
    if (ok) MLKEM768_encap(out_ciphertext, out_secret, public_key);
    OPENSSL_free(public_key);
    return ok;
}

bool cpq_mlkem768_decapsulate(uint8_t *out_secret, const uint8_t *ciphertext, const uint8_t *seed) {
    struct MLKEM768_private_key *key = mlkem768_expand(seed);
    if (key == NULL) return false;
    bool ok = MLKEM768_decap(out_secret, ciphertext, CPQ_MLKEM768_CIPHERTEXT_BYTES, key) == 1;
    wipe_and_free(key, sizeof(*key));
    return ok;
}
