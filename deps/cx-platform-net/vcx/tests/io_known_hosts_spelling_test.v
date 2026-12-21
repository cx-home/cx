module main

import os
import crypto.sha256
import encoding.base64
import cxnet

// io_known_hosts_spelling_test.v — DESIGN-2125 F1
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7452049532):
// a known-hosts row names the host key's SHA-256 digest either as cx's
// `sha2-256:<hex>` or as OpenSSH prints it, `SHA256:<base64, unpadded>`
// (ssh-keygen -lf); both bind, and a wrong digest in either spelling still
// refuses (the carrier then answers CXER6702 -> io CXER3418, unbound).
fn test_io_known_hosts_both_spellings() {
	digest := sha256.sum('a host key blob'.bytes())
	other := sha256.sum('another host key'.bytes())
	b64 := base64.encode(digest).trim_right('=')
	cases := [
		['hex binds', 'sha2-256:' + digest.hex(), 'true'],
		['openssh binds', 'SHA256:' + b64, 'true'],
		['wrong hex refused', 'sha2-256:' + other.hex(), 'false'],
		['wrong openssh refused', 'SHA256:' + base64.encode(other).trim_right('='), 'false'],
	]
	mut lines := []string{}
	mut ok_n := 0
	mut spell_n := 0
	for c in cases {
		got := cxnet.io_host_key_fingerprint_matches(c[1], digest)
		ok := '${got}' == c[2]
		if ok {
			ok_n++
			if c[0] in ['hex binds', 'openssh binds'] {
				spell_n++
			}
		}
		lines << '${c[0]:-22} ${if ok { 'ok' } else { 'FAIL' }} got=${got}'
	}
	lines << 'SPELLINGS BIND ${spell_n} of 2 (bar 2 of 2); ALL ${ok_n} of 4 (bar 4 of 4)'
	out := os.getenv_opt('IO_KNOWN_HOSTS_OUT') or {
		os.join_path(os.temp_dir(), 'io_known_hosts_spelling.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert ok_n == 4, lines.join('\n')
}
