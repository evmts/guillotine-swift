#ifndef CEVM_PRECOMPILES_H
#define CEVM_PRECOMPILES_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/// Hardfork ordinals shared with the Swift `Fork` enum.
enum {
    CEVM_FRONTIER = 0, CEVM_HOMESTEAD = 1, CEVM_TANGERINE = 2, CEVM_SPURIOUS = 3,
    CEVM_BYZANTIUM = 4, CEVM_CONSTANTINOPLE = 5, CEVM_PETERSBURG = 6, CEVM_ISTANBUL = 7,
    CEVM_BERLIN = 8, CEVM_LONDON = 9, CEVM_PARIS = 10, CEVM_SHANGHAI = 11,
    CEVM_CANCUN = 12, CEVM_PRAGUE = 13, CEVM_OSAKA = 14
};

/// Runs precompile `id` (0x01..0x11, or 0x100 for P256VERIFY) under the gas rules of `fork`.
/// Returns 1 on success: `*gas_used` holds the gas charged (<= gas_limit) and `*out`/`*out_len`
/// hold a malloc'ed output buffer the caller frees with free() (`*out` may be NULL when
/// `*out_len` is 0). Returns 0 when the precompile fails (out of gas or invalid input); the
/// caller then consumes all gas, and `*out` is NULL.
/// The caller decides whether `id` exists at `fork`; this function does not check that.
int cevm_precompile_run(uint32_t id, int fork, const uint8_t *input, size_t input_len,
                        uint64_t gas_limit, uint64_t *gas_used, uint8_t **out, size_t *out_len);

/// secp256k1 public key recovery. `recid` is 0 or 1. Writes the 20-byte address and returns 1,
/// or returns 0 when r/s/recid do not recover a key. Does not enforce low-s.
int cevm_ecrecover(const uint8_t hash[32], const uint8_t r[32], const uint8_t s[32], int recid,
                   uint8_t out_address[20]);

#ifdef __cplusplus
}
#endif
#endif
