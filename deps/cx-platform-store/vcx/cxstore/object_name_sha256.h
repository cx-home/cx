// object_name_sha256.h — SHA-256 compression with the CPU's SHA instructions
// (https://github.com/cx-home/cx-private/issues/2106 R2 L2): every pack read
// re-hashes the object it returns (self-verify, cx-platform-store#61), and the
// software rounds were a third of a journal fold. ARMv8 SHA2 (vsha256hq_u32)
// where the build targets it; x86-64 SHA-NI (_mm_sha256rnds2_epu32) when the
// CPU reports it (cpuid leaf 7 ebx bit 29, read once). object_name_sha256.v
// keeps the software rounds for every other target; both are FIPS 180-4
// bit for bit (pack_object_name_alloc_60_test against vlib's sum256).
#ifndef CX_OBJECT_NAME_SHA256_H
#define CX_OBJECT_NAME_SHA256_H
#include <stddef.h>
#include <stdint.h>

static const uint32_t cx_sha256_k[64] = {0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
	0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7,
	0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85,
	0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
	0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c,
	0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
	0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

#if !defined(__TINYC__) && defined(__aarch64__) && (defined(__ARM_FEATURE_SHA2) || defined(__ARM_FEATURE_CRYPTO))
#include <arm_neon.h>
static inline int cx_sha256_has_hw(void) { return 1; }
// cx_sha256_blocks_hw — `nb` 64-byte blocks at `p` into the state `h`
static inline void cx_sha256_blocks_hw(uint32_t *h, const uint8_t *p, size_t nb) {
	uint32x4_t s0 = vld1q_u32(h), s1 = vld1q_u32(h + 4);
	while (nb--) {
		uint32x4_t a0 = s0, a1 = s1;
		uint32x4_t m0 = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p)));
		uint32x4_t m1 = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 16)));
		uint32x4_t m2 = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 32)));
		uint32x4_t m3 = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(p + 48)));
		for (int r = 0; r < 16; r++) {
			uint32x4_t wk = vaddq_u32(m0, vld1q_u32(cx_sha256_k + 4 * r));
			uint32x4_t t = s0;
			s0 = vsha256hq_u32(s0, s1, wk);
			s1 = vsha256h2q_u32(s1, t, wk);
			if (r < 12) {
				uint32x4_t n = vsha256su1q_u32(vsha256su0q_u32(m0, m1), m2, m3);
				m0 = m1;
				m1 = m2;
				m2 = m3;
				m3 = n;
			} else {
				m0 = m1;
				m1 = m2;
				m2 = m3;
			}
		}
		s0 = vaddq_u32(s0, a0);
		s1 = vaddq_u32(s1, a1);
		p += 64;
	}
	vst1q_u32(h, s0);
	vst1q_u32(h + 4, s1);
}
#elif !defined(__TINYC__) && defined(__x86_64__) && (defined(__clang__) || defined(__GNUC__))
#include <cpuid.h>
#include <immintrin.h>
static inline int cx_sha256_has_hw(void) {
	unsigned a = 0, b = 0, c = 0, d = 0;
	if (__get_cpuid_max(0, 0) < 7) return 0;
	__cpuid_count(7, 0, a, b, c, d);
	if (!((b >> 29) & 1)) return 0; // SHA
	__cpuid(1, a, b, c, d);
	return ((c >> 19) & 1) && ((c >> 9) & 1); // SSE4.1, SSSE3
}
__attribute__((target("sha,sse4.1,ssse3"))) static void cx_sha256_blocks_hw(uint32_t *h, const uint8_t *p, size_t nb) {
	const __m128i bswap = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);
	__m128i t = _mm_loadu_si128((const __m128i *)h);        // d c b a
	__m128i s1 = _mm_loadu_si128((const __m128i *)(h + 4)); // h g f e
	t = _mm_shuffle_epi32(t, 0xB1);                         // c d a b
	s1 = _mm_shuffle_epi32(s1, 0x1B);                       // e f g h
	__m128i s0 = _mm_alignr_epi8(t, s1, 8);                 // a b e f
	s1 = _mm_blend_epi16(s1, t, 0xF0);                      // c d g h
	while (nb--) {
		__m128i a0 = s0, a1 = s1, m[4];
		for (int i = 0; i < 4; i++) m[i] = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(p + 16 * i)), bswap);
		for (int r = 0; r < 16; r++) {
			__m128i cur = m[r & 3];
			__m128i wk = _mm_add_epi32(cur, _mm_loadu_si128((const __m128i *)(cx_sha256_k + 4 * r)));
			s1 = _mm_sha256rnds2_epu32(s1, s0, wk);
			s0 = _mm_sha256rnds2_epu32(s0, s1, _mm_shuffle_epi32(wk, 0x0E));
			if (r < 12) {
				// W[4(r+4)..] = sha256msg2(sha256msg1(W0,W1) + alignr(W3,W2,4), W3)
				__m128i w0 = m[r & 3], w1 = m[(r + 1) & 3], w2 = m[(r + 2) & 3], w3 = m[(r + 3) & 3];
				__m128i x = _mm_add_epi32(_mm_sha256msg1_epu32(w0, w1), _mm_alignr_epi8(w3, w2, 4));
				m[r & 3] = _mm_sha256msg2_epu32(x, w3);
			}
		}
		s0 = _mm_add_epi32(s0, a0);
		s1 = _mm_add_epi32(s1, a1);
		p += 64;
	}
	t = _mm_shuffle_epi32(s0, 0x1B);      // f e b a
	s1 = _mm_shuffle_epi32(s1, 0xB1);     // d c h g
	s0 = _mm_blend_epi16(t, s1, 0xF0);    // d c b a
	s1 = _mm_alignr_epi8(s1, t, 8);       // h g f e
	_mm_storeu_si128((__m128i *)h, s0);
	_mm_storeu_si128((__m128i *)(h + 4), s1);
}
#else
static inline int cx_sha256_has_hw(void) { return 0; }
static inline void cx_sha256_blocks_hw(uint32_t *h, const uint8_t *p, size_t nb) {
	(void)h;
	(void)p;
	(void)nb;
}
#endif
#endif
