#include "cevm_keccak.h"
#include <string.h>

static const uint64_t RC[24] = {
    0x0000000000000001ULL, 0x0000000000008082ULL, 0x800000000000808aULL, 0x8000000080008000ULL,
    0x000000000000808bULL, 0x0000000080000001ULL, 0x8000000080008081ULL, 0x8000000000008009ULL,
    0x000000000000008aULL, 0x0000000000000088ULL, 0x0000000080008009ULL, 0x000000008000000aULL,
    0x000000008000808bULL, 0x800000000000008bULL, 0x8000000000008089ULL, 0x8000000000008003ULL,
    0x8000000000008002ULL, 0x8000000000000080ULL, 0x000000000000800aULL, 0x800000008000000aULL,
    0x8000000080008081ULL, 0x8000000000008080ULL, 0x0000000080000001ULL, 0x8000000080008008ULL};

/// keccak256(""), the little-endian state lanes 0..3 after the permutation.
static const uint8_t EMPTY_HASH[32] = {
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c, 0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b, 0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70};

#define ROL(x, n) (((x) << (n)) | ((x) >> (64 - (n))))

// One Keccak-f[1600] round written row by row (ported from guillotine-cpp). Each output row
// needs only five rotated lanes live at a time, so the round stays in registers while the
// state lives in memory. The column parities of the output are accumulated as the rows are
// written, which removes the separate theta pass of the next round.
//
// Output lane (x, y) takes input lane ((x + 3y) mod 5, x) rotated by its rho offset; each row
// lists its five sources in output-column order together with the source column's d.
#define KECCAK_ROW(row, s0, e0, r0, s1, e1, r1, s2, e2, r2, s3, e3, r3, s4, e4, r4, iota)                      \
    do {                                                                                                     \
        const uint64_t b0 = (r0) == 0 ? (in[s0] ^ e0) : ROL(in[s0] ^ e0, (r0) == 0 ? 1 : (r0));              \
        const uint64_t b1 = ROL(in[s1] ^ e1, r1);                                                            \
        const uint64_t b2 = ROL(in[s2] ^ e2, r2);                                                            \
        const uint64_t b3 = ROL(in[s3] ^ e3, r3);                                                            \
        const uint64_t b4 = ROL(in[s4] ^ e4, r4);                                                            \
        uint64_t v = b0 ^ (~b1 & b2) ^ (iota);                                                               \
        out[(row) * 5 + 0] = v;                                                                              \
        n0 ^= v;                                                                                             \
        v = b1 ^ (~b2 & b3);                                                                                 \
        out[(row) * 5 + 1] = v;                                                                              \
        n1 ^= v;                                                                                             \
        v = b2 ^ (~b3 & b4);                                                                                 \
        out[(row) * 5 + 2] = v;                                                                              \
        n2 ^= v;                                                                                             \
        v = b3 ^ (~b4 & b0);                                                                                 \
        out[(row) * 5 + 3] = v;                                                                              \
        n3 ^= v;                                                                                             \
        v = b4 ^ (~b0 & b1);                                                                                 \
        out[(row) * 5 + 4] = v;                                                                              \
        n4 ^= v;                                                                                             \
    } while (0)

/// Applies one round from `in` to `out`. `c` holds the column parities of `in` on entry and
/// the column parities of `out` on return.
static inline __attribute__((always_inline)) void keccak_round(const uint64_t *restrict in,
                                                               uint64_t *restrict out, uint64_t c[5],
                                                               uint64_t rc)
{
    const uint64_t d0 = c[4] ^ ROL(c[1], 1);
    const uint64_t d1 = c[0] ^ ROL(c[2], 1);
    const uint64_t d2 = c[1] ^ ROL(c[3], 1);
    const uint64_t d3 = c[2] ^ ROL(c[4], 1);
    const uint64_t d4 = c[3] ^ ROL(c[0], 1);
    uint64_t n0 = 0, n1 = 0, n2 = 0, n3 = 0, n4 = 0;
    // Row 0: sources (0,0) (1,1) (2,2) (3,3) (4,4)
    KECCAK_ROW(0, 0, d0, 0, 6, d1, 44, 12, d2, 43, 18, d3, 21, 24, d4, 14, rc);
    // Row 1: sources (3,0) (4,1) (0,2) (1,3) (2,4)
    KECCAK_ROW(1, 3, d3, 28, 9, d4, 20, 10, d0, 3, 16, d1, 45, 22, d2, 61, 0);
    // Row 2: sources (1,0) (2,1) (3,2) (4,3) (0,4)
    KECCAK_ROW(2, 1, d1, 1, 7, d2, 6, 13, d3, 25, 19, d4, 8, 20, d0, 18, 0);
    // Row 3: sources (4,0) (0,1) (1,2) (2,3) (3,4)
    KECCAK_ROW(3, 4, d4, 27, 5, d0, 36, 11, d1, 10, 17, d2, 15, 23, d3, 56, 0);
    // Row 4: sources (2,0) (3,1) (4,2) (0,3) (1,4)
    KECCAK_ROW(4, 2, d2, 62, 8, d3, 55, 14, d4, 39, 15, d0, 41, 21, d1, 2, 0);
    c[0] = n0;
    c[1] = n1;
    c[2] = n2;
    c[3] = n3;
    c[4] = n4;
}

