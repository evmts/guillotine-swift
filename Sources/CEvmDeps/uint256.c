#include "cevm_uint256.h"
#include <string.h>

typedef unsigned __int128 u128;

// Divides the 128-bit value hi:lo by d. Requires hi < d, so the quotient fits in 64 bits.
// x86-64 has this as one instruction; compilers otherwise emit a slow 128-by-128 library call.
static inline uint64_t div_2by1(uint64_t hi, uint64_t lo, uint64_t d, uint64_t *rem)
{
#if defined(__x86_64__)
    uint64_t q, r;
    __asm__("divq %[d]" : "=a"(q), "=d"(r) : [d] "r"(d), "a"(lo), "d"(hi) : "cc");
    *rem = r;
    return q;
#else
    u128 n = ((u128)hi << 64) | lo;
    *rem = (uint64_t)(n % d);
    return (uint64_t)(n / d);
#endif
}

// Reciprocal of a normalized divisor d (top bit set): floor((2^128 - 1) / d) - 2^64.
uint64_t cevm_reciprocal64(uint64_t d)
{
    uint64_t rem;
    return div_2by1(~d, UINT64_MAX, d, &rem);
}

// Knuth Algorithm D. u has un limbs with one spare limb above (u[un] is written), v has vn >= 1
// limbs with v[vn - 1] != 0, and un >= vn. Writes un - vn + 1 quotient limbs to q (when q is
// not NULL) and leaves the remainder in u[0..vn).
static void divrem_limbs(uint64_t *u, int un, uint64_t *v, int vn, uint64_t *q)
{
    if (vn == 1) {
        uint64_t rem = 0;
        for (int i = un - 1; i >= 0; i--) {
            uint64_t quotient = div_2by1(rem, u[i], v[0], &rem);
            if (q) q[i] = quotient;
        }
        u[0] = rem;
        return;
    }
    // Normalize so the top divisor limb has its high bit set.
    int s = __builtin_clzll(v[vn - 1]);
    if (s > 0) {
        for (int i = vn - 1; i > 0; i--) v[i] = (v[i] << s) | (v[i - 1] >> (64 - s));
        v[0] <<= s;
        u[un] = u[un - 1] >> (64 - s);
        for (int i = un - 1; i > 0; i--) u[i] = (u[i] << s) | (u[i - 1] >> (64 - s));
        u[0] <<= s;
    } else {
        u[un] = 0;
    }
    uint64_t vtop = v[vn - 1], vsecond = v[vn - 2];
    for (int j = un - vn; j >= 0; j--) {
        uint64_t u2 = u[j + vn], u1 = u[j + vn - 1], u0 = u[j + vn - 2];
        uint64_t qhat, rhat;
        int overflow;
        if (u2 >= vtop) {
            qhat = UINT64_MAX;
            rhat = u1 + vtop;
            overflow = rhat < u1;
        } else {
            qhat = div_2by1(u2, u1, vtop, &rhat);
            overflow = 0;
        }
        while (!overflow) {
            u128 p = (u128)qhat * vsecond;
            if (p > (((u128)rhat << 64) | u0)) {
                qhat--;
                uint64_t next = rhat + vtop;
                overflow = next < rhat;
                rhat = next;
            } else {
                break;
            }
        }
        // u[j .. j+vn] -= qhat * v
        uint64_t borrow = 0, carry = 0;
        for (int i = 0; i < vn; i++) {
            u128 p = (u128)qhat * v[i] + carry;
            carry = (uint64_t)(p >> 64);
            uint64_t low = (uint64_t)p;
            uint64_t t = u[j + i] - low;
            uint64_t b1 = u[j + i] < low;
            uint64_t t2 = t - borrow;
            uint64_t b2 = t < borrow;
            u[j + i] = t2;
            borrow = b1 + b2;
        }
        uint64_t top = u[j + vn];
        uint64_t t = top - carry;
        uint64_t b1 = top < carry;
        uint64_t t2 = t - borrow;
        uint64_t b2 = t < borrow;
        u[j + vn] = t2;
        if (b1 | b2) {
            // qhat was one too large: add the divisor back.
            qhat--;
            uint64_t c = 0;
            for (int i = 0; i < vn; i++) {
                u128 sum = (u128)u[j + i] + v[i] + c;
                u[j + i] = (uint64_t)sum;
                c = (uint64_t)(sum >> 64);
            }
            u[j + vn] += c;
        }
        if (q) q[j] = qhat;
    }
    // Denormalize the remainder.
    if (s > 0) {
        for (int i = 0; i < vn - 1; i++) u[i] = (u[i] >> s) | (u[i + 1] << (64 - s));
        u[vn - 1] >>= s;
    }
}

