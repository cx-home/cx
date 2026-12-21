// cx-home/cx-core-code#300: P-256 ECDSA verify over fiat-crypto's field and
// scalar arithmetic (the V fork's thirdparty/fiat-p256, the code its mbedtls
// signs with: cx-home/v#39).
//
// mbedtls_ecdsa_verify does u1*G + u2*Q on mbedtls_mpi limbs, with a comb
// table rebuilt for Q on every call; the first lever kept Q's comb table per
// key (cx_ec_verify_cache.c), and the rest of an ES256 verify was still the
// generic bignum arithmetic (ecp_mod_p256, mbedtls_mpi_core_mla,
// ecp_double_jac, ecp_add_mixed). Here both multiples are fixed-base: a table
// of j * 16^i * P (i = 0..63, j = 1..15, affine, Montgomery form) for G, built
// once per process, and one for each public key, built on the key's first
// verify. u1*G + u2*Q is then at most 128 mixed additions and no doubling.
//
// Every input of a verify is public (the key, the hash, the signature), so the
// arithmetic here is variable time: a table entry is read by its index, and
// the exceptional cases of an addition (a doubling, a point and its negation,
// the point at infinity) are branches. The verdict is mbedtls_ecdsa_verify's:
// 1 <= r, s < n, e the hash's leftmost 256 bits reduced once modulo n,
// u1 = e/s, u2 = r/s, R = u1*G + u2*Q not infinity, and R.x mod n == r.
//
// Only where fiat's 64-bit code compiles (a 128-bit integer, gcc or clang):
// elsewhere (tcc) cx_p256v_key_new answers NULL and the caller keeps the
// mbedtls path.

#ifndef CX_P256_VERIFY_C
#define CX_P256_VERIFY_C

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if !defined(__TINYC__) && defined(__SIZEOF_INT128__) && (__SIZEOF_INT128__ == 16) \
	&& (defined(__GNUC__) || defined(__clang__)) && !defined(CX_P256V_OFF)
#define CX_P256V 1
#endif

#if defined(CX_P256V)

#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#elif defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#endif
// found through the -I flag stdlib_crypto_ec_mbedtls_notd_cx_no_pack_http_client.v
// sets (@VEXEROOT/thirdparty/fiat-p256)
#include "p256_64.c"
#include "p256_scalar_64.c"
#if defined(__clang__)
#pragma clang diagnostic pop
#elif defined(__GNUC__)
#pragma GCC diagnostic pop
#endif

typedef uint64_t cx_p256v_fe[4];

typedef struct {
	cx_p256v_fe x, y;
} cx_p256v_aff;

typedef struct {
	cx_p256v_fe x, y, z;
	int inf;
} cx_p256v_jac;

// j * 16^i * P at [i][j - 1]
typedef struct {
	cx_p256v_aff t[64][15];
} cx_p256v_table;

