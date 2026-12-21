module main

import os
import time

// tls_loopback_pair.v — KEY-1: the loopback TLS test pair, generated at run
// time into the ignored build dir; no private-key body lives in this tree
// (RULED: D59a, RS-8, RS-36's spirit). crypto.md J-3 (the crypto module
// signs with material it is handed and does not generate certificates) and
// `ed25519-keypair` under the `random` capability do not cover X.509 cert
// issuance, and the V fork's mbedtls binding links the x509write object
// files (`vlib/net/mbedtls/mbedtls.c.v`'s `#flag` lines) without exposing
// them to V — no `fn C.mbedtls_x509write_*` anywhere in that file — so this
// shells out to the system `openssl`, named in CONTRIBUTING.md as this
// repository's one test-time toolchain dependency. Never a silent skip: a
// box with no `openssl` on PATH fails the calling test with a clear message.
//
// ONE shared helper for every real-socket test in this repository that
// needs a loopback TLS identity (imap_real_socket_test.v,
// smtp_real_socket_test.v — both embedded the same committed
// testdata/h2_localhost_{cert,key}.pem before this).

// TlsLoopbackPair is the pair a test wires into a `[tls cert= key=]` child
// or an implicit-TLS listener: two PEM files on disk, built fresh for this
// call.
struct TlsLoopbackPair {
pub:
	cert_path string
	key_path  string
}

// gen_tls_loopback_pair builds a self-signed loopback certificate + key
// into a fresh, per-call scratch directory under the process temp dir
// (never a tracked path, and never the committed testdata/ this replaces).
// ONE call hands back a MATCHING cert+key -- call it once per identity a
// test needs and read both paths off the one result; two independent calls
// would pair a certificate with a key that never signed it, and every
// verifying client's handshake would fail.
fn gen_tls_loopback_pair() TlsLoopbackPair {
	dir := os.join_path(os.temp_dir(), 'cx-key1-tls-${os.getpid()}-${rand_suffix()}')
	os.mkdir_all(dir) or { panic('gen_tls_loopback_pair: mkdir ${dir}: ${err}') }
	cert := os.join_path(dir, 'h2_localhost_cert.pem')
	key := os.join_path(dir, 'h2_localhost_key.pem')

	openssl := os.find_abs_path_of_executable('openssl') or {
		panic('gen_tls_loopback_pair: `openssl` not found on PATH -- this repository generates its loopback TLS test pair at run time with the system openssl (CONTRIBUTING.md, RULED: D59a); install it, this test does not skip silently')
	}

	cmd := '${openssl} req -x509 -newkey rsa:2048 -nodes ' +
		'-keyout ${key} -out ${cert} -days 7300 ' +
		'-subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1'
	res := os.execute(cmd)
	if res.exit_code != 0 {
		panic('gen_tls_loopback_pair: `openssl req -x509 -newkey` failed (exit ${res.exit_code}): ${res.output}')
	}
	if !os.exists(cert) || !os.exists(key) {
		panic('gen_tls_loopback_pair: openssl reported success but ${cert} / ${key} is missing')
	}
	return TlsLoopbackPair{
		cert_path: cert
		key_path:  key
	}
}

// Disjoint per-call salt: PID mixed with a nanosecond timestamp, so two
// calls in the same process never collide on a directory even when they
// land in the same microsecond.
fn rand_suffix() string {
	return (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())).hex()
}
