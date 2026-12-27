#ifndef CBIGINTMATH_H
#define CBIGINTMATH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Computes `out = (base ^ exp) mod mod` using 64-bit CIOS Montgomery multiplication
/// with a 4-bit fixed window for any odd modulus `mod` (`(mod[0] & 1) == 1`) represented
/// as `n >= 1` little-endian `uint64_t` limbs.
///
/// Preconditions:
/// - `mod` is non-NULL, `n >= 1`, and `(mod[0] & 1) == 1`.
/// - `base` is already reduced (`base < mod`, `base_len <= n`); may be NULL if `base_len == 0`.
/// - `exp` may be NULL if `exp_len == 0` (interpreted as exponent `0`).
/// - `out` is non-NULL with capacity for at least `n` `uint64_t` limbs.
///
/// Returns `1` on success, `0` on invalid arguments or allocation failure.
int aftertalk_montgomery_pow_u64(
    const uint64_t *base,
    size_t base_len,
    const uint64_t *exp,
    size_t exp_len,
    const uint64_t *mod,
    size_t n,
    uint64_t *out
);

#ifdef __cplusplus
}
#endif

#endif /* CBIGINTMATH_H */
