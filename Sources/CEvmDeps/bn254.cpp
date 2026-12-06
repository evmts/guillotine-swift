// BN254 (alt_bn128) precompiles 0x06/0x07/0x08 on top of mcl's C++ API.
// libmcl.a is built with MCL_FP_BIT=384 / MCL_FR_BIT=256; these must match its ABI.
#define MCL_FP_BIT 384
#define MCL_FR_BIT 256
#include <mcl/bn.hpp>

#include <pthread.h>
#include <stdio.h>
#include <string.h>

#include "bn254_internal.h"

using namespace mcl::bn;

namespace {

pthread_once_t g_once = PTHREAD_ONCE_INIT;
bool g_ready = false;

void init_bn254()
{
    bool ok = false;
    initPairing(&ok, mcl::BN_SNARK1);
    if (!ok) {
        fprintf(stderr, "cevm: mcl initPairing(BN_SNARK1) failed\n");
        return;
    }
    // EIP-197: G2 inputs must lie in the order-r subgroup. G1 has cofactor 1.
    verifyOrderG1(false);
    verifyOrderG2(true);
    g_ready = true;
}

inline bool ready()
{
    pthread_once(&g_once, init_bn254);
    return g_ready;
}

// Field modulus p, big-endian.
const uint8_t kP[32] = {
    0x30, 0x64, 0x4e, 0x72, 0xe1, 0x31, 0xa0, 0x29, 0xb8, 0x50, 0x45, 0xb6, 0x81, 0x81, 0x58, 0x5d,
    0x97, 0x81, 0x6a, 0x91, 0x68, 0x71, 0xca, 0x8d, 0x3c, 0x20, 0x8c, 0x16, 0xd8, 0x7c, 0xfd, 0x47,
};

bool is_zero(const uint8_t *p, size_t n)
{
    uint8_t acc = 0;
    for (size_t i = 0; i < n; i++) acc |= p[i];
    return acc == 0;
}

// Big-endian 32-byte field element; fails when the value is >= p.
bool read_fp(Fp &x, const uint8_t *be)
{
    if (memcmp(be, kP, 32) >= 0) return false;
    uint8_t le[32];
    for (int i = 0; i < 32; i++) le[i] = be[31 - i];
    bool ok = false;
    x.setArray(&ok, le, 32);
    return ok;
}

void write_fp(uint8_t *be, const Fp &x)
{
    uint8_t le[32];
    memset(le, 0, sizeof(le));
    x.getLittleEndian(le, sizeof(le));
    for (int i = 0; i < 32; i++) be[i] = le[31 - i];
}

// 64 bytes: x || y. (0, 0) encodes the point at infinity.
bool read_g1(G1 &P, const uint8_t *in)
{
    if (is_zero(in, 64)) {
        P.clear();
        return true;
    }
    Fp x, y;
    if (!read_fp(x, in) || !read_fp(y, in + 32)) return false;
    bool ok = false;
    P.set(&ok, x, y, true);
    return ok;
}

// 128 bytes: x_imag || x_real || y_imag || y_real. All zero encodes infinity.
bool read_g2(G2 &Q, const uint8_t *in)
{
    if (is_zero(in, 128)) {
        Q.clear();
        return true;
    }
    Fp2 x, y;
    if (!read_fp(x.b, in) || !read_fp(x.a, in + 32) || !read_fp(y.b, in + 64) || !read_fp(y.a, in + 96)) {
        return false;
    }
    bool ok = false;
    Q.set(&ok, x, y, true); // on-curve and (verifyOrderG2) subgroup check
    return ok;
}

void write_g1(uint8_t out[64], G1 &P)
{
    if (P.isZero()) {
        memset(out, 0, 64);
        return;
    }
    P.normalize();
    write_fp(out, P.x);
    write_fp(out + 32, P.y);
}

} // namespace

extern "C" int cevm_bn254_add(const uint8_t in[128], uint8_t out[64])
{
    if (!ready()) return 0;
    G1 a, b, r;
    if (!read_g1(a, in) || !read_g1(b, in + 64)) return 0;
    G1::add(r, a, b);
    write_g1(out, r);
    return 1;
}

extern "C" int cevm_bn254_mul(const uint8_t in[96], uint8_t out[64])
{
    if (!ready()) return 0;
    G1 a, r;
    if (!read_g1(a, in)) return 0;
    // G1 has prime order r, so reducing the 256-bit scalar mod r preserves the product.
    Fr s;
    bool ok = false;
    s.setBigEndianMod(&ok, in + 64, 32);
    if (!ok) return 0;
    G1::mul(r, a, s);
    write_g1(out, r);
    return 1;
}

extern "C" int cevm_bn254_pairing(const uint8_t *in, size_t k, int *is_one)
{
    if (!ready()) return 0;
    enum { kBatch = 16 };
    G1 ps[kBatch];
    G2 qs[kBatch];
    size_t n = 0;
    bool have = false;
    Fp12 f;
    for (size_t i = 0; i < k; i++) {
        const uint8_t *pair = in + i * 192;
        if (!read_g1(ps[n], pair) || !read_g2(qs[n], pair + 64)) return 0;
        // e(O, Q) = e(P, O) = 1: such pairs contribute nothing.
        if (ps[n].isZero() || qs[n].isZero()) continue;
        if (++n == kBatch) {
            millerLoopVec(f, ps, qs, n, !have);
            have = true;
            n = 0;
        }
    }
    if (n > 0) {
        millerLoopVec(f, ps, qs, n, !have);
        have = true;
    }
    if (!have) {
        *is_one = 1;
        return 1;
    }
    finalExp(f, f);
    *is_one = f.isOne() ? 1 : 0;
    return 1;
}
