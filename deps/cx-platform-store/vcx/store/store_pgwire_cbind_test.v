module store

// store_pgwire_cbind_test.v — cx-platform-store#105 piece E: the tls-server-end-point
// channel binding (RFC 5929 §4.1) a listener computes once from its [tls] cert, and the
// SASL mechanism list. The certificates below were minted once with OpenSSL 4.1 (CN=t)
// and their bindings computed by `openssl x509 -outform DER | openssl dgst -<hash>` —
// an oracle outside this code.

const pgcb_ec256 = '-----BEGIN CERTIFICATE-----
MIIBSzCB8qADAgECAhQBaReHNJdmYYfsL8oOO39MhEM7rjAKBggqhkjOPQQDAjAM
MQowCAYDVQQDDAF0MB4XDTI2MTIwMjE5MzIyOVoXDTM2MTEyOTE5MzIyOVowDDEK
MAgGA1UEAwwBdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABHZaB3EZExgG1+3s
j7gE+e0OQOcPM5Kj0vE8Oj1zk13NKlw+1tU5u2KkSjDZhlMvFar+rI1SKqV5f5c2
zGpaccejMjAwMB0GA1UdDgQWBBQMgEq7P4LfACqk5JPlqrv1HIe3mjAPBgNVHRMB
Af8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQDc75cg4S8qS4KFK9lTHjkyYXQ2
ByNu4W2IDaC3vHIf/QIgTeCq5mB2n2JpO0rRTLqUdzkzmdR0LoxoBBgjCRWaHm4=
-----END CERTIFICATE-----'

const pgcb_rsa384 = '-----BEGIN CERTIFICATE-----
MIIB0zCCATygAwIBAgIUen+L2SUPGDqejKbEkKVYGvNzXH4wDQYJKoZIhvcNAQEM
BQAwDDEKMAgGA1UEAwwBdDAeFw0yNjEyMDIxOTMyMjlaFw0zNjExMjkxOTMyMjla
MAwxCjAIBgNVBAMMAXQwgZ8wDQYJKoZIhvcNAQEBBQADgY0AMIGJAoGBAODdrrV9
XfiIjtxg9TSKnp+kmW+D26VkuGPkjnppQaXcsl7yIwwG0CpjjlbiwiN2EfwqMJ1d
CSfian6LqGVsuHwTMZ8KH185s173AewdV1nwo1FfzHWslVrgN7zLUtNtOeGAlu0h
1gz1bCTIu4QmqpbitD4CIDbuLqDmFLqNP8q1AgMBAAGjMjAwMB0GA1UdDgQWBBQ/
PMnvROwrl5dwSQceq4WPxEVWdTAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEB
DAUAA4GBAL7px96V0RsgzcZsjO4deg2Kq5DMxtPwVX4BXDZg+sJz0C9bjyaZlF6I
+olyKKLX88It8AL9GV9WH3eABT38Pp/vnnf3UhasNWebKFIByLAanKUyKqqtEqxL
e5MDYY1BRZmVNVzaYldXNx7Pnh2KZSJWi5mZI7yCMMjBxGRgPbgG
-----END CERTIFICATE-----'

const pgcb_pss512 = '-----BEGIN CERTIFICATE-----
MIICOzCCAXCgAwIBAgIUT952kc8C51SWX74Is88A0fsVT8gwQQYJKoZIhvcNAQEK
MDSgDzANBglghkgBZQMEAgMFAKEcMBoGCSqGSIb3DQEBCDANBglghkgBZQMEAgMF
AKIDAgE+MAwxCjAIBgNVBAMMAXQwHhcNMjYxMjAyMTkzMjI5WhcNMzYxMTI5MTkz
MjI5WjAMMQowCAYDVQQDDAF0MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQC9
HnsSiw6GEn3cCkd18JrjE/9CBdQIT10xjaaANPGga8mysuv31PqfomwsN2wpbaCY
befju9Ev5pwPg3h9GZKP0/gzBoKR/H6y+pwDkT9fp8JoobFHO788V+sfQ//dIgym
r6bX+39iMnhFndRd1YqZTJ+FKHKzvcVyyDHQhNFuQwIDAQABozIwMDAdBgNVHQ4E
FgQUtLYrIwqhgkgrpItYm8Y/gZeFlcAwDwYDVR0TAQH/BAUwAwEB/zBBBgkqhkiG
9w0BAQowNKAPMA0GCWCGSAFlAwQCAwUAoRwwGgYJKoZIhvcNAQEIMA0GCWCGSAFl
AwQCAwUAogMCAT4DgYEAtEZfa493ywbiCvvvEGwzl14F0JSdnbQ4O+wliSoJXe2v
ZWUpX2ZaPJeSksFQot81KRuk9IaoisKMNqUgzNyrmD3SbF+iyhe7dIa1ViMJRXfI
Qvnq6p8STdvvNHxe95mZmS4euW8L9SGbghOluOWdThqNdWjxoA7DUoSdCY3EJCQ=
-----END CERTIFICATE-----'

