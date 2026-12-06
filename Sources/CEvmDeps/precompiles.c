// Ethereum precompiled contracts 0x01..0x11 and 0x100 (P256VERIFY).
// Contract: include/cevm_precompiles.h. Thread-safe: all shared state is immutable after a
// pthread_once initialization; per-call scratch lives on the stack or the heap.
#define OPENSSL_SUPPRESS_DEPRECATED 1

#include "cevm_precompiles.h"
#include "cevm_keccak.h"
#include "bn254_internal.h"

#include <blst.h>
#include <gmp.h>
#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/ecdsa.h>
#include <openssl/err.h>
#include <openssl/obj_mac.h>
#include <openssl/sha.h>
#include <pthread.h>
#include <secp256k1.h>
#include <secp256k1_recovery.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned __int128 u128;

// ---------------------------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------------------------

static inline uint64_t words32(size_t len) { return ((uint64_t)len + 31) / 32; }

static inline int all_zero(const uint8_t *p, size_t n)
{
    uint8_t acc = 0;
    for (size_t i = 0; i < n; i++) acc |= p[i];
    return acc == 0;
}

// Copies input[start .. start+len) into dst, zero-filling bytes past the end of the input.
static void read_padded(uint8_t *dst, const uint8_t *input, size_t input_len, u128 start, size_t len)
{
    size_t avail = 0;
    if (start < input_len) {
        size_t rem = input_len - (size_t)start;
        avail = rem < len ? rem : len;
        memcpy(dst, input + (size_t)start, avail);
    }
    if (avail < len) memset(dst + avail, 0, len - avail);
}

// Hands `len` bytes of `buf` (already malloc'ed, or NULL when len == 0) to the caller.
static int succeed(uint64_t gas, uint64_t *gas_used, uint8_t *buf, size_t len, uint8_t **out, size_t *out_len)
{
    *gas_used = gas;
    *out = buf;
    *out_len = len;
    return 1;
}

