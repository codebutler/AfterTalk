// bigint_math.c
// CBigIntMath
//
// Zero-dependency C99 64-bit CIOS Montgomery modular exponentiation (4-bit fixed window)
// for AFP DHX2/DHCAST128 (`AFPProtocol.BigUInt`) and ARD 1.2 512-bit DHEX (`ANACrypto`).
//
// Keeps multi-limb Diffie-Hellman exponentiation fast (~1-35 ms) even in unoptimized
// Swift Debug builds so DH handshakes and tests never starve Swift's cooperative thread pool.

#include "CBigIntMath.h"

#include <stdlib.h>
#include <string.h>

#if defined(__SIZEOF_INT128__)
typedef unsigned __int128 u128_t;
#else
/// Portable 64x64 -> 128-bit multiply fallback for 32-bit targets (e.g. wasm32).
static inline void mul64_full(uint64_t a, uint64_t b, uint64_t *hi, uint64_t *lo) {
    uint64_t a_lo = (uint32_t)a;
    uint64_t a_hi = a >> 32;
    uint64_t b_lo = (uint32_t)b;
    uint64_t b_hi = b >> 32;

    uint64_t p00 = a_lo * b_lo;
    uint64_t p01 = a_lo * b_hi;
    uint64_t p10 = a_hi * b_lo;
    uint64_t p11 = a_hi * b_hi;

    uint64_t mid = (p00 >> 32) + (uint32_t)p01 + (uint32_t)p10;
    *lo = (p00 & 0xFFFFFFFFULL) | (mid << 32);
    *hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
}
#endif

static void secure_zero(uint64_t *ptr, size_t count) {
    volatile uint64_t *v = (volatile uint64_t *)ptr;
    for (size_t i = 0; i < count; i++) {
        v[i] = 0;
    }
}

/// CIOS Montgomery multiplication: `out = a * b * R^(-1) mod m`, where `R = 2^(64*n)`.
/// `out` may alias `a` or `b` because intermediate accumulation uses `scratch[n + 2]`.
static void mont_mul_u64(
    const uint64_t *a,
    const uint64_t *b,
    const uint64_t *m,
    size_t n,
    uint64_t m0inv,
    uint64_t *scratch,
    uint64_t *out
) {
    memset(scratch, 0, (n + 2) * sizeof(uint64_t));

    for (size_t i = 0; i < n; i++) {
        uint64_t ai = a[i];
        uint64_t carry = 0;

        for (size_t j = 0; j < n; j++) {
#if defined(__SIZEOF_INT128__)
            u128_t acc = (u128_t)ai * (u128_t)b[j] + (u128_t)scratch[j] + (u128_t)carry;
            scratch[j] = (uint64_t)acc;
            carry = (uint64_t)(acc >> 64);
#else
            uint64_t hi, lo;
            mul64_full(ai, b[j], &hi, &lo);
            uint64_t s1 = scratch[j] + lo;
            uint64_t c1 = (s1 < scratch[j]) ? 1ULL : 0ULL;
            uint64_t s2 = s1 + carry;
            uint64_t c2 = (s2 < s1) ? 1ULL : 0ULL;
            scratch[j] = s2;
            carry = hi + c1 + c2;
#endif
        }
        uint64_t sn = scratch[n] + carry;
        uint64_t on = (sn < scratch[n]) ? 1ULL : 0ULL;
        scratch[n] = sn;
        scratch[n + 1] = on;

        uint64_t u = scratch[0] * m0inv;
#if defined(__SIZEOF_INT128__)
        u128_t acc0 = (u128_t)u * (u128_t)m[0] + (u128_t)scratch[0];
        carry = (uint64_t)(acc0 >> 64);
#else
        {
            uint64_t hi0, lo0;
            mul64_full(u, m[0], &hi0, &lo0);
            uint64_t s0 = scratch[0] + lo0;
            carry = hi0 + ((s0 < scratch[0]) ? 1ULL : 0ULL);
        }
#endif

        for (size_t j = 1; j < n; j++) {
#if defined(__SIZEOF_INT128__)
            u128_t acc = (u128_t)u * (u128_t)m[j] + (u128_t)scratch[j] + (u128_t)carry;
            scratch[j - 1] = (uint64_t)acc;
            carry = (uint64_t)(acc >> 64);
#else
            uint64_t hi, lo;
            mul64_full(u, m[j], &hi, &lo);
            uint64_t s1 = scratch[j] + lo;
            uint64_t c1 = (s1 < scratch[j]) ? 1ULL : 0ULL;
            uint64_t s2 = s1 + carry;
            uint64_t c2 = (s2 < s1) ? 1ULL : 0ULL;
            scratch[j - 1] = s2;
            carry = hi + c1 + c2;
#endif
        }
        uint64_t s2 = scratch[n] + carry;
        uint64_t o2 = (s2 < scratch[n]) ? 1ULL : 0ULL;
        scratch[n - 1] = s2;
        scratch[n] = scratch[n + 1] + o2;
        scratch[n + 1] = 0;
    }

    // Final conditional subtraction if scratch[0...n] >= m.
    int ge = (scratch[n] != 0);
    if (!ge) {
        ge = 1;
        for (size_t idx = n; idx > 0; idx--) {
            size_t i = idx - 1;
            if (scratch[i] != m[i]) {
                ge = (scratch[i] > m[i]);
                break;
            }
        }
    }

    if (ge) {
        uint64_t borrow = 0;
        for (size_t i = 0; i < n; i++) {
            uint64_t d1 = scratch[i] - m[i];
            uint64_t b1 = (scratch[i] < m[i]) ? 1ULL : 0ULL;
            uint64_t d2 = d1 - borrow;
            uint64_t b2 = (d1 < borrow) ? 1ULL : 0ULL;
            out[i] = d2;
            borrow = b1 + b2;
        }
    } else {
        memcpy(out, scratch, n * sizeof(uint64_t));
    }
}

