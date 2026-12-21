// limbs64.h — the 128-bit steps of the binary limb lane (numeric_exact_bin.v,
// cx-private#2051 lever 4): a bigint held as its value keeps base-2^64 limbs,
// and a limb product, a carried add or sub, a 128-by-64 division and Knuth D's
// quotient estimate each need one 128-bit intermediate. V has no u128 and its
// math.bits.mul_64 is the four-half pure-V form; clang and gcc hold unsigned
// __int128 on every 64-bit target cx builds for (mul + umulh on arm64, mul on
// x86-64), and every function here is static inline, folded into the caller.
#ifndef CX_LIMBS64_H
#define CX_LIMBS64_H
#include <stdint.h>

typedef unsigned __int128 cx_u128;

// lo of a * b + c + d; the high word goes to *hi. Never overflows 128 bits:
// (2^64 - 1)^2 + 2 (2^64 - 1) = 2^128 - 1.
static inline uint64_t cx_bl_mac(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t *hi) {
	cx_u128 t = (cx_u128)a * b + c + d;
	*hi = (uint64_t)(t >> 64);
	return (uint64_t)t;
}

// lo of a + b + c (c a carry, 0 or 1); the carry out goes to *carry.
static inline uint64_t cx_bl_add3(uint64_t a, uint64_t b, uint64_t c, uint64_t *carry) {
	cx_u128 t = (cx_u128)a + b + c;
	*carry = (uint64_t)(t >> 64);
	return (uint64_t)t;
}

// lo of a - b - c (c a borrow, 0 or 1); the borrow out (0 or 1) goes to *borrow.
static inline uint64_t cx_bl_sub3(uint64_t a, uint64_t b, uint64_t c, uint64_t *borrow) {
	cx_u128 t = (cx_u128)a - b - c;
	*borrow = (uint64_t)(t >> 64) & 1u;
	return (uint64_t)t;
}

// (hi:lo) / d for hi < d: the quotient; the remainder goes to *rem.
static inline uint64_t cx_bl_divrem(uint64_t hi, uint64_t lo, uint64_t d, uint64_t *rem) {
	cx_u128 n = ((cx_u128)hi << 64) | lo;
	uint64_t q = (uint64_t)(n / d);
	*rem = (uint64_t)(n - (cx_u128)q * d);
	return q;
}

// Knuth D's quotient limb estimate (TAOCP vol. 2 §4.3.1, step D3) in base
// 2^64: (hi:lo) / vtop for hi <= vtop (vtop normalised, its high bit set),
// brought down while it is 2^64 or its product with the next divisor limb
// exceeds the next dividend limb — then it is at most one too large, which
// the caller's multiply-subtract finds (step D6).
static inline uint64_t cx_bl_qhat(uint64_t hi, uint64_t lo, uint64_t vtop, uint64_t vnext, uint64_t un2) {
	const cx_u128 base = (cx_u128)1 << 64;
	cx_u128 num = ((cx_u128)hi << 64) | lo;
	cx_u128 qhat = num / vtop;
	cx_u128 rhat = num - qhat * vtop;
	while (qhat >= base || qhat * vnext > ((rhat << 64) | un2)) {
		qhat--;
		rhat += vtop;
		if (rhat >= base) {
			break;
		}
	}
	return (uint64_t)qhat;
}

// THE WHOLE-ARRAY KERNELS (cx-private#2052, pi-digits). A per-limb step
// `t = x * m + carry` through a 128-bit sum is mul + umulh + adds + cinc on
// arm64, and the next limb's adds waits on the cinc: ~2 cycles a limb (an
// add's adds + cset + adds + cinc the same), where Go's math/big runs one
// adcs chain in assembly. The kernels take four limbs at a time: the four
// products first, then one carry chain through them (clang's
// __builtin_addcll / __builtin_subcll: adcs / sbcs on arm64, adc / sbb on
// x86-64) — ~0.58 of the per-limb loop's time on box-2. Each reads a group's
// four limbs before it writes them, so D may be X (or Y): the binary lane
// computes in place. Another compiler takes the per-limb loop.
#if defined(__clang__)
#define CX_BL_ADDC(a, b, ci, co) __builtin_addcll((a), (b), (ci), (co))
#define CX_BL_SUBC(a, b, ci, co) __builtin_subcll((a), (b), (ci), (co))
#endif

