// cx_str_kernels.c — translate and reverse of a text's bytes, sixteen a step
// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement's
// streaming port reverses and complements 127 MB a 1 MiB chunk at a time;
// translate — a pass asking whether the subject is ASCII, then a table lookup
// a byte — was 65 ms and reverse, a word a step, 29 ms of ~300 ms of user time,
// cx build --native, box-2 arm64). On arm64 a step is two table lookups of
// sixteen indexes each (the 128-entry table in two halves of 64) or one
// reversal of sixteen bytes; elsewhere the plain loops below, which answer the
// same bytes.
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__aarch64__) && defined(__ARM_NEON) && !defined(__TINYC__)
#include <arm_neon.h>
#define CX_STR_KERNELS_NEON 1
#endif

// cx_str_translate7 writes TBL[b] for each of the N bytes b at SRC into DST
// (TBL has 128 entries; DST is SRC itself or does not overlap it) and answers the OR of the
// bytes it read: with the high bit set a byte past ASCII was among them and
// DST holds no answer — the caller reads the subject a code point at a time
// instead. One pass tells both.
static unsigned char cx_str_translate7(unsigned char* dst, const unsigned char* src, size_t n,
	const unsigned char* tbl) {
	unsigned char acc = 0;
	size_t i = 0;
#ifdef CX_STR_KERNELS_NEON
	uint8x16x4_t lo;
	uint8x16x4_t hi;
	for (int k = 0; k < 4; k++) {
		lo.val[k] = vld1q_u8(tbl + 16 * k);
		hi.val[k] = vld1q_u8(tbl + 64 + 16 * k);
	}
	const uint8x16_t c64 = vdupq_n_u8(64);
	uint8x16_t accv = vdupq_n_u8(0);
	// an index of 64 or more answers 0 from a half: a byte under 64 reads the
	// low half (its index less 64 wraps past 191), one of 64..127 the high
	for (; i + 32 <= n; i += 32) {
		uint8x16_t x0 = vld1q_u8(src + i);
		uint8x16_t x1 = vld1q_u8(src + i + 16);
		accv = vorrq_u8(accv, vorrq_u8(x0, x1));
		vst1q_u8(dst + i, vorrq_u8(vqtbl4q_u8(lo, x0), vqtbl4q_u8(hi, vsubq_u8(x0, c64))));
		vst1q_u8(dst + i + 16, vorrq_u8(vqtbl4q_u8(lo, x1), vqtbl4q_u8(hi, vsubq_u8(x1, c64))));
	}
	for (; i + 16 <= n; i += 16) {
		uint8x16_t x = vld1q_u8(src + i);
		accv = vorrq_u8(accv, x);
		vst1q_u8(dst + i, vorrq_u8(vqtbl4q_u8(lo, x), vqtbl4q_u8(hi, vsubq_u8(x, c64))));
	}
	acc = vmaxvq_u8(accv);
#else
	for (; i + 8 <= n; i += 8) {
		uint64_t w;
		memcpy(&w, src + i, 8);
		acc |= (unsigned char)((w & 0x8080808080808080ULL) != 0 ? 0x80 : 0);
		dst[i] = tbl[src[i] & 127];
		dst[i + 1] = tbl[src[i + 1] & 127];
		dst[i + 2] = tbl[src[i + 2] & 127];
		dst[i + 3] = tbl[src[i + 3] & 127];
		dst[i + 4] = tbl[src[i + 4] & 127];
		dst[i + 5] = tbl[src[i + 5] & 127];
		dst[i + 6] = tbl[src[i + 6] & 127];
		dst[i + 7] = tbl[src[i + 7] & 127];
	}
#endif
	for (; i < n; i++) {
		unsigned char c = src[i];
		acc |= c;
		dst[i] = tbl[c & 127];
	}
	return acc;
}

// cx_str_reverse writes the N bytes at SRC into DST last to first (DST and
// SRC do not overlap).
static void cx_str_reverse(unsigned char* dst, const unsigned char* src, size_t n) {
	size_t i = 0;
#ifdef CX_STR_KERNELS_NEON
	for (; i + 16 <= n; i += 16) {
		uint8x16_t x = vrev64q_u8(vld1q_u8(src + n - 16 - i));
		vst1q_u8(dst + i, vextq_u8(x, x, 8));
	}
#else
	for (; i + 8 <= n; i += 8) {
		uint64_t w;
		memcpy(&w, src + n - 8 - i, 8);
		w = ((w & 0x00ff00ff00ff00ffULL) << 8) | ((w >> 8) & 0x00ff00ff00ff00ffULL);
		w = ((w & 0x0000ffff0000ffffULL) << 16) | ((w >> 16) & 0x0000ffff0000ffffULL);
		w = (w << 32) | (w >> 32);
		memcpy(dst + i, &w, 8);
	}
#endif
	for (; i < n; i++) {
		dst[i] = src[n - 1 - i];
	}
}

