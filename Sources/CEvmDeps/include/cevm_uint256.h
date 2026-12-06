#ifndef CEVM_UINT256_H
#define CEVM_UINT256_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/// 256-bit values are four little-endian 64-bit limbs.

/// quot = num / den and rem = num % den. `den` must be nonzero.
void cevm_divrem256(const uint64_t num[4], const uint64_t den[4], uint64_t quot[4], uint64_t rem[4]);

/// quot = num / den for a one-limb divisor; returns num % den. `den` must be nonzero.
uint64_t cevm_divrem256_by64(const uint64_t num[4], uint64_t den, uint64_t quot[4]);

/// floor((2^128 - 1) / d) - 2^64 for a normalized `d` (top bit set): the Moller-Granlund
/// reciprocal that turns division by `d` into multiplications.
uint64_t cevm_reciprocal64(uint64_t d);

/// rem = num % den for a numerator of `limbs` limbs (at most 8). `den` must be nonzero.
void cevm_mod_wide(const uint64_t *num, size_t limbs, const uint64_t den[4], uint64_t rem[4]);

/// rem = (a * b) % m over the exact 512-bit product. `m` must be nonzero.
void cevm_mulmod256(const uint64_t a[4], const uint64_t b[4], const uint64_t m[4], uint64_t rem[4]);

#ifdef __cplusplus
}
#endif
#endif
