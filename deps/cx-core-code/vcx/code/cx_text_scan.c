// cx_text_scan.c — the byte test of cx:texts-contain-any
// (https://github.com/cx-home/cx-core-code/issues/457), sixteen bytes a step.
// A text is flagged when one of its bytes is below BELOW (the highest control
// anchor + 1; 0: none) or equal to one of four anchor bytes (unused ones a
// repeat). Plain C on a 16-byte block of its own with no branch inside it,
// which the C compiler writes as vector code (NEON / SSE2): a dozen
// instructions a block, where a word test in V took ~45 a short text and ~120
// a 20-byte one (12-16 read). A flagged text is read again byte by byte with
// the needle table (stdlib_cx_scan.v), so this test need only never miss.
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// the test is inlined into the scan's loop (a call a text, its vector constants
// rebuilt each time, was most of what was left: 12-16 read)
#if defined(__GNUC__) || defined(__clang__)
#define CX_TS_INLINE static inline __attribute__((always_inline))
#else
#define CX_TS_INLINE static inline
#endif

// Under AddressSanitizer a load past a text's last byte is reported even inside
// its page (a short string literal sits in a global redzone; core-seat DECIDE-1
// 12-16), so a sanitizer build copies a short text into sixteen bytes of its own
// first; a release build keeps the page-safe load.
#if defined(__has_feature)
#if __has_feature(address_sanitizer)
#define CX_TS_ASAN 1
#endif
#endif
#if defined(__SANITIZE_ADDRESS__) && !defined(CX_TS_ASAN)
#define CX_TS_ASAN 1
#endif

// (arm64: NEON, its max-reduce one instruction; elsewhere plain C the compiler
// vectorizes)

// cx_ts_mask — sixteen 0, sixteen 0xff, sixteen 0: the sixteen bytes at
// cx_ts_mask + 32 - n keep lanes 0 to n - 1, at cx_ts_mask + n lanes 16 - n
// to 15, at cx_ts_mask + 16 all sixteen
static const unsigned char cx_ts_mask[48] = {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};

// cx_ts_flag16 answers whether a byte of the block at Q is flagged in a lane
// whose byte of KEEP is 0xff; FOUR: a2 and a3 are anchors of their own (else
// they repeat a0 and a1 and are not compared)
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
CX_TS_INLINE int cx_ts_flag16(const unsigned char* q, const unsigned char* keep, unsigned char below,
	unsigned char a0, unsigned char a1, unsigned char a2, unsigned char a3, int four) {
	uint8x16_t x = vld1q_u8(q);
	uint8x16_t f = vorrq_u8(vcltq_u8(x, vdupq_n_u8(below)),
		vorrq_u8(vceqq_u8(x, vdupq_n_u8(a0)), vceqq_u8(x, vdupq_n_u8(a1))));
	if (four) {
		f = vorrq_u8(f, vorrq_u8(vceqq_u8(x, vdupq_n_u8(a2)), vceqq_u8(x, vdupq_n_u8(a3))));
	}
	return vmaxvq_u8(vandq_u8(f, vld1q_u8(keep))) != 0;
}
#else
CX_TS_INLINE int cx_ts_flag16(const unsigned char* q, const unsigned char* keep, unsigned char below,
	unsigned char a0, unsigned char a1, unsigned char a2, unsigned char a3, int four) {
	unsigned char b[16];
	unsigned char m[16];
	memcpy(b, q, 16);
	memcpy(m, keep, 16);
	if (!four) {
		a2 = a0;
		a3 = a1;
	}
	unsigned char acc = 0;
	for (int k = 0; k < 16; k++) {
		unsigned char x = b[k];
		unsigned char f = (unsigned char)(((x < below) | (x == a0) | (x == a1) | (x == a2) | (x == a3)) ? 255 : 0);
		acc |= (unsigned char)(f & m[k]);
	}
	return acc;
}
#endif

// cx_ts_any answers whether a byte of the N bytes at P (N >= 1) is flagged.
// Every load is sixteen bytes inside the text or inside the 4 KB page the
// text's first byte is in: a text under sixteen bytes is loaded from its start
// when the page has sixteen bytes left (lanes 0 to N - 1 kept: mask + 32 - N),
// else ending at its last byte (the page then holds all sixteen; lanes 16 - N
// to 15 kept: mask + N); a longer text's last block overlaps the one before.
CX_TS_INLINE int cx_ts_any(const unsigned char* p, int n, unsigned char below,
	unsigned char a0, unsigned char a1, unsigned char a2, unsigned char a3, int four) {
	if (n <= 16) {
#ifdef CX_TS_ASAN
		unsigned char t[16] = {0};
		memcpy(t, p, (size_t)n);
		return cx_ts_flag16(t, cx_ts_mask + 32 - n, below, a0, a1, a2, a3, four);
#endif
		if (((uintptr_t)p & 4095) <= 4080) {
			return cx_ts_flag16(p, cx_ts_mask + 32 - n, below, a0, a1, a2, a3, four);
		}
		return cx_ts_flag16(p + n - 16, cx_ts_mask + n, below, a0, a1, a2, a3, four);
	}
	int i = 0;
	for (; i + 16 <= n; i += 16) {
		if (cx_ts_flag16(p + i, cx_ts_mask + 16, below, a0, a1, a2, a3, four)) {
			return 1;
		}
	}
	if (i < n) {
		return cx_ts_flag16(p + n - 16, cx_ts_mask + 16, below, a0, a1, a2, a3, four);
	}
	return 0;
}
