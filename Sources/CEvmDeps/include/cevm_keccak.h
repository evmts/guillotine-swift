#ifndef CEVM_KECCAK_H
#define CEVM_KECCAK_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/// Keccak-256 (Ethereum padding 0x01) of `len` bytes at `in`, written to `out`.
void cevm_keccak256(const uint8_t *in, size_t len, uint8_t out[32]);
#ifdef __cplusplus
}
#endif
#endif