/// Keccak-f[1600]: 24 rounds ping-ponging between the state and a scratch buffer.
static inline __attribute__((always_inline)) void keccakf(uint64_t s[25])
{
    uint64_t t[25];
    uint64_t c[5] = {s[0] ^ s[5] ^ s[10] ^ s[15] ^ s[20], s[1] ^ s[6] ^ s[11] ^ s[16] ^ s[21],
                     s[2] ^ s[7] ^ s[12] ^ s[17] ^ s[22], s[3] ^ s[8] ^ s[13] ^ s[18] ^ s[23],
                     s[4] ^ s[9] ^ s[14] ^ s[19] ^ s[24]};
    for (int r = 0; r < 24; r += 2) {
        keccak_round(s, t, c, RC[r]);
        keccak_round(t, s, c, RC[r + 1]);
    }
}

/// Absorbs `len` bytes and leaves the squeezed state in `s`; lanes 0..3 are the digest.
static inline __attribute__((always_inline)) void keccak_state(const uint8_t *in, size_t len, uint64_t s[25])
{
    memset(s, 0, 25 * sizeof(uint64_t));
    if (len == 32) {
        memcpy(s, in, 32);
        s[4] = 0x01;
        s[16] = 0x8000000000000000ULL;
        keccakf(s);
        return;
    }
    if (len == 64) {
        memcpy(s, in, 64);
        s[8] = 0x01;
        s[16] = 0x8000000000000000ULL;
        keccakf(s);
        return;
    }
    // A single rate block absorbs directly into the zeroed state.
    if (len < 136) {
        if (len) memcpy(s, in, len);
        ((uint8_t *)s)[len] = 0x01;
        ((uint8_t *)s)[135] |= 0x80;
        keccakf(s);
        return;
    }
    while (len >= 136) {
        for (int i = 0; i < 17; i++) {
            uint64_t w;
            memcpy(&w, in + 8 * i, 8);
            s[i] ^= w;
        }
        keccakf(s);
        in += 136;
        len -= 136;
    }
    uint8_t block[136];
    memset(block, 0, sizeof block);
    if (len) memcpy(block, in, len);
    block[len] ^= 0x01;
    block[135] ^= 0x80;
    for (int i = 0; i < 17; i++) {
        uint64_t w;
        memcpy(&w, block + 8 * i, 8);
        s[i] ^= w;
    }
    keccakf(s);
}

void cevm_keccak256(const uint8_t *in, size_t len, uint8_t out[32])
{
    if (len == 0) {
        memcpy(out, EMPTY_HASH, 32);
        return;
    }
    uint64_t s[25];
    keccak_state(in, len, s);
    memcpy(out, s, 32);
}

void cevm_keccak256_32(const uint8_t in[32], uint8_t out[32])
{
    uint64_t s[25] = {0};
    memcpy(s, in, 32);
    s[4] = 0x01;
    s[16] = 0x8000000000000000ULL;
    keccakf(s);
    memcpy(out, s, 32);
}

void cevm_keccak256_64(const uint8_t in[64], uint8_t out[32])
{
    uint64_t s[25] = {0};
    memcpy(s, in, 64);
    s[8] = 0x01;
    s[16] = 0x8000000000000000ULL;
    keccakf(s);
    memcpy(out, s, 32);
}

void cevm_keccak256_word(const uint8_t *in, size_t len, uint64_t out[4])
{
    uint64_t s[25];
    if (len == 0) {
        memcpy(s, EMPTY_HASH, 32);
    } else {
        keccak_state(in, len, s);
    }
    // Digest bytes 0..31 are big-endian; limb 0 is the least significant.
    out[0] = __builtin_bswap64(s[3]);
    out[1] = __builtin_bswap64(s[2]);
    out[2] = __builtin_bswap64(s[1]);
    out[3] = __builtin_bswap64(s[0]);
}
