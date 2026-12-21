// cx-home/cx-core-code#300: ECDSA verify with the public key's comb table kept.
//
// mbedtls_ecdsa_verify computes u1*G + u2*Q in one mbedtls_ecp_muladd. G's comb
// table is the curve's static one (MBEDTLS_ECP_FIXED_POINT_OPTIM), but Q's is
// rebuilt on every call (ecp_precompute_comb: 39 % of an ES256 jwt-verify's
// samples on box-2, 11-21). mbedtls keeps a comb table only for a group's own
// generator, so a key's table lives in a group of its own whose generator is Q:
// u2*Q is that group's generator multiple (the table built once, on the first
// verify), u1*G the curve group's, and their sum is the curve group's
// mbedtls_ecp_muladd with both multipliers 1. The scalars, the range checks and
// the final comparison are mbedtls_ecdsa_verify_restartable's (ecdsa.c).
//
// Both groups are read-only once their table exists (the only write mbedtls
// makes to a group after loading it is that table, ecp_mul_comb), so the caller
// builds the table under its lock (cx_ec_keygrp_new) and verifies without it.

#ifndef CX_EC_VERIFY_CACHE_C
#define CX_EC_VERIFY_CACHE_C

#include <stdlib.h>
#include <string.h>
#include <mbedtls/ecp.h>
#include <mbedtls/bignum.h>

// a group whose generator is the uncompressed point pt (0x04 || x || y) on curve
// gid, with its comb table built; NULL when mbedtls will not read the point or
// the table cannot be built
static mbedtls_ecp_group *cx_ec_keygrp_new(int gid, const unsigned char *pt, size_t len) {
	mbedtls_ecp_group *g = (mbedtls_ecp_group *) calloc(1, sizeof(mbedtls_ecp_group));
	if (g == NULL) {
		return NULL;
	}
	mbedtls_ecp_group_init(g);
	mbedtls_ecp_point q, r;
	mbedtls_mpi two, zero;
	mbedtls_ecp_point_init(&q);
	mbedtls_ecp_point_init(&r);
	mbedtls_mpi_init(&two);
	mbedtls_mpi_init(&zero);
	int ok = mbedtls_ecp_group_load(g, (mbedtls_ecp_group_id) gid) == 0
		&& mbedtls_ecp_point_read_binary(g, &q, pt, len) == 0
		&& mbedtls_ecp_check_pubkey(g, &q) == 0;
	if (ok) {
		// the loaded group's table is the static one of the curve's G: drop it
		// (a static table is not freed: T_size 0) before G becomes Q
		g->MBEDTLS_PRIVATE(T) = NULL;
		g->MBEDTLS_PRIVATE(T_size) = 0;
		// the loaded G's limbs are the curve's static constants (read-only, never
		// freed): G starts empty so the copy allocates its own
		mbedtls_ecp_point_init(&g->G);
		ok = mbedtls_ecp_copy(&g->G, &q) == 0
			&& mbedtls_mpi_lset(&two, 2) == 0 && mbedtls_mpi_lset(&zero, 0) == 0
			// 2*G through the comb (a multiplier of 0 or 1 takes no table):
			// ecp_mul_comb stores the generator's table in the group
			&& mbedtls_ecp_muladd(g, &r, &two, &g->G, &zero, &g->G) == 0
			&& g->MBEDTLS_PRIVATE(T) != NULL;
	}
	mbedtls_ecp_point_free(&q);
	mbedtls_ecp_point_free(&r);
	mbedtls_mpi_free(&two);
	mbedtls_mpi_free(&zero);
	if (!ok) {
		// G is this function's copy (or empty): freed here and emptied, so the
		// group's free (which frees G only for a group not loaded from constants)
		// finds nothing to free twice
		mbedtls_ecp_point_free(&g->G);
		mbedtls_ecp_point_init(&g->G);
		mbedtls_ecp_group_free(g);
		free(g);
		return NULL;
	}
	return g;
}

