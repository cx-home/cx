// nh_sha256_hw.h — the SHA-256 block function on the CPU's own SHA-2
// instructions, for NhSha256 (tooling.v). ARMv8 with the SHA2 extension known at
// compile time (every Apple arm64 target; a Linux arm64 build with
// -march=armv8-a+sha2): cx_nh_sha256_hw() answers 1 and
// cx_nh_sha256_blocks_hw runs whole 64-byte blocks. Every other target (x86-64,
// wasm32, a compiler that does not name the extension) answers 0 and the caller
// keeps its portable block function. The state is FIPS 180-4's eight words in
// order (a..h), as NhSha256.h holds them; the two forms answer the same digest
// for every input (nh_sha256_hw_test.v).
#ifndef CX_NH_SHA256_HW_H
#define CX_NH_SHA256_HW_H
#include <stddef.h>
#include <stdint.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_SHA2) && !defined(__TINYC__)
#include <arm_neon.h>

static const uint32_t cx_nh_sha256_hw_k[64] = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

static inline int cx_nh_sha256_hw(void) {
	return 1;
}

// n whole blocks at p into the state h (a..h)
static inline void cx_nh_sha256_blocks_hw(uint32_t *h, const uint8_t *p, size_t n) {
	uint32x4_t abcd = vld1q_u32(h);
	uint32x4_t efgh = vld1q_u32(h + 4);
	while (n-- > 0) {
		const uint32x4_t abcd0 = abcd;
		const uint32x4_t efgh0 = efgh;
		uint32x4_t m[4];
		// the message words are big-endian
		m[0] = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p)));
		m[1] = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 16)));
		m[2] = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 32)));
		m[3] = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 48)));
		// sixteen steps of four rounds; step r reads W[4r..4r+3] from m[r & 3]
		// and, while words are still owed, leaves W[4r+16..4r+19] there
		for (int r = 0; r < 16; r++) {
			const uint32x4_t wk = vaddq_u32(m[r & 3], vld1q_u32(cx_nh_sha256_hw_k + 4 * r));
			const uint32x4_t t = abcd;
			abcd = vsha256hq_u32(abcd, efgh, wk);
			efgh = vsha256h2q_u32(efgh, t, wk);
			if (r < 12) {
				m[r & 3] = vsha256su1q_u32(vsha256su0q_u32(m[r & 3], m[(r + 1) & 3]),
					m[(r + 2) & 3], m[(r + 3) & 3]);
			}
		}
		abcd = vaddq_u32(abcd, abcd0);
		efgh = vaddq_u32(efgh, efgh0);
		p += 64;
	}
	vst1q_u32(h, abcd);
	vst1q_u32(h + 4, efgh);
}

#else

static inline int cx_nh_sha256_hw(void) {
	return 0;
}

static inline void cx_nh_sha256_blocks_hw(uint32_t *h, const uint8_t *p, size_t n) {
	(void)h;
	(void)p;
	(void)n;
}

#endif
#endif
