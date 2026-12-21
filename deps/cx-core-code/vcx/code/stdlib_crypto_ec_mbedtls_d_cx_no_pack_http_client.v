module code

// cx-home/cx-core-code#156: a build without the http-client pack links no
// mbedtls, so ECDSA verify stays on crypto_ecdsa_verify's math.big path
// (stdlib_crypto_ec_mbedtls_notd_cx_no_pack_http_client.v has the fast one).
fn crypto_ec_fast_verify(curve string, size int, xb []u8, yb []u8, digest []u8, sig []u8) ?bool {
	return none
}
