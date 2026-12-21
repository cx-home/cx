// crc32_ieee.h — CRC-32 (IEEE 802.3, reflected polynomial 0xEDB88320) with the
// ARMv8 CRC32 instructions where the compiler targets them
// (cx-platform-store#17, store.md §10.1). Bit for bit the value hash.crc32.sum
// answers; crc32_ieee.v falls back to a table-driven loop elsewhere.
#ifndef CX_CRC32_IEEE_H
#define CX_CRC32_IEEE_H
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
static inline int cx_crc32_ieee_has_hw(void) { return 1; }
// cx_crc32_ieee_hw_more — the CRC of a message whose leading bytes had CRC
// `crc0`, continued over `p` (crc0 = 0: the CRC of `p` alone)
static inline uint32_t cx_crc32_ieee_hw_more(uint32_t crc0, const uint8_t *p, size_t n) {
	uint32_t crc = ~crc0;
	while (n >= 32) {
		uint64_t a, b, c, d;
		memcpy(&a, p, 8);
		memcpy(&b, p + 8, 8);
		memcpy(&c, p + 16, 8);
		memcpy(&d, p + 24, 8);
		crc = __crc32d(crc, a);
		crc = __crc32d(crc, b);
		crc = __crc32d(crc, c);
		crc = __crc32d(crc, d);
		p += 32;
		n -= 32;
	}
	while (n >= 8) {
		uint64_t a;
		memcpy(&a, p, 8);
		crc = __crc32d(crc, a);
		p += 8;
		n -= 8;
	}
	while (n > 0) {
		crc = __crc32b(crc, *p);
		p++;
		n--;
	}
	return ~crc;
}
static inline uint32_t cx_crc32_ieee_hw(const uint8_t *p, size_t n) {
	return cx_crc32_ieee_hw_more(0, p, n);
}
#else
static inline int cx_crc32_ieee_has_hw(void) { return 0; }
static inline uint32_t cx_crc32_ieee_hw_more(uint32_t crc0, const uint8_t *p, size_t n) {
	(void)crc0;
	(void)p;
	(void)n;
	return 0;
}
static inline uint32_t cx_crc32_ieee_hw(const uint8_t *p, size_t n) {
	(void)p;
	(void)n;
	return 0;
}
#endif
#endif