static int succeed_copy(uint64_t gas, uint64_t *gas_used, const uint8_t *data, size_t len, uint8_t **out,
                        size_t *out_len)
{
    if (len == 0) return succeed(gas, gas_used, NULL, 0, out, out_len);
    uint8_t *buf = (uint8_t *)malloc(len);
    if (buf == NULL) return 0;
    memcpy(buf, data, len);
    return succeed(gas, gas_used, buf, len, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x01 ECRECOVER
// ---------------------------------------------------------------------------------------------

int cevm_ecrecover(const uint8_t hash[32], const uint8_t r[32], const uint8_t s[32], int recid,
                   uint8_t out_address[20])
{
    if (recid != 0 && recid != 1) return 0;
    const secp256k1_context *ctx = secp256k1_context_static;
    uint8_t rs[64];
    memcpy(rs, r, 32);
    memcpy(rs + 32, s, 32);
    secp256k1_ecdsa_recoverable_signature sig;
    // Rejects r >= n or s >= n; recover rejects r == 0 or s == 0.
    if (!secp256k1_ecdsa_recoverable_signature_parse_compact(ctx, &sig, rs, recid)) return 0;
    secp256k1_pubkey pubkey;
    if (!secp256k1_ecdsa_recover(ctx, &pubkey, &sig, hash)) return 0;
    uint8_t ser[65];
    size_t ser_len = sizeof(ser);
    if (!secp256k1_ec_pubkey_serialize(ctx, ser, &ser_len, &pubkey, SECP256K1_EC_UNCOMPRESSED)) return 0;
    uint8_t digest[32];
    cevm_keccak256(ser + 1, 64, digest);
    memcpy(out_address, digest + 12, 20);
    return 1;
}

static int run_ecrecover(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 3000;
    if (gas > gas_limit) return 0;
    uint8_t buf[128];
    read_padded(buf, input, input_len, 0, 128);
    // v must be exactly 27 or 28 as a 256-bit word.
    if (!all_zero(buf + 32, 31) || (buf[63] != 27 && buf[63] != 28)) {
        return succeed(gas, gas_used, NULL, 0, out, out_len);
    }
    uint8_t addr[20];
    if (!cevm_ecrecover(buf, buf + 64, buf + 96, buf[63] - 27, addr)) {
        return succeed(gas, gas_used, NULL, 0, out, out_len);
    }
    uint8_t *res = (uint8_t *)calloc(1, 32);
    if (res == NULL) return 0;
    memcpy(res + 12, addr, 20);
    return succeed(gas, gas_used, res, 32, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x02 SHA256, 0x03 RIPEMD160, 0x04 IDENTITY
// ---------------------------------------------------------------------------------------------

// OpenSSL 3 implements the one-shot SHA256() as EVP_Q_digest, which fetches the algorithm
// from the provider store and allocates a context on every call (~270 ns). The low-level
// context API hashes directly.
static void sha256(const uint8_t *in, size_t len, uint8_t out[32])
{
    SHA256_CTX c;
    SHA256_Init(&c);
    SHA256_Update(&c, in, len);
    SHA256_Final(out, &c);
}

static int run_sha256(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                      uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 60 + 12 * words32(input_len);
    if (gas > gas_limit) return 0;
    uint8_t *res = (uint8_t *)malloc(32);
    if (res == NULL) return 0;
    sha256(input, input_len, res);
    return succeed(gas, gas_used, res, 32, out, out_len);
}

static inline uint32_t rol32(uint32_t x, int n) { return (x << n) | (x >> (32 - n)); }

static const uint8_t RMD_R[80] = {
    0, 1, 2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15, 7,  4,  13, 1,  10, 6,  15, 3,  12, 0, 9,
    5, 2, 14, 11, 8,  3,  10, 14, 4,  9,  15, 8,  1,  2,  7,  0,  6,  13, 11, 5,  12, 1,  9,  11, 10, 0, 8,
    12, 4, 13, 3, 7,  15, 14, 5,  6,  2,  4,  0,  5,  9,  7,  12, 2,  10, 14, 1,  3,  8,  11, 6,  15, 13};
static const uint8_t RMD_RP[80] = {
    5,  14, 7,  0, 9, 2,  11, 4,  13, 6,  15, 8,  1,  10, 3,  12, 6,  11, 3,  7,  0,  13, 5,  10, 14, 15, 8,
    12, 4,  9,  1, 2, 15, 5,  1,  3,  7,  14, 6,  9,  11, 8,  12, 2,  10, 0,  4,  13, 8,  6,  4,  1,  3,  11,
    15, 0,  5,  12, 2, 13, 9,  7,  10, 14, 12, 15, 10, 4,  1,  5,  8,  7,  6,  2,  13, 14, 0,  3,  9,  11};
static const uint8_t RMD_S[80] = {
    11, 14, 15, 12, 5,  8,  7,  9,  11, 13, 14, 15, 6,  7,  9,  8,  7,  6,  8,  13, 11, 9,  7,  15, 7,  12, 15,
    9,  11, 7,  13, 12, 11, 13, 6,  7,  14, 9,  13, 15, 14, 8,  13, 6,  5,  12, 7,  5,  11, 12, 14, 15, 14, 15,
    9,  8,  9,  14, 5,  6,  8,  6,  5,  12, 9,  15, 5,  11, 6,  8,  13, 12, 5,  12, 13, 14, 11, 8,  5,  6};
static const uint8_t RMD_SP[80] = {
    8,  9,  9,  11, 13, 15, 15, 5,  7,  7,  8,  11, 14, 14, 12, 6,  9,  13, 15, 7,  12, 8,  9,  11, 7,  7,  12,
    7,  6,  15, 13, 11, 9,  7,  15, 11, 8,  6,  6,  14, 12, 13, 5,  14, 13, 13, 7,  5,  15, 5,  8,  11, 14, 14,
    6,  14, 6,  9,  12, 9,  12, 5,  15, 8,  8,  5,  12, 9,  12, 5,  14, 6,  8,  13, 6,  5,  15, 13, 11, 11};
static const uint32_t RMD_K[5] = {0x00000000u, 0x5A827999u, 0x6ED9EBA1u, 0x8F1BBCDCu, 0xA953FD4Eu};
static const uint32_t RMD_KP[5] = {0x50A28BE6u, 0x5C4DD124u, 0x6D703EF3u, 0x7A6D76E9u, 0x00000000u};

static inline uint32_t rmd_f(int j, uint32_t x, uint32_t y, uint32_t z)
{
    switch (j >> 4) {
    case 0: return x ^ y ^ z;
    case 1: return (x & y) | (~x & z);
    case 2: return (x | ~y) ^ z;
    case 3: return (x & z) | (y & ~z);
    default: return x ^ (y | ~z);
    }
}

static void rmd160_block(uint32_t h[5], const uint8_t blk[64])
{
    uint32_t X[16];
    for (int i = 0; i < 16; i++) {
        X[i] = (uint32_t)blk[4 * i] | ((uint32_t)blk[4 * i + 1] << 8) | ((uint32_t)blk[4 * i + 2] << 16) |
               ((uint32_t)blk[4 * i + 3] << 24);
    }
    uint32_t al = h[0], bl = h[1], cl = h[2], dl = h[3], el = h[4];
    uint32_t ar = h[0], br = h[1], cr = h[2], dr = h[3], er = h[4];
    for (int j = 0; j < 80; j++) {
        uint32_t t = rol32(al + rmd_f(j, bl, cl, dl) + X[RMD_R[j]] + RMD_K[j >> 4], RMD_S[j]) + el;
        al = el;
        el = dl;
        dl = rol32(cl, 10);
        cl = bl;
        bl = t;
        t = rol32(ar + rmd_f(79 - j, br, cr, dr) + X[RMD_RP[j]] + RMD_KP[j >> 4], RMD_SP[j]) + er;
        ar = er;
        er = dr;
        dr = rol32(cr, 10);
        cr = br;
        br = t;
    }
    uint32_t t = h[1] + cl + dr;
    h[1] = h[2] + dl + er;
    h[2] = h[3] + el + ar;
    h[3] = h[4] + al + br;
    h[4] = h[0] + bl + cr;
    h[0] = t;
}

static void ripemd160(const uint8_t *in, size_t len, uint8_t out[20])
{
    uint32_t h[5] = {0x67452301u, 0xEFCDAB89u, 0x98BADCFEu, 0x10325476u, 0xC3D2E1F0u};
    size_t i = 0;
    for (; i + 64 <= len; i += 64) rmd160_block(h, in + i);
    uint8_t tail[128];
    size_t rem = len - i;
    memcpy(tail, in + i, rem);
    tail[rem] = 0x80;
    size_t tail_len = rem + 1 + 8 <= 64 ? 64 : 128;
    memset(tail + rem + 1, 0, tail_len - rem - 1);
    uint64_t bits = (uint64_t)len * 8;
    for (int b = 0; b < 8; b++) tail[tail_len - 8 + b] = (uint8_t)(bits >> (8 * b));
    rmd160_block(h, tail);
    if (tail_len == 128) rmd160_block(h, tail + 64);
    for (int w = 0; w < 5; w++) {
        out[4 * w] = (uint8_t)h[w];
        out[4 * w + 1] = (uint8_t)(h[w] >> 8);
        out[4 * w + 2] = (uint8_t)(h[w] >> 16);
        out[4 * w + 3] = (uint8_t)(h[w] >> 24);
    }
}

static int run_ripemd160(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 600 + 120 * words32(input_len);
    if (gas > gas_limit) return 0;
    uint8_t *res = (uint8_t *)calloc(1, 32);
    if (res == NULL) return 0;
    ripemd160(input, input_len, res + 12);
    return succeed(gas, gas_used, res, 32, out, out_len);
}

static int run_identity(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                        uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 15 + 3 * words32(input_len);
    if (gas > gas_limit) return 0;
    return succeed_copy(gas, gas_used, input, input_len, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x05 MODEXP (EIP-198, EIP-2565, EIP-7823, EIP-7883)
// ---------------------------------------------------------------------------------------------

static const u128 U128_MAX = ~(u128)0;

static inline u128 sat_mul(u128 a, u128 b)
{
    if (a != 0 && b > U128_MAX / a) return U128_MAX;
    return a * b;
}

static inline u128 sat_add(u128 a, u128 b) { return a > U128_MAX - b ? U128_MAX : a + b; }

// Reads a 32-byte big-endian length word, saturating to UINT64_MAX when it exceeds 64 bits.
static uint64_t read_len_word(const uint8_t *input, size_t input_len, size_t offset)
{
    uint8_t w[32];
    read_padded(w, input, input_len, offset, 32);
    if (!all_zero(w, 24)) return UINT64_MAX;
    uint64_t v = 0;
    for (int i = 24; i < 32; i++) v = (v << 8) | w[i];
    return v;
}

// Highest set bit index + 1 of a big-endian byte string (0 when all zero).
static uint64_t bit_length(const uint8_t *be, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (be[i] != 0) return (uint64_t)(n - i - 1) * 8 + (uint64_t)(32 - __builtin_clz((unsigned)be[i]));
    }
    return 0;
}

static u128 eip198_complexity(u128 x)
{
    if (x <= 64) return x * x;
    if (x <= 1024) return x * x / 4 + 96 * x - 3072;
    u128 sq = sat_mul(x, x);
    if (sq == U128_MAX) return U128_MAX;
    return sat_add(sq / 16, sat_mul(480, x)) - 199680;
}

static uint64_t modexp_gas(int fork, uint64_t base_len, uint64_t exp_len, uint64_t mod_len, const uint8_t *exp_head,
                           size_t head_len)
{
    const u128 max_len = base_len > mod_len ? base_len : mod_len;
    const u128 mult = fork >= CEVM_OSAKA ? 16 : 8;
    const uint64_t head_bits = bit_length(exp_head, head_len);
    const u128 head_term = head_bits > 0 ? head_bits - 1 : 0;
    u128 iter = exp_len <= 32 ? head_term : sat_add(sat_mul(mult, (u128)(exp_len - 32)), head_term);
    if (iter < 1) iter = 1;
    u128 gas;
    if (fork >= CEVM_OSAKA) {
        const u128 words = (max_len + 7) / 8;
        const u128 complexity = max_len <= 32 ? 16 : sat_mul(2, sat_mul(words, words));
        gas = sat_mul(complexity, iter);
        if (gas < 500) gas = 500;
    } else if (fork >= CEVM_BERLIN) {
        const u128 words = (max_len + 7) / 8;
        gas = sat_mul(sat_mul(words, words), iter);
        if (gas != U128_MAX) gas /= 3;
        if (gas < 200) gas = 200;
    } else {
        gas = sat_mul(eip198_complexity(max_len), iter);
        if (gas != U128_MAX) gas /= 20;
    }
    return gas > UINT64_MAX ? UINT64_MAX : (uint64_t)gas;
}

// Imports input[start .. start+len) (zero right-padded) as a big-endian integer.
static void import_segment(mpz_t z, const uint8_t *input, size_t input_len, u128 start, uint64_t len)
{
    size_t avail = 0;
    if (start < input_len) {
        size_t rem = input_len - (size_t)start;
        avail = (u128)rem < (u128)len ? rem : (size_t)len;
    }
    if (avail == 0) {
        mpz_set_ui(z, 0);
        return;
    }
    mpz_import(z, avail, 1, 1, 1, 0, input + (size_t)start);
    if (mpz_sgn(z) != 0 && (uint64_t)avail < len) mpz_mul_2exp(z, z, (mp_bitcnt_t)((len - avail) * 8));
}

static int run_modexp(int fork, const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                      uint8_t **out, size_t *out_len)
{
    const uint64_t base_len = read_len_word(input, input_len, 0);
    const uint64_t exp_len = read_len_word(input, input_len, 32);
    const uint64_t mod_len = read_len_word(input, input_len, 64);
    if (fork >= CEVM_OSAKA && (base_len > 1024 || exp_len > 1024 || mod_len > 1024)) return 0;

    const u128 exp_start = (u128)96 + base_len;
    const size_t head_len = exp_len < 32 ? (size_t)exp_len : 32;
    uint8_t head[32];
    read_padded(head, input, input_len, exp_start, head_len);
    const uint64_t gas = modexp_gas(fork, base_len, exp_len, mod_len, head, head_len);
    if (gas > gas_limit) return 0;

    if (mod_len == 0) return succeed(gas, gas_used, NULL, 0, out, out_len);
    // Past the gas check every remaining length is bounded by the gas paid for it.
    if (mod_len > SIZE_MAX) return 0;
    uint8_t *res = (uint8_t *)calloc(1, (size_t)mod_len);
    if (res == NULL) return 0;

    const u128 mod_start = exp_start + exp_len;
    mpz_t b, e, m;
    mpz_inits(b, e, m, NULL);
    import_segment(m, input, input_len, mod_start, mod_len);
    if (mpz_sgn(m) != 0) {
        import_segment(b, input, input_len, 96, base_len);
        import_segment(e, input, input_len, exp_start, exp_len);
        mpz_powm(b, b, e, m);
        size_t n = mpz_sgn(b) == 0 ? 0 : (mpz_sizeinbase(b, 2) + 7) / 8;
        if (n > 0) mpz_export(res + (size_t)mod_len - n, NULL, 1, 1, 1, 0, b);
    }
    mpz_clears(b, e, m, NULL);
    return succeed(gas, gas_used, res, (size_t)mod_len, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x06..0x08 BN254 (EIP-196, EIP-197, EIP-1108)
// ---------------------------------------------------------------------------------------------

static int run_bn254_add(int fork, const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = fork >= CEVM_ISTANBUL ? 150 : 500;
    if (gas > gas_limit) return 0;
    uint8_t buf[128];
    read_padded(buf, input, input_len, 0, 128);
    uint8_t *res = (uint8_t *)malloc(64);
    if (res == NULL) return 0;
    if (!cevm_bn254_add(buf, res)) {
        free(res);
        return 0;
    }
    return succeed(gas, gas_used, res, 64, out, out_len);
}

static int run_bn254_mul(int fork, const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = fork >= CEVM_ISTANBUL ? 6000 : 40000;
    if (gas > gas_limit) return 0;
    uint8_t buf[96];
    read_padded(buf, input, input_len, 0, 96);
    uint8_t *res = (uint8_t *)malloc(64);
    if (res == NULL) return 0;
    if (!cevm_bn254_mul(buf, res)) {
        free(res);
        return 0;
    }
    return succeed(gas, gas_used, res, 64, out, out_len);
}

static int run_bn254_pairing(int fork, const uint8_t *input, size_t input_len, uint64_t gas_limit,
                             uint64_t *gas_used, uint8_t **out, size_t *out_len)
{
    if (input_len % 192 != 0) return 0;
    const u128 k = input_len / 192;
    const u128 g = fork >= CEVM_ISTANBUL ? 45000 + 34000 * k : 100000 + 80000 * k;
    if (g > gas_limit) return 0;
    int is_one = 0;
    if (!cevm_bn254_pairing(input, (size_t)k, &is_one)) return 0;
    uint8_t *res = (uint8_t *)calloc(1, 32);
    if (res == NULL) return 0;
    res[31] = (uint8_t)is_one;
    return succeed((uint64_t)g, gas_used, res, 32, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x09 BLAKE2F (EIP-152)
// ---------------------------------------------------------------------------------------------

static const uint64_t B2_IV[8] = {
    0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
    0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL,
};

static const uint8_t B2_SIGMA[10][16] = {
    {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}, {14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
    {11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4}, {7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8},
    {9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13}, {2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9},
    {12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11}, {13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10},
    {6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5}, {10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0},
};

static inline uint64_t ror64(uint64_t x, int n) { return (x >> n) | (x << (64 - n)); }

static inline uint64_t load64_le(const uint8_t *p)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

static inline void store64_le(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
}

#define B2_G(a, b, c, d, x, y)                                                                                         \
    do {                                                                                                               \
        v[a] = v[a] + v[b] + (x);                                                                                      \
        v[d] = ror64(v[d] ^ v[a], 32);                                                                                 \
        v[c] = v[c] + v[d];                                                                                            \
        v[b] = ror64(v[b] ^ v[c], 24);                                                                                 \
        v[a] = v[a] + v[b] + (y);                                                                                      \
        v[d] = ror64(v[d] ^ v[a], 16);                                                                                 \
        v[c] = v[c] + v[d];                                                                                            \
        v[b] = ror64(v[b] ^ v[c], 63);                                                                                 \
    } while (0)

static void blake2b_f(uint64_t h[8], const uint64_t m[16], uint64_t t0, uint64_t t1, int final, uint32_t rounds)
{
    uint64_t v[16];
    for (int i = 0; i < 8; i++) {
        v[i] = h[i];
        v[i + 8] = B2_IV[i];
    }
    v[12] ^= t0;
    v[13] ^= t1;
    if (final) v[14] = ~v[14];
    for (uint32_t r = 0; r < rounds; r++) {
        const uint8_t *s = B2_SIGMA[r % 10];
        B2_G(0, 4, 8, 12, m[s[0]], m[s[1]]);
        B2_G(1, 5, 9, 13, m[s[2]], m[s[3]]);
        B2_G(2, 6, 10, 14, m[s[4]], m[s[5]]);
        B2_G(3, 7, 11, 15, m[s[6]], m[s[7]]);
        B2_G(0, 5, 10, 15, m[s[8]], m[s[9]]);
        B2_G(1, 6, 11, 12, m[s[10]], m[s[11]]);
        B2_G(2, 7, 8, 13, m[s[12]], m[s[13]]);
        B2_G(3, 4, 9, 14, m[s[14]], m[s[15]]);
    }
    for (int i = 0; i < 8; i++) h[i] ^= v[i] ^ v[i + 8];
}

static int run_blake2f(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                       uint8_t **out, size_t *out_len)
{
    if (input_len != 213) return 0;
    const uint32_t rounds =
        ((uint32_t)input[0] << 24) | ((uint32_t)input[1] << 16) | ((uint32_t)input[2] << 8) | (uint32_t)input[3];
    const uint64_t gas = rounds;
    if (gas > gas_limit) return 0;
    const uint8_t f = input[212];
    if (f > 1) return 0;
    uint64_t h[8], m[16];
    for (int i = 0; i < 8; i++) h[i] = load64_le(input + 4 + 8 * i);
    for (int i = 0; i < 16; i++) m[i] = load64_le(input + 68 + 8 * i);
    const uint64_t t0 = load64_le(input + 196), t1 = load64_le(input + 204);
    blake2b_f(h, m, t0, t1, f, rounds);
    uint8_t *res = (uint8_t *)malloc(64);
    if (res == NULL) return 0;
    for (int i = 0; i < 8; i++) store64_le(res + 8 * i, h[i]);
    return succeed(gas, gas_used, res, 64, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// BLS12-381 shared encoding (EIP-2537)
// ---------------------------------------------------------------------------------------------

static const uint8_t BLS_P[48] = {
    0x1a, 0x01, 0x11, 0xea, 0x39, 0x7f, 0xe6, 0x9a, 0x4b, 0x1b, 0xa7, 0xb6, 0x43, 0x4b, 0xac, 0xd7,
    0x64, 0x77, 0x4b, 0x84, 0xf3, 0x85, 0x12, 0xbf, 0x67, 0x30, 0xd2, 0xa0, 0xf6, 0xb0, 0xf6, 0x24,
    0x1e, 0xab, 0xff, 0xfe, 0xb1, 0x53, 0xff, 0xff, 0xb9, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xaa, 0xab,
};

// 64 bytes: 16 zero bytes then a 48-byte big-endian value < p.
static int bls_read_fp(blst_fp *out, const uint8_t in[64])
{
    if (!all_zero(in, 16)) return 0;
    if (memcmp(in + 16, BLS_P, 48) >= 0) return 0;
    blst_fp_from_bendian(out, in + 16);
    return 1;
}

static int bls_read_fp2(blst_fp2 *out, const uint8_t in[128])
{
    return bls_read_fp(&out->fp[0], in) && bls_read_fp(&out->fp[1], in + 64);
}

static void bls_write_fp(uint8_t out[64], const blst_fp *x)
{
    memset(out, 0, 16);
    blst_bendian_from_fp(out + 16, x);
}

// 128 bytes. All-zero encodes infinity, which blst represents as affine (0, 0).
static int bls_read_g1(blst_p1_affine *p, const uint8_t in[128], int subgroup_check)
{
    if (!bls_read_fp(&p->x, in) || !bls_read_fp(&p->y, in + 64)) return 0;
    if (blst_p1_affine_is_inf(p)) return 1;
    if (!blst_p1_affine_on_curve(p)) return 0;
    if (subgroup_check && !blst_p1_affine_in_g1(p)) return 0;
    return 1;
}

static int bls_read_g2(blst_p2_affine *p, const uint8_t in[256], int subgroup_check)
{
    if (!bls_read_fp2(&p->x, in) || !bls_read_fp2(&p->y, in + 128)) return 0;
    if (blst_p2_affine_is_inf(p)) return 1;
    if (!blst_p2_affine_on_curve(p)) return 0;
    if (subgroup_check && !blst_p2_affine_in_g2(p)) return 0;
    return 1;
}

static uint8_t *bls_encode_g1(const blst_p1 *p)
{
    uint8_t *res = (uint8_t *)calloc(1, 128);
    if (res == NULL || blst_p1_is_inf(p)) return res;
    blst_p1_affine a;
    blst_p1_to_affine(&a, p);
    bls_write_fp(res, &a.x);
    bls_write_fp(res + 64, &a.y);
    return res;
}

static uint8_t *bls_encode_g2(const blst_p2 *p)
{
    uint8_t *res = (uint8_t *)calloc(1, 256);
    if (res == NULL || blst_p2_is_inf(p)) return res;
    blst_p2_affine a;
    blst_p2_to_affine(&a, p);
    bls_write_fp(res, &a.x.fp[0]);
    bls_write_fp(res + 64, &a.x.fp[1]);
    bls_write_fp(res + 128, &a.y.fp[0]);
    bls_write_fp(res + 192, &a.y.fp[1]);
    return res;
}

static const uint16_t G1_MSM_DISCOUNT[128] = {
    1000, 949, 848, 797, 764, 750, 738, 728, 719, 712, 705, 698, 692, 687, 682, 677, 673, 669, 665, 661, 658, 654,
    651,  648, 645, 642, 640, 637, 635, 632, 630, 627, 625, 623, 621, 619, 617, 615, 613, 611, 609, 608, 606, 604,
    603,  601, 599, 598, 596, 595, 593, 592, 591, 589, 588, 586, 585, 584, 582, 581, 580, 579, 577, 576, 575, 574,
    573,  572, 570, 569, 568, 567, 566, 565, 564, 563, 562, 561, 560, 559, 558, 557, 556, 555, 554, 553, 552, 551,
    550,  549, 548, 547, 547, 546, 545, 544, 543, 542, 541, 540, 540, 539, 538, 537, 536, 536, 535, 534, 533, 532,
    532,  531, 530, 529, 528, 528, 527, 526, 525, 525, 524, 523, 522, 522, 521, 520, 520, 519};

static const uint16_t G2_MSM_DISCOUNT[128] = {
    1000, 1000, 923, 884, 855, 832, 812, 796, 782, 770, 759, 749, 740, 732, 724, 717, 711, 704, 699, 693, 688, 683,
    679,  674,  670, 666, 663, 659, 655, 652, 649, 646, 643, 640, 637, 634, 632, 629, 627, 624, 622, 620, 618, 615,
    613,  611,  609, 607, 606, 604, 602, 600, 598, 597, 595, 593, 592, 590, 589, 587, 586, 584, 583, 582, 580, 579,
    578,  576,  575, 574, 573, 571, 570, 569, 568, 567, 566, 565, 563, 562, 561, 560, 559, 558, 557, 556, 555, 554,
    553,  552,  552, 551, 550, 549, 548, 547, 546, 545, 545, 544, 543, 542, 541, 541, 540, 539, 538, 537, 537, 536,
    535,  535,  534, 533, 532, 532, 531, 530, 530, 529, 528, 528, 527, 526, 526, 525, 524, 524};

static u128 msm_gas(size_t k, uint64_t mul_cost, const uint16_t table[128])
{
    const uint64_t discount = table[(k < 128 ? k : 128) - 1];
    return (u128)k * mul_cost * discount / 1000;
}

// Reduces a 32-byte big-endian scalar mod r into blst's little-endian scalar form.
// Returns 0 when the reduced scalar is zero.
static int bls_scalar(blst_scalar *s, const uint8_t be[32])
{
    blst_scalar_from_be_bytes(s, be, 32);
    return !all_zero(s->b, sizeof(s->b));
}

// ---------------------------------------------------------------------------------------------
// 0x0b G1ADD, 0x0c G1MSM, 0x0d G2ADD, 0x0e G2MSM
// ---------------------------------------------------------------------------------------------

static int run_bls_g1add(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 375;
    if (gas > gas_limit) return 0;
    if (input_len != 256) return 0;
    blst_p1_affine a, b;
    if (!bls_read_g1(&a, input, 0) || !bls_read_g1(&b, input + 128, 0)) return 0;
    blst_p1 r;
    blst_p1_from_affine(&r, &a);
    blst_p1_add_or_double_affine(&r, &r, &b);
    uint8_t *res = bls_encode_g1(&r);
    if (res == NULL) return 0;
    return succeed(gas, gas_used, res, 128, out, out_len);
}

static int run_bls_g2add(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 600;
    if (gas > gas_limit) return 0;
    if (input_len != 512) return 0;
    blst_p2_affine a, b;
    if (!bls_read_g2(&a, input, 0) || !bls_read_g2(&b, input + 256, 0)) return 0;
    blst_p2 r;
    blst_p2_from_affine(&r, &a);
    blst_p2_add_or_double_affine(&r, &r, &b);
    uint8_t *res = bls_encode_g2(&r);
    if (res == NULL) return 0;
    return succeed(gas, gas_used, res, 256, out, out_len);
}

static int run_bls_g1msm(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const size_t stride = 160;
    if (input_len == 0 || input_len % stride != 0) return 0;
    const size_t k = input_len / stride;
    const u128 g = msm_gas(k, 12000, G1_MSM_DISCOUNT);
    if (g > gas_limit) return 0;

    blst_p1_affine *pts = (blst_p1_affine *)malloc(k * sizeof(blst_p1_affine));
    blst_scalar *scs = (blst_scalar *)malloc(k * sizeof(blst_scalar));
    int ok = pts != NULL && scs != NULL;
    size_t n = 0;
    for (size_t i = 0; ok && i < k; i++) {
        const uint8_t *item = input + i * stride;
        if (!bls_read_g1(&pts[n], item, 1)) {
            ok = 0;
            break;
        }
        // Infinity points and zero scalars contribute nothing to the sum.
        if (bls_scalar(&scs[n], item + 128) && !blst_p1_affine_is_inf(&pts[n])) n++;
    }
    blst_p1 r;
    memset(&r, 0, sizeof(r));
    if (ok && n == 1) {
        blst_p1 p;
        blst_p1_from_affine(&p, &pts[0]);
        blst_p1_mult(&r, &p, scs[0].b, 255);
    } else if (ok && n > 1) {
        limb_t *scratch = (limb_t *)malloc(blst_p1s_mult_pippenger_scratch_sizeof(n));
        if (scratch == NULL) {
            ok = 0;
        } else {
            const blst_p1_affine *pp[2] = {pts, NULL};
            const byte *sp[2] = {scs[0].b, NULL};
            blst_p1s_mult_pippenger(&r, pp, n, sp, 255, scratch);
            free(scratch);
        }
    }
    free(pts);
    free(scs);
    if (!ok) return 0;
    uint8_t *res = bls_encode_g1(&r);
    if (res == NULL) return 0;
    return succeed((uint64_t)g, gas_used, res, 128, out, out_len);
}

static int run_bls_g2msm(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                         uint8_t **out, size_t *out_len)
{
    const size_t stride = 288;
    if (input_len == 0 || input_len % stride != 0) return 0;
    const size_t k = input_len / stride;
    const u128 g = msm_gas(k, 22500, G2_MSM_DISCOUNT);
    if (g > gas_limit) return 0;

    blst_p2_affine *pts = (blst_p2_affine *)malloc(k * sizeof(blst_p2_affine));
    blst_scalar *scs = (blst_scalar *)malloc(k * sizeof(blst_scalar));
    int ok = pts != NULL && scs != NULL;
    size_t n = 0;
    for (size_t i = 0; ok && i < k; i++) {
        const uint8_t *item = input + i * stride;
        if (!bls_read_g2(&pts[n], item, 1)) {
            ok = 0;
            break;
        }
        if (bls_scalar(&scs[n], item + 256) && !blst_p2_affine_is_inf(&pts[n])) n++;
    }
    blst_p2 r;
    memset(&r, 0, sizeof(r));
    if (ok && n == 1) {
        blst_p2 p;
        blst_p2_from_affine(&p, &pts[0]);
        blst_p2_mult(&r, &p, scs[0].b, 255);
    } else if (ok && n > 1) {
        limb_t *scratch = (limb_t *)malloc(blst_p2s_mult_pippenger_scratch_sizeof(n));
        if (scratch == NULL) {
            ok = 0;
        } else {
            const blst_p2_affine *pp[2] = {pts, NULL};
            const byte *sp[2] = {scs[0].b, NULL};
            blst_p2s_mult_pippenger(&r, pp, n, sp, 255, scratch);
            free(scratch);
        }
    }
    free(pts);
    free(scs);
    if (!ok) return 0;
    uint8_t *res = bls_encode_g2(&r);
    if (res == NULL) return 0;
    return succeed((uint64_t)g, gas_used, res, 256, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x0f PAIRING_CHECK, 0x10 MAP_FP_TO_G1, 0x11 MAP_FP2_TO_G2
// ---------------------------------------------------------------------------------------------

static int run_bls_pairing(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                           uint8_t **out, size_t *out_len)
{
    const size_t stride = 384;
    if (input_len == 0 || input_len % stride != 0) return 0;
    const size_t k = input_len / stride;
    const u128 g = (u128)32600 * k + 37700;
    if (g > gas_limit) return 0;

    enum { BATCH = 8 };
    blst_p1_affine ps[BATCH];
    blst_p2_affine qs[BATCH];
    const blst_p1_affine *pp[BATCH];
    const blst_p2_affine *qp[BATCH];
    for (int i = 0; i < BATCH; i++) {
        pp[i] = &ps[i];
        qp[i] = &qs[i];
    }
    blst_fp12 acc, tmp;
    int have = 0;
    size_t n = 0;
    for (size_t i = 0; i < k; i++) {
        const uint8_t *item = input + i * stride;
        if (!bls_read_g1(&ps[n], item, 1) || !bls_read_g2(&qs[n], item + 128, 1)) return 0;
        if (blst_p1_affine_is_inf(&ps[n]) || blst_p2_affine_is_inf(&qs[n])) continue;
        if (++n == BATCH) {
            blst_miller_loop_n(have ? &tmp : &acc, qp, pp, n);
            if (have) blst_fp12_mul(&acc, &acc, &tmp);
            have = 1;
            n = 0;
        }
    }
    if (n > 0) {
        blst_miller_loop_n(have ? &tmp : &acc, qp, pp, n);
        if (have) blst_fp12_mul(&acc, &acc, &tmp);
        have = 1;
    }
    int one = 1;
    if (have) {
        blst_final_exp(&acc, &acc);
        one = blst_fp12_is_one(&acc);
    }
    uint8_t *res = (uint8_t *)calloc(1, 32);
    if (res == NULL) return 0;
    res[31] = (uint8_t)one;
    return succeed((uint64_t)g, gas_used, res, 32, out, out_len);
}

static int run_bls_map_g1(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                          uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 5500;
    if (gas > gas_limit) return 0;
    if (input_len != 64) return 0;
    blst_fp u;
    if (!bls_read_fp(&u, input)) return 0;
    blst_p1 p;
    blst_map_to_g1(&p, &u, NULL);
    uint8_t *res = bls_encode_g1(&p);
    if (res == NULL) return 0;
    return succeed(gas, gas_used, res, 128, out, out_len);
}

static int run_bls_map_g2(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                          uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 23800;
    if (gas > gas_limit) return 0;
    if (input_len != 128) return 0;
    blst_fp2 u;
    if (!bls_read_fp2(&u, input)) return 0;
    blst_p2 p;
    blst_map_to_g2(&p, &u, NULL);
    uint8_t *res = bls_encode_g2(&p);
    if (res == NULL) return 0;
    return succeed(gas, gas_used, res, 256, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x0a KZG point evaluation (EIP-4844)
// ---------------------------------------------------------------------------------------------

static pthread_once_t g_kzg_once = PTHREAD_ONCE_INIT;
static int g_kzg_ready = 0;
// Miller-loop lines of the two fixed G2 points of the verification equation: the G2
// generator and [tau]G2 (the second G2 monomial point of the trusted setup).
static blst_fp6 g_kzg_lines_g2[68];
static blst_fp6 g_kzg_lines_tau[68];

static int hex_nibble(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// Reads one whitespace-delimited hex token of exactly `n` bytes.
static int read_hex_token(FILE *f, uint8_t *dst, size_t n)
{
    char buf[256];
    if (n * 2 >= sizeof(buf)) return 0;
    if (fscanf(f, "%255s", buf) != 1) return 0;
    const char *s = buf;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    if (strlen(s) != n * 2) return 0;
    for (size_t i = 0; i < n; i++) {
        int hi = hex_nibble(s[2 * i]), lo = hex_nibble(s[2 * i + 1]);
        if (hi < 0 || lo < 0) return 0;
        dst[i] = (uint8_t)(hi << 4 | lo);
    }
    return 1;
}

static void kzg_init(void)
{
    char fallback_buf[1024];
    const char *path = getenv("CEVM_KZG_TRUSTED_SETUP");
    if (path == NULL || path[0] == '\0') {
        const char *deps = getenv("EVM_DEPS");
        if (deps != NULL && deps[0] != '\0') {
            int n = snprintf(fallback_buf, sizeof(fallback_buf), "%s/trusted_setup.txt", deps);
            if (n > 0 && (size_t)n < sizeof(fallback_buf)) path = fallback_buf;
        }
    }
    if (path == NULL || path[0] == '\0') {
#ifdef __APPLE__
        const char *home = getenv("HOME");
        if (home != NULL && home[0] != '\0') {
            int n = snprintf(fallback_buf, sizeof(fallback_buf),
                             "%s/.cache/guillotine-swift/evm-deps-macos/trusted_setup.txt", home);
            if (n > 0 && (size_t)n < sizeof(fallback_buf)) path = fallback_buf;
        }
#endif
        if (path == NULL || path[0] == '\0') path = "/opt/evm-deps/trusted_setup.txt";
    }
    FILE *f = fopen(path, "r");
    if (f == NULL) {
        fprintf(stderr, "cevm: cannot open KZG trusted setup %s\n", path);
        return;
    }
    // Format: n_g1, n_g2, n_g1 Lagrange G1 points (48-byte hex), n_g2 monomial G2 points (96-byte hex), ...
    unsigned long n_g1 = 0, n_g2 = 0;
    int ok = fscanf(f, "%lu %lu", &n_g1, &n_g2) == 2 && n_g1 == 4096 && n_g2 >= 2;
    uint8_t g1[48], g2[96];
    for (unsigned long i = 0; ok && i < n_g1; i++) ok = read_hex_token(f, g1, sizeof(g1));
    ok = ok && read_hex_token(f, g2, sizeof(g2)); // [1]G2
    ok = ok && read_hex_token(f, g2, sizeof(g2)); // [tau]G2
    fclose(f);
    blst_p2_affine a;
    if (ok && blst_p2_uncompress(&a, g2) == BLST_SUCCESS && !blst_p2_affine_is_inf(&a) && blst_p2_affine_in_g2(&a)) {
        blst_precompute_lines(g_kzg_lines_tau, &a);
        blst_precompute_lines(g_kzg_lines_g2, blst_p2_affine_generator());
        g_kzg_ready = 1;
    } else {
        fprintf(stderr, "cevm: malformed KZG trusted setup %s\n", path);
    }
}

static const uint8_t BLS_MODULUS_BE[32] = {
    0x73, 0xed, 0xa7, 0x53, 0x29, 0x9d, 0x7d, 0x48, 0x33, 0x39, 0xd8, 0x08, 0x09, 0xa1, 0xd8, 0x05,
    0x53, 0xbd, 0xa4, 0x02, 0xff, 0xfe, 0x5b, 0xfe, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
};

// c-kzg validate_kzg_g1: compressed point, infinity allowed, otherwise must be in G1.
static int kzg_read_g1(blst_p1 *out, const uint8_t in[48])
{
    blst_p1_affine a;
    if (blst_p1_uncompress(&a, in) != BLST_SUCCESS) return 0;
    blst_p1_from_affine(out, &a);
    if (blst_p1_is_inf(out)) return 1;
    return blst_p1_in_g1(out);
}

// c-kzg bytes_to_bls_field: canonical big-endian scalar < r.
static int kzg_read_fr(blst_scalar *out, const uint8_t in[32])
{
    blst_scalar_from_bendian(out, in);
    return blst_scalar_fr_check(out);
}

// Multiplies the Miller loop of (P, lines) into `acc`. e(O, Q) = 1, so infinity contributes nothing.
static void kzg_miller_term(blst_fp12 *acc, const blst_fp6 lines[68], const blst_p1 *p)
{
    blst_p1_affine a;
    blst_p1_to_affine(&a, p);
    if (blst_p1_affine_is_inf(&a)) return;
    blst_fp12 l;
    blst_miller_loop_lines(&l, lines, &a);
    blst_fp12_mul(acc, acc, &l);
}

// Verifies c-kzg's verify_kzg_proof_impl equation e(C - [y]G1, G2) == e(proof, [tau]G2 - [z]G2)
// in the equivalent form e(C - [y]G1 + [z]proof, G2) * e(-proof, [tau]G2) == 1, since
// e(proof, -[z]G2) = e([z]proof, G2)^-1. The scalar multiplication moves from G2 to G1 and both
// G2 points are constants whose Miller-loop lines are precomputed at setup.
static int kzg_verify(const uint8_t z_be[32], const uint8_t y_be[32], const uint8_t c_bytes[48],
                      const uint8_t proof_bytes[48], int *valid)
{
    blst_p1 commitment, proof;
    blst_scalar z, y;
    if (!kzg_read_g1(&commitment, c_bytes) || !kzg_read_g1(&proof, proof_bytes)) return 0;
    if (!kzg_read_fr(&z, z_be) || !kzg_read_fr(&y, y_be)) return 0;

    blst_p1 y_g1, z_proof, lhs;
    blst_p1_mult(&y_g1, blst_p1_generator(), y.b, 255);
    blst_p1_cneg(&y_g1, 1);
    blst_p1_add_or_double(&lhs, &commitment, &y_g1);
    blst_p1_mult(&z_proof, &proof, z.b, 255);
    blst_p1_add_or_double(&lhs, &lhs, &z_proof);
    blst_p1_cneg(&proof, 1);

    blst_fp12 acc = *blst_fp12_one();
    kzg_miller_term(&acc, g_kzg_lines_g2, &lhs);
    kzg_miller_term(&acc, g_kzg_lines_tau, &proof);
    blst_final_exp(&acc, &acc);
    *valid = blst_fp12_is_one(&acc);
    return 1;
}

static int run_point_evaluation(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                                uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 50000;
    if (gas > gas_limit) return 0;
    if (input_len != 192) return 0;
    const uint8_t *versioned_hash = input, *z = input + 32, *y = input + 64, *commitment = input + 96,
                  *proof = input + 144;
    uint8_t h[32];
    sha256(commitment, 48, h);
    h[0] = 0x01; // VERSIONED_HASH_VERSION_KZG
    if (memcmp(h, versioned_hash, 32) != 0) return 0;
    pthread_once(&g_kzg_once, kzg_init);
    if (!g_kzg_ready) return 0;
    int valid = 0;
    if (!kzg_verify(z, y, commitment, proof, &valid) || !valid) return 0;
    uint8_t *res = (uint8_t *)calloc(1, 64);
    if (res == NULL) return 0;
    res[30] = 0x10; // FIELD_ELEMENTS_PER_BLOB = 4096
    memcpy(res + 32, BLS_MODULUS_BE, 32);
    return succeed(gas, gas_used, res, 64, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// 0x100 P256VERIFY (EIP-7951)
// ---------------------------------------------------------------------------------------------

static const uint8_t P256_P[32] = {
    0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
};
static const uint8_t P256_N[32] = {
    0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x51,
};

static pthread_once_t g_p256_once = PTHREAD_ONCE_INIT;
static EC_GROUP *g_p256 = NULL;

static void p256_init(void)
{
    g_p256 = EC_GROUP_new_by_curve_name(NID_X9_62_prime256v1);
    if (g_p256 == NULL) fprintf(stderr, "cevm: OpenSSL lacks P-256\n");
}

// Per-thread OpenSSL objects, created on first use and reused across calls: the key whose
// public point is replaced on every call, the signature and the coordinate bignums.
typedef struct {
    EC_KEY *key;
    EC_POINT *q;
    ECDSA_SIG *sig;
    BIGNUM *x, *y;
    BN_CTX *ctx;
} p256_tls;

static pthread_key_t p256_key;
static pthread_once_t p256_key_once = PTHREAD_ONCE_INIT;
static int p256_key_ready;

static void p256_destroy(void *ptr)
{
    p256_tls *t = ptr;
    EC_POINT_free(t->q);
    EC_KEY_free(t->key);
    ECDSA_SIG_free(t->sig);
    BN_free(t->x);
    BN_free(t->y);
    BN_CTX_free(t->ctx);
    free(t);
}

static void p256_make_key(void)
{
    p256_key_ready = pthread_key_create(&p256_key, p256_destroy) == 0;
}

static p256_tls *p256_state(void)
{
    pthread_once(&g_p256_once, p256_init);
    if (g_p256 == NULL) return NULL;
    pthread_once(&p256_key_once, p256_make_key);
    if (!p256_key_ready) return NULL;
    p256_tls *t = pthread_getspecific(p256_key);
    if (t != NULL) return t;
    t = calloc(1, sizeof(*t));
    if (t == NULL) return NULL;
    t->key = EC_KEY_new();
    t->q = EC_POINT_new(g_p256);
    t->sig = ECDSA_SIG_new();
    t->x = BN_new();
    t->y = BN_new();
    t->ctx = BN_CTX_new();
    BIGNUM *r = BN_new(), *s = BN_new();
    if (t->sig == NULL || r == NULL || s == NULL || ECDSA_SIG_set0(t->sig, r, s) != 1) {
        BN_free(r);
        BN_free(s);
        p256_destroy(t);
        return NULL;
    }
    if (!t->key || EC_KEY_set_group(t->key, g_p256) != 1 || !t->q || !t->x || !t->y || !t->ctx ||
        pthread_setspecific(p256_key, t) != 0) {
        p256_destroy(t);
        return NULL;
    }
    return t;
}

// EIP-7951 verification. Returns 1 for a valid signature, 0 for any invalid input or
// signature, -1 on an internal OpenSSL error.
//
// P-256 has cofactor 1, so a point with both coordinates below p that satisfies the curve
// equation is a valid public key of prime order: no order multiplication or full key check
// is needed. EC_POINT_set_affine_coordinates performs the curve-equation check, and
// ECDSA_do_verify rejects R' = O and compares R'.x mod n with r.
static int p256_verify(const uint8_t in[160])
{
    const uint8_t *h = in, *r = in + 32, *s = in + 64, *qx = in + 96, *qy = in + 128;
    if (all_zero(r, 32) || memcmp(r, P256_N, 32) >= 0) return 0;
    if (all_zero(s, 32) || memcmp(s, P256_N, 32) >= 0) return 0;
    if (memcmp(qx, P256_P, 32) >= 0 || memcmp(qy, P256_P, 32) >= 0) return 0;
    if (all_zero(qx, 32) && all_zero(qy, 32)) return 0; // infinity encoding
    p256_tls *t = p256_state();
    if (t == NULL) return -1;
    const BIGNUM *sr, *ss;
    ECDSA_SIG_get0(t->sig, &sr, &ss);
    int result;
    if (BN_bin2bn(qx, 32, t->x) == NULL || BN_bin2bn(qy, 32, t->y) == NULL ||
        BN_bin2bn(r, 32, (BIGNUM *)sr) == NULL || BN_bin2bn(s, 32, (BIGNUM *)ss) == NULL) {
        result = -1;
    } else if (EC_POINT_set_affine_coordinates(g_p256, t->q, t->x, t->y, t->ctx) != 1 ||
               EC_KEY_set_public_key(t->key, t->q) != 1) {
        result = 0; // off the curve
    } else {
        result = ECDSA_do_verify(h, 32, t->sig, t->key) == 1 ? 1 : 0;
    }
    // Rejected points leave entries on OpenSSL's per-thread error queue; drop them so the
    // queue does not grow across hot-loop calls.
    ERR_clear_error();
    return result;
}

static int run_p256verify(const uint8_t *input, size_t input_len, uint64_t gas_limit, uint64_t *gas_used,
                          uint8_t **out, size_t *out_len)
{
    const uint64_t gas = 6900;
    if (gas > gas_limit) return 0;
    if (input_len != 160) return succeed(gas, gas_used, NULL, 0, out, out_len);
    int v = p256_verify(input);
    if (v < 0) return 0;
    if (v == 0) return succeed(gas, gas_used, NULL, 0, out, out_len);
    uint8_t *res = (uint8_t *)calloc(1, 32);
    if (res == NULL) return 0;
    res[31] = 1;
    return succeed(gas, gas_used, res, 32, out, out_len);
}

// ---------------------------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------------------------

int cevm_precompile_run(uint32_t id, int fork, const uint8_t *input, size_t input_len, uint64_t gas_limit,
                        uint64_t *gas_used, uint8_t **out, size_t *out_len)
{
    *out = NULL;
    *out_len = 0;
    *gas_used = 0;
    static const uint8_t empty = 0;
    if (input == NULL) input = &empty;
    int ok;
    switch (id) {
    case 0x01: ok = run_ecrecover(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x02: ok = run_sha256(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x03: ok = run_ripemd160(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x04: ok = run_identity(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x05: ok = run_modexp(fork, input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x06: ok = run_bn254_add(fork, input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x07: ok = run_bn254_mul(fork, input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x08: ok = run_bn254_pairing(fork, input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x09: ok = run_blake2f(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0a: ok = run_point_evaluation(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0b: ok = run_bls_g1add(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0c: ok = run_bls_g1msm(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0d: ok = run_bls_g2add(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0e: ok = run_bls_g2msm(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x0f: ok = run_bls_pairing(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x10: ok = run_bls_map_g1(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x11: ok = run_bls_map_g2(input, input_len, gas_limit, gas_used, out, out_len); break;
    case 0x100: ok = run_p256verify(input, input_len, gas_limit, gas_used, out, out_len); break;
    default: ok = 0; break;
    }
    if (!ok) {
        free(*out);
        *out = NULL;
        *out_len = 0;
        *gas_used = 0;
    }
    return ok;
}
