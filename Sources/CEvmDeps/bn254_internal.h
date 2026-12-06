#ifndef CEVM_BN254_INTERNAL_H
#define CEVM_BN254_INTERNAL_H
/* Internal BN254 (alt_bn128) entry points implemented in bn254.cpp on top of mcl.
 * Not part of the public module interface. */
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/// EIP-196 point addition. `in` is exactly 128 bytes (already zero right-padded).
/// Writes 64 bytes and returns 1, or returns 0 for an invalid point encoding.
int cevm_bn254_add(const uint8_t in[128], uint8_t out[64]);

/// EIP-196 scalar multiplication. `in` is exactly 96 bytes (already zero right-padded).
int cevm_bn254_mul(const uint8_t in[96], uint8_t out[64]);

/// EIP-197 pairing check over `k` 192-byte pairs. On valid input returns 1 and sets
/// `*is_one` to 1 when the product of pairings is the identity, else 0.
/// Returns 0 for invalid input (bad field element, off-curve point, G2 not in subgroup).
int cevm_bn254_pairing(const uint8_t *in, size_t k, int *is_one);

#ifdef __cplusplus
}
#endif
#endif
