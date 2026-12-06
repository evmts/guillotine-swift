#ifndef CEVM_KECCAK_H
#define CEVM_KECCAK_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/// Keccak-256 (Ethereum padding 0x01) of `len` bytes at `in`, written to `out`.
/// An empty input returns the constant keccak256("") without permuting.
void cevm_keccak256(const uint8_t *in, size_t len, uint8_t out[32]);
/// Keccak-256 of exactly 32 bytes (a word, e.g. a hashed storage key).
void cevm_keccak256_32(const uint8_t in[32], uint8_t out[32]);
/// Keccak-256 of exactly 64 bytes (the Solidity mapping-slot pattern `key ++ slot`).
void cevm_keccak256_64(const uint8_t in[64], uint8_t out[32]);
/// Keccak-256 of `len` bytes as a 256-bit word in four native 64-bit limbs, least significant
/// first (the layout of the Swift `UInt256`). Uses the fixed-width paths for 0, 32 and 64 bytes.
void cevm_keccak256_word(const uint8_t *in, size_t len, uint64_t out[4]);
#ifdef __cplusplus
}
#endif
#endif