const pgcb_ed25519 = '-----BEGIN CERTIFICATE-----
MIIBCzCBvqADAgECAhRbxNyZiExZ5BzgaATRRtpNtiPfWTAFBgMrZXAwDDEKMAgG
A1UEAwwBdDAeFw0yNjEyMDIxOTMyMjlaFw0zNjExMjkxOTMyMjlaMAwxCjAIBgNV
BAMMAXQwKjAFBgMrZXADIQAwrZ7e/6FFnNyCQ6Sx6ITO77OCV6YzbP7B9iqNrnd2
gqMyMDAwHQYDVR0OBBYEFM3LRUe0dETxwHJYzod3OLqFSkdZMA8GA1UdEwEB/wQF
MAMBAf8wBQYDK2VwA0EAVaE0qdIUTiYfW2Z+Jgm3uEWLi1pBKuuWc6C6FQ9188EQ
dHzvlRFW9XbUYlQ9E5MZs2KIFMPo46Gh22dnlrknBA==
-----END CERTIFICATE-----'

fn test_cbind_hashes_the_first_certificate_by_its_signature_hash() {
	ec, why_ec := pg_scram_cbind(pgcb_ec256)
	assert why_ec == '' && ec.hex() == '3e3c1731c6f5f485d467f98ac6cdde660a3dd469aaec05b987ae1dde0d3104f6', 'ecdsa-with-SHA256: SHA-256 of the DER: ${ec.hex()} ${why_ec}'
	r3, why_r3 := pg_scram_cbind(pgcb_rsa384)
	assert why_r3 == '' && r3.hex() == 'e60966ef747b82c15899fecb42e9306f6640037d5bffc3ccf932efade46b4b1606a4418678d2ad5b5fb58b4bb4dc3b39', 'sha384WithRSA: SHA-384: ${r3.hex()} ${why_r3}'
	ps, why_ps := pg_scram_cbind(pgcb_pss512)
	assert why_ps == '' && ps.hex() == '78f1975afdf9530a271c1e55bf83db943783341778e7972d66ae9592f36b69457cf12091f0e049ada025e454b732ac3eaec9ba176c0717a478aea2941cd90d6a', 'RSASSA-PSS with SHA-512: its named hash: ${ps.hex()} ${why_ps}'
	// a chain: the FIRST certificate (the server's own) is bound
	ch, _ := pg_scram_cbind(pgcb_ec256 + '\n' + pgcb_rsa384 + '\n')
	assert ch == ec, 'a chain binds its first certificate'
}

fn test_an_eddsa_certificate_offers_no_plus() {
	ed, why := pg_scram_cbind(pgcb_ed25519)
	assert ed.len == 0 && why.contains('EdDSA'), 'Ed25519 names no hash: -PLUS is not offered (${why})'
	// with no binding the listener offers SCRAM-SHA-256 alone (and so takes 'y,,' as #104 does)
	assert pg_scram_mechs(ed.len > 0).bytestr() == 'SCRAM-SHA-256\x00\x00'
	_, why2 := pg_scram_cbind('not a certificate')
	assert why2 != ''
}

fn test_the_mechanism_list_offers_plus_first() {
	assert pg_scram_mechs(true).bytestr() == 'SCRAM-SHA-256-PLUS\x00SCRAM-SHA-256\x00\x00'
	assert pg_scram_mechs(false).bytestr() == 'SCRAM-SHA-256\x00\x00'
	// MD5 / SHA-1 signatures bind with SHA-256 (RFC 5929 §4.1); an unknown OID names none
	assert pg_sig_hash([u8(0x2a), 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x05], []u8{}) == 'sha256'
	assert pg_sig_hash([u8(0x2a), 0x03], []u8{}) == ''
}
