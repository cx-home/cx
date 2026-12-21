@[has_globals]
module code

import sync

// cx-home/cx-core-code#156: ECDSA verify through mbedtls where it is linked.
//
// crypto_ecdsa_verify (stdlib_crypto.v) does the curve arithmetic on
// math.big in affine coordinates: an ES256 jwt-verify cost ~21 ms of CPU, and
// a server that authenticates every request with a bearer JWT topped out on
// it. Every build that packs http-client already links V's net.mbedtls (this
// module imports it for TLS, net_core_notd_cx_no_pack_http_client.v), whose
// ECDSA verify is the same check at a fraction of the cost. The math.big path
// stays for the builds without it (the embed profile,
// stdlib_crypto_ec_mbedtls_d_cx_no_pack_http_client.v) and for wasm, where the
// mbedtls symbols are stubs (scripts/wasm/stubs/mbedtls_stub.c).
//
// The caller has already range-checked r and s and put the key on the curve,
// so the two paths refuse alike; this answers only the verdict.

// The wasm bundle's C has no mbedtls include path (its mbedtls symbols are
// stubs compiled apart, scripts/wasm/stubs/mbedtls_stub.c), so the headers are
// native-only, like every call below.
$if !wasm32_emcc ? {
	// cx_p256_verify.c includes fiat-crypto's P-256 field and scalar code from here
	#flag -I @VEXEROOT/thirdparty/fiat-p256
	#include <mbedtls/ecp.h>
	#include <mbedtls/ecdsa.h>
	#include <mbedtls/bignum.h>
	#include "cx_ec_verify_cache.c"
	#include "cx_p256_verify.c"
}

@[typedef]
struct C.mbedtls_ecp_group {}

@[typedef]
struct C.mbedtls_ecp_point {}

@[typedef]
struct C.mbedtls_mpi {}

fn C.mbedtls_ecp_group_init(&C.mbedtls_ecp_group)
fn C.mbedtls_ecp_group_free(&C.mbedtls_ecp_group)
fn C.mbedtls_ecp_group_load(&C.mbedtls_ecp_group, int) int
fn C.mbedtls_ecp_point_init(&C.mbedtls_ecp_point)
fn C.mbedtls_ecp_point_free(&C.mbedtls_ecp_point)
fn C.mbedtls_ecp_point_read_binary(&C.mbedtls_ecp_group, &C.mbedtls_ecp_point, &u8, usize) int
fn C.mbedtls_ecdsa_verify(&C.mbedtls_ecp_group, &u8, usize, &C.mbedtls_ecp_point, &C.mbedtls_mpi, &C.mbedtls_mpi) int
fn C.mbedtls_mpi_init(&C.mbedtls_mpi)
fn C.mbedtls_mpi_free(&C.mbedtls_mpi)
fn C.mbedtls_mpi_read_binary(&C.mbedtls_mpi, &u8, usize) int
fn C.cx_ec_keygrp_new(int, &u8, usize) voidptr
fn C.cx_ec_curve_group_new(int) voidptr
fn C.cx_ec_verify_cached(voidptr, voidptr, &u8, usize, &u8, &u8, usize) int
fn C.cx_p256v_key_new(&u8, usize) voidptr
fn C.cx_p256v_verify(voidptr, &u8, usize, &u8, &u8) int

// mbedtls_ecp_group_id (mbedtls/ecp.h): NONE, SECP192R1, SECP224R1, then these
fn crypto_ec_mbedtls_group(curve string) int {
	return match curve {
		'P-256' { 3 }
		'P-384' { 4 }
		'P-521' { 5 }
		else { 0 }
	}
}