int aftertalk_montgomery_pow_u64(
    const uint64_t *base,
    size_t base_len,
    const uint64_t *exp,
    size_t exp_len,
    const uint64_t *mod,
    size_t n,
    uint64_t *out
) {
    if (mod == NULL || out == NULL || n == 0 || (mod[0] & 1ULL) == 0) {
        return 0;
    }
    if (base_len > n) {
        return 0;
    }

    // Trim trailing zero limbs from exponent.
    while (exp_len > 0 && exp != NULL && exp[exp_len - 1] == 0) {
        exp_len--;
    }

    // Handle mod == 1 -> result is always 0.
    int mod_is_one = (mod[0] == 1ULL);
    for (size_t i = 1; i < n && mod_is_one; i++) {
        if (mod[i] != 0) mod_is_one = 0;
    }
    if (mod_is_one) {
        memset(out, 0, n * sizeof(uint64_t));
        return 1;
    }

    // Handle exp == 0 -> result is 1.
    if (exp_len == 0 || exp == NULL) {
        memset(out, 0, n * sizeof(uint64_t));
        out[0] = 1ULL;
        return 1;
    }

    // Handle base == 0 -> result is 0.
    int base_is_zero = 1;
    for (size_t i = 0; i < base_len; i++) {
        if (base != NULL && base[i] != 0) {
            base_is_zero = 0;
            break;
        }
    }
    if (base_is_zero) {
        memset(out, 0, n * sizeof(uint64_t));
        return 1;
    }

    // Compute m0inv = -mod[0]^(-1) mod 2^64 via Newton-Raphson (6 iterations).
    uint64_t m0 = mod[0];
    uint64_t inv = 1ULL;
    for (int i = 0; i < 6; i++) {
        inv = inv * (2ULL - m0 * inv);
    }
    uint64_t m0inv = 0ULL - inv;

    // Single heap allocation for all working buffers:
    // scratch (n+2) + r2 (n) + base_pad (n) + one (n) + res (n) + tmp (n) + table (16*n)
    size_t total_limbs = (n + 2) + (21 * n);
    uint64_t *arena = (uint64_t *)calloc(total_limbs, sizeof(uint64_t));
    if (arena == NULL) {
        return 0;
    }

    uint64_t *scratch  = arena;
    uint64_t *r2       = scratch + (n + 2);
    uint64_t *base_pad = r2 + n;
    uint64_t *one      = base_pad + n;
    uint64_t *res      = one + n;
    uint64_t *tmp      = res + n;
    uint64_t *table    = tmp + n; // 16 * n limbs

    for (size_t i = 0; i < base_len; i++) {
        base_pad[i] = base[i];
    }
    one[0] = 1ULL;

    // Compute R^2 mod mod where R = 2^(64*n) by doubling 1 (2 * 64 * n) times mod mod.
    r2[0] = 1ULL;
    size_t total_doubles = 2 * n * 64;
    for (size_t step = 0; step < total_doubles; step++) {
        uint64_t carry = 0;
        for (size_t i = 0; i < n; i++) {
            uint64_t v = r2[i];
            r2[i] = (v << 1) | carry;
            carry = v >> 63;
        }
        int ge = (carry != 0);
        if (!ge) {
            ge = 1;
            for (size_t idx = n; idx > 0; idx--) {
                size_t i = idx - 1;
                if (r2[i] != mod[i]) {
                    ge = (r2[i] > mod[i]);
                    break;
                }
            }
        }
        if (ge) {
            uint64_t borrow = 0;
            for (size_t i = 0; i < n; i++) {
                uint64_t d1 = r2[i] - mod[i];
                uint64_t b1 = (r2[i] < mod[i]) ? 1ULL : 0ULL;
                uint64_t d2 = d1 - borrow;
                uint64_t b2 = (d1 < borrow) ? 1ULL : 0ULL;
                r2[i] = d2;
                borrow = b1 + b2;
            }
        }
    }

    // Precompute 4-bit fixed window table: table[k] = base^k * R mod mod for k = 0..15.
    mont_mul_u64(one, r2, mod, n, m0inv, scratch, table);
    mont_mul_u64(base_pad, r2, mod, n, m0inv, scratch, table + n);
    for (size_t k = 2; k < 16; k++) {
        mont_mul_u64(table + (k - 1) * n, table + n, mod, n, m0inv, scratch, table + k * n);
    }

    memcpy(res, table, n * sizeof(uint64_t));

    // Find bit width of exponent.
    uint64_t top_limb = exp[exp_len - 1];
    size_t top_bits = 64;
    while (top_bits > 0 && ((top_limb >> (top_bits - 1)) & 1ULL) == 0) {
        top_bits--;
    }
    size_t exp_bits = (exp_len - 1) * 64 + top_bits;
    size_t nibbles = (exp_bits + 3) / 4;

    int started = 0;
    for (size_t idx = nibbles; idx > 0; idx--) {
        size_t nibble = idx - 1;
        size_t bit_off = nibble * 4;
        size_t limb_idx = bit_off >> 6;
        unsigned shift = (unsigned)(bit_off & 63);
        size_t window = (limb_idx < exp_len) ? (size_t)((exp[limb_idx] >> shift) & 0xFULL) : 0;

        if (started) {
            mont_mul_u64(res, res, mod, n, m0inv, scratch, tmp);
            mont_mul_u64(tmp, tmp, mod, n, m0inv, scratch, res);
            mont_mul_u64(res, res, mod, n, m0inv, scratch, tmp);
            mont_mul_u64(tmp, tmp, mod, n, m0inv, scratch, res);
            if (window != 0) {
                mont_mul_u64(res, table + window * n, mod, n, m0inv, scratch, tmp);
                memcpy(res, tmp, n * sizeof(uint64_t));
            }
        } else if (window != 0) {
            memcpy(res, table + window * n, n * sizeof(uint64_t));
            started = 1;
        }
    }

    // Exit Montgomery domain: out = res * 1 * R^(-1) mod mod.
    mont_mul_u64(res, one, mod, n, m0inv, scratch, out);

    secure_zero(arena, total_limbs);
    free(arena);
    return 1;
}