// D[0..n) = X[0..n) * m; answers the carry out (the limb above).
static inline uint64_t cx_bl_mul1(uint64_t *d, const uint64_t *x, int64_t n, uint64_t m) {
	uint64_t c = 0;
	int64_t k = 0;
#if defined(CX_BL_ADDC)
	for (; k + 4 <= n; k += 4) {
		cx_u128 p0 = (cx_u128)x[k] * m, p1 = (cx_u128)x[k + 1] * m;
		cx_u128 p2 = (cx_u128)x[k + 2] * m, p3 = (cx_u128)x[k + 3] * m;
		unsigned long long co;
		d[k] = CX_BL_ADDC((uint64_t)p0, c, 0, &co);
		d[k + 1] = CX_BL_ADDC((uint64_t)p1, (uint64_t)(p0 >> 64), co, &co);
		d[k + 2] = CX_BL_ADDC((uint64_t)p2, (uint64_t)(p1 >> 64), co, &co);
		d[k + 3] = CX_BL_ADDC((uint64_t)p3, (uint64_t)(p2 >> 64), co, &co);
		c = (uint64_t)(p3 >> 64) + co; // p3's high word <= 2^64 - 2: no overflow
	}
#endif
	for (; k < n; k++) {
		cx_u128 t = (cx_u128)x[k] * m + c;
		d[k] = (uint64_t)t;
		c = (uint64_t)(t >> 64);
	}
	return c;
}

// D[0..s) = X + Y over the first S limbs, then D[s..l) = X's limbs carried
// on (X the longer, L its length); answers the carry out.
static inline uint64_t cx_bl_addn(uint64_t *d, const uint64_t *x, const uint64_t *y, int64_t s, int64_t l) {
	int64_t k = 0;
#if defined(CX_BL_ADDC)
	unsigned long long c = 0;
	for (; k + 4 <= s; k += 4) {
		uint64_t x0 = x[k], x1 = x[k + 1], x2 = x[k + 2], x3 = x[k + 3];
		uint64_t y0 = y[k], y1 = y[k + 1], y2 = y[k + 2], y3 = y[k + 3];
		d[k] = CX_BL_ADDC(x0, y0, c, &c);
		d[k + 1] = CX_BL_ADDC(x1, y1, c, &c);
		d[k + 2] = CX_BL_ADDC(x2, y2, c, &c);
		d[k + 3] = CX_BL_ADDC(x3, y3, c, &c);
	}
	for (; k < s; k++) {
		d[k] = CX_BL_ADDC(x[k], y[k], c, &c);
	}
	for (; k < l && c; k++) {
		d[k] = CX_BL_ADDC(x[k], 0, c, &c);
	}
#else
	uint64_t c = 0;
	for (; k < s; k++) {
		d[k] = cx_bl_add3(x[k], y[k], c, &c);
	}
	for (; k < l && c; k++) {
		d[k] = cx_bl_add3(x[k], 0, c, &c);
	}
#endif
	if (d != x) {
		for (; k < l; k++) {
			d[k] = x[k];
		}
	}
	return (uint64_t)c;
}

// D[0..s) = X - Y over the first S limbs, then D[s..l) = X's limbs borrowed
// on (|X| >= |Y|, L X's length); answers the borrow out (0 when |X| >= |Y|).
static inline uint64_t cx_bl_subn(uint64_t *d, const uint64_t *x, const uint64_t *y, int64_t s, int64_t l) {
	int64_t k = 0;
#if defined(CX_BL_SUBC)
	unsigned long long b = 0;
	for (; k + 4 <= s; k += 4) {
		uint64_t x0 = x[k], x1 = x[k + 1], x2 = x[k + 2], x3 = x[k + 3];
		uint64_t y0 = y[k], y1 = y[k + 1], y2 = y[k + 2], y3 = y[k + 3];
		d[k] = CX_BL_SUBC(x0, y0, b, &b);
		d[k + 1] = CX_BL_SUBC(x1, y1, b, &b);
		d[k + 2] = CX_BL_SUBC(x2, y2, b, &b);
		d[k + 3] = CX_BL_SUBC(x3, y3, b, &b);
	}
	for (; k < s; k++) {
		d[k] = CX_BL_SUBC(x[k], y[k], b, &b);
	}
	for (; k < l && b; k++) {
		d[k] = CX_BL_SUBC(x[k], 0, b, &b);
	}
#else
	uint64_t b = 0;
	for (; k < s; k++) {
		d[k] = cx_bl_sub3(x[k], y[k], b, &b);
	}
	for (; k < l && b; k++) {
		d[k] = cx_bl_sub3(x[k], 0, b, &b);
	}
#endif
	if (d != x) {
		for (; k < l; k++) {
			d[k] = x[k];
		}
	}
	return (uint64_t)b;
}

// the leading zero bits of a non-zero word
static inline int cx_bl_nlz(uint64_t v) {
	return __builtin_clzll(v);
}

#endif