// big-endian constants of the curve (SEC 2 / FIPS 186-4 D.1.2.3)
static const unsigned char cx_p256v_p_be[32] = {
	0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
static const unsigned char cx_p256v_n_be[32] = {
	0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
	0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x51};
static const unsigned char cx_p256v_b_be[32] = {
	0x5a, 0xc6, 0x35, 0xd8, 0xaa, 0x3a, 0x93, 0xe7, 0xb3, 0xeb, 0xbd, 0x55, 0x76, 0x98, 0x86, 0xbc,
	0x65, 0x1d, 0x06, 0xb0, 0xcc, 0x53, 0xb0, 0xf6, 0x3b, 0xce, 0x3c, 0x3e, 0x27, 0xd2, 0x60, 0x4b};
static const unsigned char cx_p256v_gx_be[32] = {
	0x6b, 0x17, 0xd1, 0xf2, 0xe1, 0x2c, 0x42, 0x47, 0xf8, 0xbc, 0xe6, 0xe5, 0x63, 0xa4, 0x40, 0xf2,
	0x77, 0x03, 0x7d, 0x81, 0x2d, 0xeb, 0x33, 0xa0, 0xf4, 0xa1, 0x39, 0x45, 0xd8, 0x98, 0xc2, 0x96};
static const unsigned char cx_p256v_gy_be[32] = {
	0x4f, 0xe3, 0x42, 0xe2, 0xfe, 0x1a, 0x7f, 0x9b, 0x8e, 0xe7, 0xeb, 0x4a, 0x7c, 0x0f, 0x9e, 0x16,
	0x2b, 0xce, 0x33, 0x57, 0x6b, 0x31, 0x5e, 0xce, 0xcb, 0xb6, 0x40, 0x68, 0x37, 0xbf, 0x51, 0xf5};

// -1, 0, 1 as a < b, a == b, a > b (big-endian, 32 bytes)
static int cx_p256v_cmp(const unsigned char a[32], const unsigned char b[32]) {
	return memcmp(a, b, 32) < 0 ? -1 : (memcmp(a, b, 32) > 0 ? 1 : 0);
}

static int cx_p256v_is_zero32(const unsigned char a[32]) {
	unsigned char acc = 0;
	for (int i = 0; i < 32; i++) {
		acc |= a[i];
	}
	return acc == 0;
}

// out = a - b (big-endian, a >= b)
static void cx_p256v_sub32(unsigned char out[32], const unsigned char a[32], const unsigned char b[32]) {
	int borrow = 0;
	for (int i = 31; i >= 0; i--) {
		int d = (int) a[i] - (int) b[i] - borrow;
		borrow = d < 0;
		out[i] = (unsigned char) (d & 0xff);
	}
}

// out = a + b (big-endian); the carry out of the top byte
static int cx_p256v_add32(unsigned char out[32], const unsigned char a[32], const unsigned char b[32]) {
	int carry = 0;
	for (int i = 31; i >= 0; i--) {
		int d = (int) a[i] + (int) b[i] + carry;
		carry = d >> 8;
		out[i] = (unsigned char) (d & 0xff);
	}
	return carry;
}

// ---- field mod p, Montgomery domain ----------------------------------------

// a big-endian value below p, into the Montgomery domain
static void cx_p256v_fe_from_be(cx_p256v_fe out, const unsigned char b[32]) {
	unsigned char le[32];
	uint64_t t[4];
	for (int i = 0; i < 32; i++) {
		le[i] = b[31 - i];
	}
	fiat_p256_from_bytes(t, le);
	fiat_p256_to_montgomery(out, t);
}

static int cx_p256v_fe_is_zero(const cx_p256v_fe a) {
	uint64_t nz;
	fiat_p256_nonzero(&nz, a);
	return nz == 0;
}

static int cx_p256v_fe_eq(const cx_p256v_fe a, const cx_p256v_fe b) {
	return memcmp(a, b, sizeof(cx_p256v_fe)) == 0;
}

// out = a^(p-2) = 1/a (a nonzero); variable time (every input is public)
static void cx_p256v_fe_inv(cx_p256v_fe out, const cx_p256v_fe a) {
	cx_p256v_fe acc;
	unsigned char e[32];
	unsigned char two[32] = {0};
	two[31] = 2;
	cx_p256v_sub32(e, cx_p256v_p_be, two);
	fiat_p256_set_one(acc);
	for (int i = 0; i < 256; i++) {
		fiat_p256_square(acc, acc);
		if ((e[i / 8] >> (7 - i % 8)) & 1) {
			fiat_p256_mul(acc, acc, a);
		}
	}
	memcpy(out, acc, sizeof(cx_p256v_fe));
}

// ---- points: Jacobian (X/Z^2, Y/Z^3), a = -3 -------------------------------

static void cx_p256v_dbl(cx_p256v_jac *out, const cx_p256v_jac *in) {
	if (in->inf || cx_p256v_fe_is_zero(in->y)) {
		out->inf = 1;
		return;
	}
	// dbl-2001-b
	cx_p256v_fe delta, gamma, beta, alpha, t0, t1, x3, y3, z3;
	fiat_p256_square(delta, in->z);
	fiat_p256_square(gamma, in->y);
	fiat_p256_mul(beta, in->x, gamma);
	fiat_p256_sub(t0, in->x, delta);
	fiat_p256_add(t1, in->x, delta);
	fiat_p256_mul(alpha, t0, t1);
	fiat_p256_add(t0, alpha, alpha);
	fiat_p256_add(alpha, t0, alpha);
	// X3 = alpha^2 - 8 beta
	fiat_p256_square(x3, alpha);
	fiat_p256_add(t0, beta, beta);
	fiat_p256_add(t0, t0, t0);
	fiat_p256_add(t1, t0, t0);
	fiat_p256_sub(x3, x3, t1);
	// Z3 = (Y + Z)^2 - gamma - delta
	fiat_p256_add(t1, in->y, in->z);
	fiat_p256_square(z3, t1);
	fiat_p256_sub(z3, z3, gamma);
	fiat_p256_sub(z3, z3, delta);
	// Y3 = alpha (4 beta - X3) - 8 gamma^2
	fiat_p256_sub(t0, t0, x3);
	fiat_p256_mul(y3, alpha, t0);
	fiat_p256_square(t1, gamma);
	fiat_p256_add(t1, t1, t1);
	fiat_p256_add(t1, t1, t1);
	fiat_p256_add(t1, t1, t1);
	fiat_p256_sub(y3, y3, t1);
	memcpy(out->x, x3, sizeof(cx_p256v_fe));
	memcpy(out->y, y3, sizeof(cx_p256v_fe));
	memcpy(out->z, z3, sizeof(cx_p256v_fe));
	out->inf = 0;
}

// out = a + b, every case (either at infinity, a == b, a == -b); add-2007-bl
static void cx_p256v_add(cx_p256v_jac *out, const cx_p256v_jac *a, const cx_p256v_jac *b) {
	if (a->inf) {
		*out = *b;
		return;
	}
	if (b->inf) {
		*out = *a;
		return;
	}
	cx_p256v_fe z1z1, z2z2, u1, u2, s1, s2, h, r, hh, hhh, v, t0, x3, y3, z3;
	fiat_p256_square(z1z1, a->z);
	fiat_p256_square(z2z2, b->z);
	fiat_p256_mul(u1, a->x, z2z2);
	fiat_p256_mul(u2, b->x, z1z1);
	fiat_p256_mul(t0, b->z, z2z2);
	fiat_p256_mul(s1, a->y, t0);
	fiat_p256_mul(t0, a->z, z1z1);
	fiat_p256_mul(s2, b->y, t0);
	fiat_p256_sub(h, u2, u1);
	fiat_p256_sub(r, s2, s1);
	if (cx_p256v_fe_is_zero(h)) {
		if (cx_p256v_fe_is_zero(r)) {
			cx_p256v_dbl(out, a);
		} else {
			out->inf = 1;
		}
		return;
	}
	fiat_p256_square(hh, h);
	fiat_p256_mul(hhh, h, hh);
	fiat_p256_mul(v, u1, hh);
	fiat_p256_square(x3, r);
	fiat_p256_sub(x3, x3, hhh);
	fiat_p256_sub(x3, x3, v);
	fiat_p256_sub(x3, x3, v);
	fiat_p256_sub(t0, v, x3);
	fiat_p256_mul(y3, r, t0);
	fiat_p256_mul(t0, s1, hhh);
	fiat_p256_sub(y3, y3, t0);
	fiat_p256_mul(t0, a->z, b->z);
	fiat_p256_mul(z3, t0, h);
	memcpy(out->x, x3, sizeof(cx_p256v_fe));
	memcpy(out->y, y3, sizeof(cx_p256v_fe));
	memcpy(out->z, z3, sizeof(cx_p256v_fe));
	out->inf = 0;
}

// acc += b (b affine, never infinity), every case; madd-2007-bl's shape
static void cx_p256v_madd(cx_p256v_jac *acc, const cx_p256v_aff *b) {
	if (acc->inf) {
		memcpy(acc->x, b->x, sizeof(cx_p256v_fe));
		memcpy(acc->y, b->y, sizeof(cx_p256v_fe));
		fiat_p256_set_one(acc->z);
		acc->inf = 0;
		return;
	}
	cx_p256v_fe z1z1, u2, s2, h, r, hh, hhh, v, t0, x3, y3, z3;
	fiat_p256_square(z1z1, acc->z);
	fiat_p256_mul(u2, b->x, z1z1);
	fiat_p256_mul(t0, acc->z, z1z1);
	fiat_p256_mul(s2, b->y, t0);
	fiat_p256_sub(h, u2, acc->x);
	fiat_p256_sub(r, s2, acc->y);
	if (cx_p256v_fe_is_zero(h)) {
		if (cx_p256v_fe_is_zero(r)) {
			cx_p256v_dbl(acc, acc);
		} else {
			acc->inf = 1;
		}
		return;
	}
	fiat_p256_square(hh, h);
	fiat_p256_mul(hhh, h, hh);
	fiat_p256_mul(v, acc->x, hh);
	fiat_p256_square(x3, r);
	fiat_p256_sub(x3, x3, hhh);
	fiat_p256_sub(x3, x3, v);
	fiat_p256_sub(x3, x3, v);
	fiat_p256_sub(t0, v, x3);
	fiat_p256_mul(y3, r, t0);
	fiat_p256_mul(t0, acc->y, hhh);
	fiat_p256_sub(y3, y3, t0);
	fiat_p256_mul(z3, acc->z, h);
	memcpy(acc->x, x3, sizeof(cx_p256v_fe));
	memcpy(acc->y, y3, sizeof(cx_p256v_fe));
	memcpy(acc->z, z3, sizeof(cx_p256v_fe));
}

// ---- fixed-base tables -----------------------------------------------------

// tab = j * 16^i * (px, py), affine; 0 when an entry is infinity (it is not for a
// point of the group's prime order n, since j * 16^i is never a multiple of n)
static int cx_p256v_table_build(cx_p256v_table *tab, const cx_p256v_fe px, const cx_p256v_fe py) {
	enum { CX_P256V_ROWS = 64, CX_P256V_COLS = 15, CX_P256V_ALL = 64 * 15 };
	cx_p256v_jac *j = (cx_p256v_jac *) malloc(sizeof(cx_p256v_jac) * CX_P256V_ALL);
	cx_p256v_fe *pre = (cx_p256v_fe *) malloc(sizeof(cx_p256v_fe) * CX_P256V_ALL);
	if (j == NULL || pre == NULL) {
		free(j);
		free(pre);
		return 0;
	}
	cx_p256v_jac base;
	memcpy(base.x, px, sizeof(cx_p256v_fe));
	memcpy(base.y, py, sizeof(cx_p256v_fe));
	fiat_p256_set_one(base.z);
	base.inf = 0;
	int ok = 1;
	for (int i = 0; i < CX_P256V_ROWS && ok; i++) {
		cx_p256v_jac *row = &j[i * CX_P256V_COLS];
		row[0] = base;
		for (int c = 1; c < CX_P256V_COLS; c++) {
			cx_p256v_add(&row[c], &row[c - 1], &base);
		}
		// the next row's base, 16 * this one's
		cx_p256v_add(&base, &row[CX_P256V_COLS - 1], &base);
		for (int c = 0; c < CX_P256V_COLS; c++) {
			if (row[c].inf) {
				ok = 0;
			}
		}
	}
	if (ok) {
		// every Z inverted with one inversion (Montgomery's trick)
		cx_p256v_fe acc, inv, zi, zi2, zi3, t;
		memcpy(acc, j[0].z, sizeof(cx_p256v_fe));
		memcpy(pre[0], acc, sizeof(cx_p256v_fe));
		for (int k = 1; k < CX_P256V_ALL; k++) {
			fiat_p256_mul(acc, acc, j[k].z);
			memcpy(pre[k], acc, sizeof(cx_p256v_fe));
		}
		cx_p256v_fe_inv(inv, acc);
		for (int k = CX_P256V_ALL - 1; k >= 0; k--) {
			if (k > 0) {
				fiat_p256_mul(zi, inv, pre[k - 1]);
				fiat_p256_mul(inv, inv, j[k].z);
			} else {
				memcpy(zi, inv, sizeof(cx_p256v_fe));
			}
			fiat_p256_square(zi2, zi);
			fiat_p256_mul(zi3, zi2, zi);
			cx_p256v_aff *e = &tab->t[k / CX_P256V_COLS][k % CX_P256V_COLS];
			fiat_p256_mul(t, j[k].x, zi2);
			memcpy(e->x, t, sizeof(cx_p256v_fe));
			fiat_p256_mul(t, j[k].y, zi3);
			memcpy(e->y, t, sizeof(cx_p256v_fe));
		}
	}
	free(j);
	free(pre);
	return ok;
}

static cx_p256v_table *cx_p256v_g_table = NULL;

// G's table, built on the first call; the caller serializes the calls that may
// build it (cx_p256v_key_new runs under the cache's lock), and a verify reads it
// only through a key, so only after it exists
static int cx_p256v_g_ready(void) {
	if (cx_p256v_g_table != NULL) {
		return 1;
	}
	cx_p256v_table *t = (cx_p256v_table *) malloc(sizeof(cx_p256v_table));
	if (t == NULL) {
		return 0;
	}
	cx_p256v_fe gx, gy;
	cx_p256v_fe_from_be(gx, cx_p256v_gx_be);
	cx_p256v_fe_from_be(gy, cx_p256v_gy_be);
	if (!cx_p256v_table_build(t, gx, gy)) {
		free(t);
		return 0;
	}
	cx_p256v_g_table = t;
	return 1;
}

// ---- scalars mod n, Montgomery domain ----------------------------------------

// a big-endian value below n, into the Montgomery domain
static void cx_p256v_sc_from_be(uint64_t out[4], const unsigned char b[32]) {
	unsigned char le[32];
	uint64_t t[4];
	for (int i = 0; i < 32; i++) {
		le[i] = b[31 - i];
	}
	fiat_p256_scalar_from_bytes(t, le);
	fiat_p256_scalar_to_montgomery(out, t);
}

// a Montgomery-domain scalar, out of it, little-endian
static void cx_p256v_sc_to_le(unsigned char le[32], const uint64_t a[4]) {
	uint64_t t[4];
	fiat_p256_scalar_from_montgomery(t, a);
	fiat_p256_scalar_to_bytes(le, t);
}

// out = a^(n-2) = 1/a mod n (a nonzero); variable time (a is public)
static void cx_p256v_sc_inv(uint64_t out[4], const uint64_t a[4]) {
	uint64_t acc[4], w[16][4];
	unsigned char e[32];
	unsigned char two[32] = {0};
	two[31] = 2;
	cx_p256v_sub32(e, cx_p256v_n_be, two);
	// a fixed 4-bit window: w[k] = a^k
	fiat_p256_scalar_set_one(w[0]);
	memcpy(w[1], a, sizeof(w[1]));
	for (int k = 2; k < 16; k++) {
		fiat_p256_scalar_mul(w[k], w[k - 1], a);
	}
	fiat_p256_scalar_set_one(acc);
	for (int i = 0; i < 64; i++) {
		int nib = (e[i / 2] >> (i % 2 == 0 ? 4 : 0)) & 0x0f;
		if (i > 0) {
			for (int q = 0; q < 4; q++) {
				fiat_p256_scalar_square(acc, acc);
			}
		}
		if (nib != 0) {
			fiat_p256_scalar_mul(acc, acc, w[nib]);
		}
	}
	memcpy(out, acc, sizeof(acc));
}

// ---- the public surface ------------------------------------------------------

typedef struct {
	cx_p256v_table tab;
} cx_p256v_key;

// the key 0x04 || x || y (65 bytes) with its table built (and G's, the first
// time); NULL when the encoding is not an uncompressed point of the curve, or
// on an allocation failure
static void *cx_p256v_key_new(const unsigned char *pt, size_t len) {
	if (len != 65 || pt[0] != 0x04) {
		return NULL;
	}
	// 0 <= x, y < p and y^2 = x^3 - 3x + b (mbedtls_ecp_check_pubkey's checks;
	// (0, 0) is not on the curve, since b is not 0)
	if (cx_p256v_cmp(pt + 1, cx_p256v_p_be) >= 0 || cx_p256v_cmp(pt + 33, cx_p256v_p_be) >= 0) {
		return NULL;
	}
	cx_p256v_fe x, y, b, lhs, rhs, t;
	cx_p256v_fe_from_be(x, pt + 1);
	cx_p256v_fe_from_be(y, pt + 33);
	cx_p256v_fe_from_be(b, cx_p256v_b_be);
	fiat_p256_square(lhs, y);
	fiat_p256_square(rhs, x);
	fiat_p256_mul(rhs, rhs, x);
	fiat_p256_add(t, x, x);
	fiat_p256_add(t, t, x);
	fiat_p256_sub(rhs, rhs, t);
	fiat_p256_add(rhs, rhs, b);
	if (!cx_p256v_fe_eq(lhs, rhs)) {
		return NULL;
	}
	if (!cx_p256v_g_ready()) {
		return NULL;
	}
	cx_p256v_key *k = (cx_p256v_key *) malloc(sizeof(cx_p256v_key));
	if (k == NULL) {
		return NULL;
	}
	if (!cx_p256v_table_build(&k->tab, x, y)) {
		free(k);
		return NULL;
	}
	return k;
}

// 1 = (r, s) (big-endian, 32 bytes each) is a valid signature over the hash
// buf[0..blen) by key, 0 = it is not
static int cx_p256v_verify(const void *key, const unsigned char *buf, size_t blen, const unsigned char *rb,
		const unsigned char *sb) {
	const cx_p256v_key *k = (const cx_p256v_key *) key;
	// 1 <= r, s < n
	if (cx_p256v_is_zero32(rb) || cx_p256v_is_zero32(sb) || cx_p256v_cmp(rb, cx_p256v_n_be) >= 0
			|| cx_p256v_cmp(sb, cx_p256v_n_be) >= 0) {
		return 0;
	}
	// e = the hash's leftmost 256 bits (a shorter hash is its own value), reduced
	// once modulo n
	unsigned char eb[32] = {0};
	if (blen >= 32) {
		memcpy(eb, buf, 32);
	} else {
		memcpy(eb + 32 - blen, buf, blen);
	}
	if (cx_p256v_cmp(eb, cx_p256v_n_be) >= 0) {
		cx_p256v_sub32(eb, eb, cx_p256v_n_be);
	}
	// u1 = e / s, u2 = r / s (mod n)
	uint64_t e[4], r[4], s[4], si[4], u1[4], u2[4];
	cx_p256v_sc_from_be(e, eb);
	cx_p256v_sc_from_be(r, rb);
	cx_p256v_sc_from_be(s, sb);
	cx_p256v_sc_inv(si, s);
	fiat_p256_scalar_mul(u1, e, si);
	fiat_p256_scalar_mul(u2, r, si);
	unsigned char l1[32], l2[32];
	cx_p256v_sc_to_le(l1, u1);
	cx_p256v_sc_to_le(l2, u2);
	// R = u1 * G + u2 * Q: one table entry per nonzero 4-bit digit of each
	cx_p256v_jac acc;
	acc.inf = 1;
	for (int i = 0; i < 64; i++) {
		int d = (l1[i / 2] >> (4 * (i % 2))) & 0x0f;
		if (d != 0) {
			cx_p256v_madd(&acc, &cx_p256v_g_table->t[i][d - 1]);
		}
	}
	for (int i = 0; i < 64; i++) {
		int d = (l2[i / 2] >> (4 * (i % 2))) & 0x0f;
		if (d != 0) {
			cx_p256v_madd(&acc, &k->tab.t[i][d - 1]);
		}
	}
	if (acc.inf) {
		return 0;
	}
	// R.x mod n == r, without leaving Jacobian coordinates: R.x = X / Z^2 < p, so
	// R.x mod n == r iff X == r Z^2, or (r + n < p and) X == (r + n) Z^2
	cx_p256v_fe zz, rf, t;
	fiat_p256_square(zz, acc.z);
	cx_p256v_fe_from_be(rf, rb);
	fiat_p256_mul(t, rf, zz);
	if (cx_p256v_fe_eq(t, acc.x)) {
		return 1;
	}
	unsigned char rn[32];
	if (cx_p256v_add32(rn, rb, cx_p256v_n_be) == 0 && cx_p256v_cmp(rn, cx_p256v_p_be) < 0) {
		cx_p256v_fe_from_be(rf, rn);
		fiat_p256_mul(t, rf, zz);
		if (cx_p256v_fe_eq(t, acc.x)) {
			return 1;
		}
	}
	return 0;
}

#else

// no 128-bit integer here (tcc): the caller keeps the mbedtls path
static void *cx_p256v_key_new(const unsigned char *pt, size_t len) {
	(void) pt;
	(void) len;
	return NULL;
}

static int cx_p256v_verify(const void *key, const unsigned char *buf, size_t blen, const unsigned char *rb,
		const unsigned char *sb) {
	(void) key;
	(void) buf;
	(void) blen;
	(void) rb;
	(void) sb;
	return -1;
}

#endif // CX_P256V

#endif // CX_P256_VERIFY_C
