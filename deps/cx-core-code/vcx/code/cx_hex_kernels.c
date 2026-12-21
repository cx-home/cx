// cx_hex_kernels.c — a bytes image's digits, sixteen octets a step
// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement reads
// 254 MB a 1 MiB chunk at a time; read-bytes writes each chunk's `0x…` image
// and to-string-utf8 decodes it again — a table lookup a digit each way was
// 170 ms of the streaming port's 450 ms of user time, cx build --native, box-2
// arm64). Each step works on a block of its own on the stack — arithmetic on
// bytes with no table and no branch, which the C compiler writes as vector
// code — so the digits may be written over the buffer the octets sit in.
#include <stddef.h>
#include <string.h>

// cx_hex_digits writes the two lower-case digits of each of the N octets at
// SRC into DST (2 * N bytes). SRC may be DST + N or further (the octets read
// into the digits' own tail): a block's sixteen octets are copied out before
// its thirty-two digits are written, and those end at or before the next
// block's octets; the last octets go one at a time, each read before its
// digits are written.
static void cx_hex_digits(unsigned char* dst, const unsigned char* src, size_t n) {
	size_t i = 0;
	for (; i + 16 <= n; i += 16) {
		unsigned char b[16];
		unsigned char o[32];
		memcpy(b, src + i, 16);
		for (int k = 0; k < 16; k++) {
			unsigned char h = (unsigned char)(b[k] >> 4);
			unsigned char l = (unsigned char)(b[k] & 15);
			o[2 * k] = (unsigned char)(h + '0' + (h > 9 ? 39 : 0));
			o[2 * k + 1] = (unsigned char)(l + '0' + (l > 9 ? 39 : 0));
		}
		memcpy(dst + 2 * i, o, 32);
	}
	for (; i < n; i++) {
		unsigned char h = (unsigned char)(src[i] >> 4);
		unsigned char l = (unsigned char)(src[i] & 15);
		dst[2 * i] = (unsigned char)(h + '0' + (h > 9 ? 39 : 0));
		dst[2 * i + 1] = (unsigned char)(l + '0' + (l > 9 ? 39 : 0));
	}
}

// cx_hex_octets writes the N octets the 2 * N hex digits at SRC spell (either
// case) into DST and answers 0; it answers 1 when any of the bytes is not a
// hex digit (DST then holds no answer).
static int cx_hex_octets(unsigned char* dst, const unsigned char* src, size_t n) {
	unsigned char bad = 0;
	size_t i = 0;
	for (; i + 16 <= n; i += 16) {
		unsigned char c[32];
		unsigned char v[32];
		unsigned char o[16];
		unsigned char e = 0;
		memcpy(c, src + 2 * i, 32);
		for (int k = 0; k < 32; k++) {
			unsigned char d = (unsigned char)(c[k] - '0');
			unsigned char a = (unsigned char)((unsigned char)(c[k] | 0x20) - 'a');
			unsigned char isd = (unsigned char)(d < 10);
			unsigned char isa = (unsigned char)(a < 6);
			v[k] = isd ? d : (unsigned char)(a + 10);
			e |= (unsigned char)!(isd | isa);
		}
		for (int k = 0; k < 16; k++) {
			o[k] = (unsigned char)((v[2 * k] << 4) | (v[2 * k + 1] & 15));
		}
		memcpy(dst + i, o, 16);
		bad |= e;
	}
	for (; i < n; i++) {
		unsigned char v2[2];
		for (int k = 0; k < 2; k++) {
			unsigned char ch = src[2 * i + k];
			unsigned char d = (unsigned char)(ch - '0');
			unsigned char a = (unsigned char)((unsigned char)(ch | 0x20) - 'a');
			unsigned char isd = (unsigned char)(d < 10);
			unsigned char isa = (unsigned char)(a < 6);
			v2[k] = isd ? d : (unsigned char)(a + 10);
			bad |= (unsigned char)!(isd | isa);
		}
		dst[i] = (unsigned char)((v2[0] << 4) | (v2[1] & 15));
	}
	return bad != 0;
}