// cx_str_reverse7 is cx_str_reverse that also tells what it read: it answers
// 0 when every byte was ASCII and none a CR — the texts whose grapheme
// clusters are their bytes, so DST holds the text reversed — and non-zero
// otherwise (DST then holds no answer: the caller reverses the clusters).
// One pass does both; the question was a pass of its own before the reversal.
static int cx_str_reverse7(unsigned char* dst, const unsigned char* src, size_t n) {
	size_t i = 0;
	unsigned char acc = 0;
	int cr = 0;
#ifdef CX_STR_KERNELS_NEON
	const uint8x16_t crv = vdupq_n_u8(13);
	uint8x16_t accv = vdupq_n_u8(0);
	uint8x16_t crm = vdupq_n_u8(0);
	for (; i + 16 <= n; i += 16) {
		uint8x16_t x = vld1q_u8(src + n - 16 - i);
		accv = vorrq_u8(accv, x);
		crm = vorrq_u8(crm, vceqq_u8(x, crv));
		x = vrev64q_u8(x);
		vst1q_u8(dst + i, vextq_u8(x, x, 8));
	}
	acc = vmaxvq_u8(accv);
	cr = vmaxvq_u8(crm) != 0;
#endif
	for (; i < n; i++) {
		unsigned char c = src[n - 1 - i];
		acc |= c;
		cr |= (c == 13);
		dst[i] = c;
	}
	return ((acc & 0x80) != 0) | (cr << 1);
}

// cx_str_revtr7 reverses the N bytes at P in their own place and writes TBL[b]
// for each (TBL has 128 entries), sixteen from each end a step, and answers
// what cx_str_reverse7 answers: 0 when every byte was ASCII and none a CR — P
// then holds the text reversed and translated — and non-zero otherwise (P then
// holds neither an answer nor its text: the caller makes the text again). A
// translate over a reverse of a text no name holds is this one pass, no
// second text and no third
// (https://github.com/cx-home/cx-private/issues/2052).
static int cx_str_revtr7(unsigned char* p, size_t n, const unsigned char* tbl) {
	size_t i = 0;
	size_t j = n;
	unsigned char acc = 0;
	int cr = 0;
#ifdef CX_STR_KERNELS_NEON
	uint8x16x4_t lo;
	uint8x16x4_t hi;
	for (int k = 0; k < 4; k++) {
		lo.val[k] = vld1q_u8(tbl + 16 * k);
		hi.val[k] = vld1q_u8(tbl + 64 + 16 * k);
	}
	const uint8x16_t c64 = vdupq_n_u8(64);
	const uint8x16_t crv = vdupq_n_u8(13);
	uint8x16_t accv = vdupq_n_u8(0);
	uint8x16_t crm = vdupq_n_u8(0);
	for (; i + 32 <= j; i += 16, j -= 16) {
		uint8x16_t a = vld1q_u8(p + i);
		uint8x16_t b = vld1q_u8(p + j - 16);
		accv = vorrq_u8(accv, vorrq_u8(a, b));
		crm = vorrq_u8(crm, vorrq_u8(vceqq_u8(a, crv), vceqq_u8(b, crv)));
		a = vrev64q_u8(a);
		a = vextq_u8(a, a, 8);
		b = vrev64q_u8(b);
		b = vextq_u8(b, b, 8);
		vst1q_u8(p + i, vorrq_u8(vqtbl4q_u8(lo, b), vqtbl4q_u8(hi, vsubq_u8(b, c64))));
		vst1q_u8(p + j - 16, vorrq_u8(vqtbl4q_u8(lo, a), vqtbl4q_u8(hi, vsubq_u8(a, c64))));
	}
	acc = vmaxvq_u8(accv);
	cr = vmaxvq_u8(crm) != 0;
#endif
	while (i < j) {
		unsigned char a = p[i];
		unsigned char b = p[j - 1];
		acc |= (unsigned char)(a | b);
		cr |= (a == 13) | (b == 13);
		p[i] = tbl[b & 127];
		p[j - 1] = tbl[a & 127];
		i++;
		j--;
	}
	return ((acc & 0x80) != 0) | (cr << 1);
}