// crypto_ec_fast_verify answers whether sig (raw r‖s, size bytes each) is a
// valid ECDSA signature over digest by the key (xb, yb) on curve, or none when
// mbedtls cannot answer (wasm, an unknown curve, a key it will not read) and
// the caller's math.big path decides.
fn crypto_ec_fast_verify(curve string, size int, xb []u8, yb []u8, digest []u8, sig []u8) ?bool {
	$if wasm32_emcc ? {
		return none
	} $else {
		gid := crypto_ec_mbedtls_group(curve)
		if gid == 0 || xb.len > size || yb.len > size || sig.len != 2 * size {
			return none
		}
		pt := crypto_ec_point_bytes(size, xb, yb)
		// cx-core-code#300: P-256 on fiat-crypto's arithmetic over fixed-base
		// tables (cx_p256_verify.c); the comb path below when no key answers
		if gid == 3 {
			pk := crypto_ec_p256_key(pt)
			if pk != unsafe { nil } {
				v := C.cx_p256v_verify(pk, digest.data, usize(digest.len), sig.data, unsafe { &sig[size] })
				if v >= 0 {
					return v == 1
				}
			}
		}
		cg, kg := crypto_ec_cached_groups(gid, pt)
		if cg != unsafe { nil } && kg != unsafe { nil } {
			v := C.cx_ec_verify_cached(cg, kg, digest.data, usize(digest.len), sig.data, unsafe { &sig[size] },
				usize(size))
			if v >= 0 {
				return v == 1
			}
		}
		return crypto_ec_plain_verify(curve, size, xb, yb, digest, sig)
	}
}

// the uncompressed point 0x04 ‖ x ‖ y, each coordinate left-padded to size
fn crypto_ec_point_bytes(size int, xb []u8, yb []u8) []u8 {
	mut pt := []u8{len: 1 + 2 * size}
	pt[0] = 0x04
	for i, b in xb {
		pt[1 + size - xb.len + i] = b
	}
	for i, b in yb {
		pt[1 + 2 * size - yb.len + i] = b
	}
	return pt
}

// cx-core-code#300: the groups cx_ec_verify_cached reads — the curve's, and the
// key's own (its generator the key, its comb table built) — loaded once each and
// kept for the process; both nil when mbedtls will not build them or the key
// cache is full (crypto_ec_key_cache_max keys: a server verifies a few IdP
// keys; past the bound a key takes mbedtls_ecdsa_verify's path, as before). The
// lock covers the lookups and the builds; a group is read-only once returned.
const crypto_ec_key_cache_max = 32

const g_ec_cache_mu = sync.new_mutex()

__global (
	g_ec_curve_groups     map[int]voidptr
	g_ec_key_groups       map[string]voidptr
	g_ec_key_tables_built int
	g_ec_cache_ready      bool
)

fn crypto_ec_cached_groups(gid int, pt []u8) (voidptr, voidptr) {
	// the wasm bundle has no mbedtls (its symbols are stubs) and no cx_ec_verify_cache.c
	$if wasm32_emcc ? {
		return voidptr(0), voidptr(0)
	} $else {
		key := '${gid}:' + pt.hex()
		g_ec_cache_mu.@lock()
		defer {
			g_ec_cache_mu.unlock()
		}
		if !g_ec_cache_ready {
			g_ec_curve_groups = map[int]voidptr{}
			g_ec_key_groups = map[string]voidptr{}
			g_ec_p256_keys = map[string]voidptr{}
			g_ec_cache_ready = true
		}
		mut cg := g_ec_curve_groups[gid] or { voidptr(0) }
		if cg == voidptr(0) {
			// the curve group, its generator's table built now (a static table for
			// the NIST curves; built and kept in the group otherwise), so no verify
			// writes it
			cg = C.cx_ec_curve_group_new(gid)
			if cg == unsafe { nil } {
				return unsafe { nil }, unsafe { nil }
			}
			g_ec_curve_groups[gid] = cg
		}
		if kg0 := g_ec_key_groups[key] {
			return cg, kg0
		}
		if g_ec_key_groups.len >= crypto_ec_key_cache_max {
			return unsafe { nil }, unsafe { nil }
		}
		kg := C.cx_ec_keygrp_new(gid, pt.data, usize(pt.len))
		if kg == unsafe { nil } {
			return unsafe { nil }, unsafe { nil }
		}
		g_ec_key_groups[key] = kg
		g_ec_key_tables_built++
		return cg, kg
	}
}