static inline int limb_count(const uint64_t *x, int n)
{
    while (n > 0 && x[n - 1] == 0) n--;
    return n;
}

uint64_t cevm_divrem256_by64(const uint64_t num[4], uint64_t den, uint64_t quot[4])
{
    uint64_t rem = 0;
    // Skip leading zero limbs: their quotient limbs are zero and the remainder stays zero.
    uint64_t q3 = 0, q2 = 0, q1 = 0, q0;
    if (num[3] != 0) q3 = div_2by1(0, num[3], den, &rem);
    if ((num[3] | num[2]) != 0) q2 = div_2by1(rem, num[2], den, &rem);
    if ((num[3] | num[2] | num[1]) != 0) q1 = div_2by1(rem, num[1], den, &rem);
    q0 = div_2by1(rem, num[0], den, &rem);
    quot[0] = q0;
    quot[1] = q1;
    quot[2] = q2;
    quot[3] = q3;
    return rem;
}

void cevm_divrem256(const uint64_t num[4], const uint64_t den[4], uint64_t quot[4], uint64_t rem[4])
{
    int un = limb_count(num, 4), vn = limb_count(den, 4);
    uint64_t q[5] = {0, 0, 0, 0, 0};
    if (un < vn) {
        uint64_t n[4] = {num[0], num[1], num[2], num[3]};
        memcpy(quot, q, 32);
        memcpy(rem, n, 32);
        return;
    }
    uint64_t u[5] = {num[0], num[1], num[2], num[3], 0};
    uint64_t v[4] = {den[0], den[1], den[2], den[3]};
    divrem_limbs(u, un, v, vn, q);
    uint64_t r[4] = {0, 0, 0, 0};
    for (int i = 0; i < vn; i++) r[i] = u[i];
    memcpy(quot, q, 32);
    memcpy(rem, r, 32);
}

void cevm_mod_wide(const uint64_t *num, size_t limbs, const uint64_t den[4], uint64_t rem[4])
{
    uint64_t u[9] = {0};
    for (size_t i = 0; i < limbs && i < 8; i++) u[i] = num[i];
    int un = limb_count(u, 8), vn = limb_count(den, 4);
    uint64_t r[4] = {0, 0, 0, 0};
    if (un < vn) {
        for (int i = 0; i < un; i++) r[i] = u[i];
        memcpy(rem, r, 32);
        return;
    }
    uint64_t v[4] = {den[0], den[1], den[2], den[3]};
    divrem_limbs(u, un, v, vn, NULL);
    for (int i = 0; i < vn; i++) r[i] = u[i];
    memcpy(rem, r, 32);
}

void cevm_mulmod256(const uint64_t a[4], const uint64_t b[4], const uint64_t m[4], uint64_t rem[4])
{
    uint64_t product[8] = {0};
    for (int i = 0; i < 4; i++) {
        uint64_t carry = 0;
        for (int j = 0; j < 4; j++) {
            u128 t = (u128)a[i] * b[j] + product[i + j] + carry;
            product[i + j] = (uint64_t)t;
            carry = (uint64_t)(t >> 64);
        }
        product[i + 4] = carry;
    }
    cevm_mod_wide(product, 8, m, rem);
}