// cx_str_striprevtr7 writes the bytes of the N at SRC that are not DROP, last first, each as
// TBL[b] (TBL has 128 entries), into the M bytes at DST — M is N less the count of DROP, so
// the answer ends at DST + M — and answers what cx_str_revtr7 answers for the kept bytes: 0
// when every one was ASCII and none a CR, non-zero otherwise (DST then holds no answer). The
// subject is read once, forward, sixteen bytes a step where DROP is not among them, and each
// step's sixteen are reversed, translated and stored at their place from the answer's end: a
// translate over a reverse over a replace that drops one byte is one pass, where the replace's
// text was made first (a memchr and a memmove a line) and reversed and translated after
// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement's lines of 60).
static int cx_str_striprevtr7(unsigned char* dst, size_t m, const unsigned char* src, size_t n,
	unsigned char drop, const unsigned char* tbl) {
	size_t i = 0;
	size_t w = m;
	unsigned char acc = 0;
	int cr = 0;
#ifdef CX_STR_KERNELS_NEON
	uint8x16x4_t lo;
	uint8x16x4_t hi;
	for (int k = 0; k < 4; k++) {
		lo.val[k] = vld1q_u8(tbl + 16 * k);
		hi.val[k] = vld1q_u8(tbl + 64 + 16 * k);
	}
	const uint8x16_t c64 = vdupq_n_u8(64);
	const uint8x16_t crv = vdupq_n_u8(13);
	const uint8x16_t dv = vdupq_n_u8(drop);
	uint8x16_t accv = vdupq_n_u8(0);
	uint8x16_t crm = vdupq_n_u8(0);
	// cx_str_drop1[k]: the shuffle of a reversed step whose source byte K was dropped — the bytes
	// before it keep their places from the top, the ones after it move up one (index 0 is a
	// byte stored below the answer, written again later); [16] keeps every byte
	unsigned char sh[17][16];
	for (int k = 0; k <= 16; k++) {
		for (int p = 0; p < 16; p++) {
			sh[k][p] = (unsigned char)(k == 16 || p > 15 - k ? p : (p == 0 ? 0 : p - 1));
		}
	}
	while (i + 16 <= n && w >= 16) {
		uint8x16_t a = vld1q_u8(src + i);
		uint8x16_t eq = vceqq_u8(a, dv);
		uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(eq), 4)), 0);
		int cnt = __builtin_popcountll(mask) >> 2;
		if (cnt > 1) {
			// two or more dropped: a byte at a time
			for (int q = 0; q < 16; q++) {
				unsigned char c = src[i + q];
				if (c == drop) {
					continue;
				}
				acc |= c;
				cr |= c == 13;
				dst[--w] = tbl[c & 127];
			}
			i += 16;
			continue;
		}
		size_t k = mask == 0 ? 16 : (size_t)(__builtin_ctzll(mask) >> 2);
		accv = vorrq_u8(accv, a);
		crm = vorrq_u8(crm, vbicq_u8(vceqq_u8(a, crv), eq));
		a = vrev64q_u8(a);
		a = vextq_u8(a, a, 8);
		a = vorrq_u8(vqtbl4q_u8(lo, a), vqtbl4q_u8(hi, vsubq_u8(a, c64)));
		vst1q_u8(dst + w - 16, vqtbl1q_u8(a, vld1q_u8(sh[k])));
		w -= 16 - (size_t)cnt;
		i += 16;
	}
	acc |= vmaxvq_u8(accv);
	cr |= vmaxvq_u8(crm) != 0;
#endif
	for (; i < n; i++) {
		unsigned char c = src[i];
		if (c == drop) {
			continue;
		}
		acc |= c;
		cr |= c == 13;
		dst[--w] = tbl[c & 127];
	}
	return ((acc & 0x80) != 0) | (cr << 1);
}

// cx_str_count_byte answers how many of the N bytes at P are C, sixteen a step on arm64 (a
// lane counts up to 255 steps before it is widened)
static size_t cx_str_count_byte(const unsigned char* p, size_t n, unsigned char c) {
	size_t k = 0;
	size_t i = 0;
#ifdef CX_STR_KERNELS_NEON
	const uint8x16_t cv = vdupq_n_u8(c);
	while (i + 16 <= n) {
		uint8x16_t cnt = vdupq_n_u8(0);
		size_t end = n - i >= 255 * 16 ? i + 255 * 16 : i + ((n - i) / 16) * 16;
		for (; i < end; i += 16) {
			cnt = vsubq_u8(cnt, vceqq_u8(vld1q_u8(p + i), cv));
		}
		k += vaddlvq_u8(cnt);
	}
#endif
	for (; i < n; i++) {
		k += p[i] == c;
	}
	return k;
}
