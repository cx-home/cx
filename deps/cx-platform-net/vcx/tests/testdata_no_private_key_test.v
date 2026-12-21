module main

import os

// testdata_no_private_key_test.v — KEY-1 fixture: no `*.pem` committed under
// vcx/tests/testdata/ carries a private-key block. The loopback TLS pair the
// real-socket tests need is generated at run time (tls_loopback_pair.v) into
// the ignored build dir, never committed — a private key checked into a
// public tree is a liability regardless of what it is a fixture for
// (RULED: D59a, RS-8).
//
// This is the fixture-first half of KEY-1: it was RED while
// h2_localhost_{cert,key}.pem still lived here (the key file's own
// "-----BEGIN ... PRIVATE KEY-----" header is exactly what this scans for),
// and it stays in the tree afterward as the guard against a future commit
// re-introducing one.

const private_key_markers = [
	'-----BEGIN PRIVATE KEY-----',
	'-----BEGIN RSA PRIVATE KEY-----',
	'-----BEGIN EC PRIVATE KEY-----',
	'-----BEGIN DSA PRIVATE KEY-----',
	'-----BEGIN ENCRYPTED PRIVATE KEY-----',
	'-----BEGIN OPENSSH PRIVATE KEY-----',
]

fn testdata_dir() string {
	return os.join_path(os.dir(@FILE), 'testdata')
}

fn test_no_private_key_block_under_testdata() {
	dir := testdata_dir()
	if !os.is_dir(dir) {
		// No testdata/ at all is the clean state this fixture drives
		// toward — trivially nothing under it carries a key.
		return
	}
	entries := os.ls(dir) or { panic('test_no_private_key_block_under_testdata: ls ${dir}: ${err}') }
	mut offenders := []string{}
	for name in entries {
		if !name.ends_with('.pem') {
			continue
		}
		path := os.join_path(dir, name)
		content := os.read_file(path) or {
			panic('test_no_private_key_block_under_testdata: read ${path}: ${err}')
		}
		for marker in private_key_markers {
			if content.contains(marker) {
				offenders << '${name} (${marker})'
				break
			}
		}
	}
	assert offenders.len == 0, 'private-key block committed under vcx/tests/testdata/: ${offenders.join(", ")} -- the loopback TLS pair is generated at run time (tls_loopback_pair.v), never committed (RULED: D59a)'
}
