// cx_tls_spki.c — C shim for the net.md §3.6 `pin` check (#1396, RULED: 1396-a §2).
//
// net.md pins the SHA-256 of the peer's DER SubjectPublicKeyInfo — the KEY,
// not the certificate, so a renewal that keeps the key keeps the pin valid.
// mbedTLS exposes it as `mbedtls_x509_crt.pk_raw`, and the V wrapper
// (vlib/net/mbedtls) declares `C.mbedtls_x509_crt` as an OPAQUE struct with no
// fields — so the field cannot be reached from V without redeclaring that type
// and colliding with vlib's declaration. One C function instead: it takes the
// ssl context as a void* (so the V side needs no mbedTLS struct of its own)
// and hands back a borrowed pointer into mbedTLS's own parsed certificate,
// valid for as long as the connection is.
//
// Returns NULL with *out_len = 0 when there is no peer certificate (no
// handshake yet, or an anonymous cipher suite) — never a synthetic digest.
#ifndef CX_TLS_SPKI_H
#define CX_TLS_SPKI_H

#include <stddef.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>

const unsigned char *cx_tls_peer_spki(const void *ssl, size_t *out_len) {
	const mbedtls_x509_crt *crt;
	if (ssl == NULL || out_len == NULL) {
		if (out_len != NULL) {
			*out_len = 0;
		}
		return NULL;
	}
	crt = mbedtls_ssl_get_peer_cert((const mbedtls_ssl_context *)ssl);
	if (crt == NULL || crt->pk_raw.p == NULL || crt->pk_raw.len == 0) {
		*out_len = 0;
		return NULL;
	}
	*out_len = crt->pk_raw.len;
	return crt->pk_raw.p;
}

#endif /* CX_TLS_SPKI_H */