// the key tables built so far (the cache's test reads it)
fn crypto_ec_key_tables_built() int {
	g_ec_cache_mu.@lock()
	defer {
		g_ec_cache_mu.unlock()
	}
	return g_ec_key_tables_built
}

// cx-core-code#300: a P-256 key's fixed-base table (cx_p256v_key_new: 15 * 64
// affine points, 60 KB, and G's once per process), built on the key's first
// verify and kept for the process, under the same lock and bound as the comb
// groups; nil past the bound or where the fiat code is not compiled (tcc), and
// the caller takes the comb path
__global (
	g_ec_p256_keys         map[string]voidptr
	g_ec_p256_tables_built int
)

fn crypto_ec_p256_key(pt []u8) voidptr {
	$if wasm32_emcc ? {
		return voidptr(0)
	} $else {
		key := pt.bytestr()
		g_ec_cache_mu.@lock()
		defer {
			g_ec_cache_mu.unlock()
		}
		if !g_ec_cache_ready {
			g_ec_curve_groups = map[int]voidptr{}
			g_ec_key_groups = map[string]voidptr{}
			g_ec_p256_keys = map[string]voidptr{}
			g_ec_cache_ready = true
		}
		if pk0 := g_ec_p256_keys[key] {
			return pk0
		}
		if g_ec_p256_keys.len >= crypto_ec_key_cache_max {
			return unsafe { nil }
		}
		pk := C.cx_p256v_key_new(pt.data, usize(pt.len))
		if pk == unsafe { nil } {
			return unsafe { nil }
		}
		g_ec_p256_keys[key] = pk
		g_ec_p256_tables_built++
		return pk
	}
}

// the P-256 key tables built so far (the cache's test reads it)
fn crypto_ec_p256_tables_built() int {
	g_ec_cache_mu.@lock()
	defer {
		g_ec_cache_mu.unlock()
	}
	return g_ec_p256_tables_built
}

// mbedtls_ecdsa_verify on a group loaded for this call: the path before
// cx-core-code#300, and the fallback when no cached group answers
fn crypto_ec_plain_verify(curve string, size int, xb []u8, yb []u8, digest []u8, sig []u8) ?bool {
	$if wasm32_emcc ? {
		return none
	} $else {
		gid := crypto_ec_mbedtls_group(curve)
		if gid == 0 || xb.len > size || yb.len > size || sig.len != 2 * size {
			return none
		}
		pt := crypto_ec_point_bytes(size, xb, yb)
		mut grp := C.mbedtls_ecp_group{}
		mut q := C.mbedtls_ecp_point{}
		mut r := C.mbedtls_mpi{}
		mut s := C.mbedtls_mpi{}
		C.mbedtls_ecp_group_init(&grp)
		C.mbedtls_ecp_point_init(&q)
		C.mbedtls_mpi_init(&r)
		C.mbedtls_mpi_init(&s)
		defer {
			C.mbedtls_ecp_group_free(&grp)
			C.mbedtls_ecp_point_free(&q)
			C.mbedtls_mpi_free(&r)
			C.mbedtls_mpi_free(&s)
		}
		if C.mbedtls_ecp_group_load(&grp, gid) != 0 {
			return none
		}
		if C.mbedtls_ecp_point_read_binary(&grp, &q, pt.data, usize(pt.len)) != 0 {
			return none
		}
		if C.mbedtls_mpi_read_binary(&r, sig.data, usize(size)) != 0
			|| C.mbedtls_mpi_read_binary(&s, unsafe { &sig[size] }, usize(size)) != 0 {
			return none
		}
		return C.mbedtls_ecdsa_verify(&grp, digest.data, usize(digest.len), &q, &r, &s) == 0
	}
}