// 1 = (r, s) is a valid signature over the hash buf[0..blen) by kg's generator on
// curve group cg, 0 = it is not, -1 = mbedtls failed to answer (the caller takes
// mbedtls_ecdsa_verify's path)
static int cx_ec_verify_cached(mbedtls_ecp_group *cg, mbedtls_ecp_group *kg,
		const unsigned char *buf, size_t blen, const unsigned char *rb, const unsigned char *sb, size_t size) {
	mbedtls_mpi r, s, e, s_inv, u1, u2, one, zero;
	mbedtls_ecp_point r1, r2, sum;
	mbedtls_mpi *all[8] = { &r, &s, &e, &s_inv, &u1, &u2, &one, &zero };
	for (int i = 0; i < 8; i++) {
		mbedtls_mpi_init(all[i]);
	}
	mbedtls_ecp_point_init(&r1);
	mbedtls_ecp_point_init(&r2);
	mbedtls_ecp_point_init(&sum);
	int ret = -1;
	if (mbedtls_mpi_read_binary(&r, rb, size) != 0 || mbedtls_mpi_read_binary(&s, sb, size) != 0) {
		goto done;
	}
	// 1 <= r, s < N (ecdsa.c: MBEDTLS_ERR_ECP_VERIFY_FAILED otherwise)
	if (mbedtls_mpi_cmp_int(&r, 1) < 0 || mbedtls_mpi_cmp_mpi(&r, &cg->N) >= 0
			|| mbedtls_mpi_cmp_int(&s, 1) < 0 || mbedtls_mpi_cmp_mpi(&s, &cg->N) >= 0) {
		ret = 0;
		goto done;
	}
	// e = the hash's leftmost nbits, reduced once modulo N (ecdsa.c derive_mpi)
	size_t n_size = (cg->nbits + 7) / 8;
	size_t use = blen > n_size ? n_size : blen;
	if (mbedtls_mpi_read_binary(&e, buf, use) != 0) {
		goto done;
	}
	if (use * 8 > cg->nbits && mbedtls_mpi_shift_r(&e, use * 8 - cg->nbits) != 0) {
		goto done;
	}
	if (mbedtls_mpi_cmp_mpi(&e, &cg->N) >= 0 && mbedtls_mpi_sub_mpi(&e, &e, &cg->N) != 0) {
		goto done;
	}
	// u1 = e / s, u2 = r / s (mod N)
	if (mbedtls_mpi_inv_mod(&s_inv, &s, &cg->N) != 0
			|| mbedtls_mpi_mul_mpi(&u1, &e, &s_inv) != 0 || mbedtls_mpi_mod_mpi(&u1, &u1, &cg->N) != 0
			|| mbedtls_mpi_mul_mpi(&u2, &r, &s_inv) != 0 || mbedtls_mpi_mod_mpi(&u2, &u2, &cg->N) != 0
			|| mbedtls_mpi_lset(&one, 1) != 0 || mbedtls_mpi_lset(&zero, 0) != 0) {
		goto done;
	}
	// u2*Q on the key's group (its table), u1*G on the curve's (the static one),
	// then their sum: muladd with multipliers 1 adds the two affine points
	if (mbedtls_ecp_muladd(kg, &r2, &u2, &kg->G, &zero, &kg->G) != 0
			|| mbedtls_ecp_muladd(cg, &r1, &u1, &cg->G, &zero, &cg->G) != 0) {
		goto done;
	}
	if (mbedtls_ecp_is_zero(&r1)) {
		if (mbedtls_ecp_copy(&sum, &r2) != 0) {
			goto done;
		}
	} else if (mbedtls_ecp_is_zero(&r2)) {
		if (mbedtls_ecp_copy(&sum, &r1) != 0) {
			goto done;
		}
	} else if (mbedtls_ecp_muladd(cg, &sum, &one, &r1, &one, &r2) != 0) {
		goto done;
	}
	if (mbedtls_ecp_is_zero(&sum)) {
		ret = 0;
		goto done;
	}
	// v = R.x mod N; valid iff v == r
	if (mbedtls_mpi_mod_mpi(&e, &sum.MBEDTLS_PRIVATE(X), &cg->N) != 0) {
		goto done;
	}
	ret = mbedtls_mpi_cmp_mpi(&e, &r) == 0 ? 1 : 0;
done:
	for (int i = 0; i < 8; i++) {
		mbedtls_mpi_free(all[i]);
	}
	mbedtls_ecp_point_free(&r1);
	mbedtls_ecp_point_free(&r2);
	mbedtls_ecp_point_free(&sum);
	return ret;
}

// the curve group gid with its generator's comb table present (the static one of
// the NIST curves, or built here and kept in the group), so no verify writes it;
// NULL when mbedtls will not load it
static mbedtls_ecp_group *cx_ec_curve_group_new(int gid) {
	mbedtls_ecp_group *g = (mbedtls_ecp_group *) calloc(1, sizeof(mbedtls_ecp_group));
	if (g == NULL) {
		return NULL;
	}
	mbedtls_ecp_group_init(g);
	mbedtls_ecp_point r;
	mbedtls_mpi two, zero;
	mbedtls_ecp_point_init(&r);
	mbedtls_mpi_init(&two);
	mbedtls_mpi_init(&zero);
	int ok = mbedtls_ecp_group_load(g, (mbedtls_ecp_group_id) gid) == 0
		&& mbedtls_mpi_lset(&two, 2) == 0 && mbedtls_mpi_lset(&zero, 0) == 0
		&& mbedtls_ecp_muladd(g, &r, &two, &g->G, &zero, &g->G) == 0
		&& g->MBEDTLS_PRIVATE(T) != NULL;
	mbedtls_ecp_point_free(&r);
	mbedtls_mpi_free(&two);
	mbedtls_mpi_free(&zero);
	if (!ok) {
		mbedtls_ecp_group_free(g);
		free(g);
		return NULL;
	}
	return g;
}

#endif // CX_EC_VERIFY_CACHE_C
