module main

import os
import testenv

// session_persistence_test — the CROSS-PROGRAM property of RULED: 1395-a
// (#1395), which is ungradable inside one program.
//
// `conformance/platform/session.cxd` grades the store seam single-program, on
// the `mem://` default. It CANNOT grade the property the issue was filed
// about, because a conformance case is one `cx` process: "a session minted by
// one process resolves at another" needs two, and "the mem:// default does
// NOT survive that" needs the same two to disagree. This lane runs the pair.
//
// Four assertions, each a sentence from the ruling:
//   1. program 1 attaches under `file://<scratch>` and prints the session id
//      (the cookie value, §2.8) — and program 2, a DIFFERENT process, resolves
//      the SAME (principal, tenant) from that id alone;
//   2. the same pair over `mem://` does NOT resolve — pinning exactly what the
//      default does not survive (§4.3);
//   3. a reader scoped to tenant B cannot `by-id` a tenant-A session, even
//      holding its id (§9, the structural partition);
//   4. ... while the tenant-A-scoped read of the same id does resolve, so
//      assertion 3 is a partition and not a blanket failure.
//
// The `file://` store is a real write effect point, so both programs run with
// `--allow-read --allow-write` (store.md §15); `mem://` needs neither.

const golden_token = 'eyJhbGciOiJSUzI1NiIsImtpZCI6InJzYS0xIiwidHlwIjoiSldUIn0.eyJpc3MiOiJodHRwczovL2lkcC5leGFtcGxlIiwic3ViIjoidXNlci0xIiwiYXVkIjoibXktYXBpIiwiZXhwIjoxNzAwMDAzNjAwLCJuYmYiOjE2OTk5OTk5OTAsImlhdCI6MTY5OTk5OTk5MH0.e4bn1A_a5Q0_4IZxKWipmmrUCCdmNkiTUs071mBMtMVXb68RGPtV2FTR1nRWvM3Zw2XTMuBsk_Y1HPinat_2JQkm3s90lltrErpYOky6Nwm6ha57BxQ0Sg5kWxuQF5KhWUqHzePIVDTfkr0WeN591nDTDn6VuajLaHn2pjXBsaJ0reT6mh6v40UQcBW-yy-XOfrsMeGVj_qZd1UmlE81XN957rjPENcPpH2E1SHfVhu3fQP3QZapxtdMADgWmryw_z5O2lDIIWb7miT0siXRCDjVEhDzKH6Hsf1aUPcYx9x44o1B5OBpX6z1uM1SP0qaOZu6x26H0AbHj84nIISE1A'

const golden_jwks = '{\\"keys\\":[{\\"kid\\":\\"rsa-1\\",\\"kty\\":\\"RSA\\",\\"alg\\":\\"RS256\\",\\"n\\":\\"jdwwBcaMZQLoSNYGNEm3l03HIQqpRIv0eqLUNUCkyv7ysVw4i6vZgdYxcdU0D3kSvUCIjH-icqk4PCDx5AwkeNp55Nqt6wKXDv9TH5pr-Wc3BWmZ1sEOEwyN8QlI8_5EpY3i1w5tysDdeFuiR7BOjpkD49RZzF0YajmocsB4_jXoZcldVNCOChXAbEfOw-BtjFJRN0N3EksymF4azkey8Q3rX07sXkRHavRfAOnowH119RL1V-Xmk_DUX8wSR-2zdlp8FxitJWPgbMmnszsTgEQrThTwsuMrndqzJ_nQ7HTnuK2LXEFmFwXw9NADspq2ZnQmZiN7CXnEYG8WCApzxw\\",\\"e\\":\\"AQAB\\"}]}'

fn cx_bin() string {
	return testenv.cx_bin()
}

fn scratch_dir(label string) string {
	d := os.join_path(os.temp_dir(), 'cx_session_persist_${label}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn write_program(dir string, name string, src string) string {
	p := os.join_path(dir, name)
	os.write_file(p, src) or { panic(err) }
	return p
}

// store_url is the canonical `file://` URL for a scratch directory — an
// absolute path, trailing slash (store.md §3).
fn store_url(dir string) string {
	return 'file://${dir}/'
}

// attach_program mints a cookie session in `store` and prints ONLY the
// opaque session id — the cookie value a browser would carry to the next
// worker.
fn attach_program(store string) string {
	return "[?lib 'cx-platform/session']\n" + "[?lib 'cx-stdlib/crypto']\n" +
		"[?lib 'cx-stdlib/time']\n" +
		'[?let [= \$pair [\$session:attach-cookie [request scheme="https" [headers [header name="Authorization" value="Bearer ${golden_token}"]]] {jwks: [\$crypto:jwks-parse "${golden_jwks}"] tenant-claim: "aud" now: [\$time:datetime 2023 11 14 22 13 20] store: "${store}"}]] [= \$s [\$first \$pair]] \$s@id]\n'
}

// resolve_program reads the binding back through `cfg`, printing the
// principal id — or ABSENT when the session does not resolve there.
fn resolve_program(cfg string, id string) string {
	return "[?lib 'cx-platform/session']\n" +
		'[?let [= \$s [\$session:by-id "${id}" ${cfg}]] [?else [?let [= \$p [\$session:principal \$s]] \$p@id] "ABSENT"]]\n'
}

fn run(bin string, grants string, path string) (int, string) {
	r := os.execute('${bin} ${grants} ${path}')
	return r.exit_code, r.output.trim_space()
}

// ── 1 + 2 + 3 + 4 ────────────────────────────────────────────────────
fn test_a_file_store_session_crosses_processes_and_mem_does_not() {
	bin := cx_bin()
	dir := scratch_dir('x')
	defer {
		os.rmdir_all(dir) or {}
	}
	sdir := os.join_path(dir, 'sessions')
	os.mkdir_all(sdir) or { panic(err) }
	url := store_url(sdir)
	grants := '--allow-read --allow-write'

	// (1a) PROGRAM ONE — attach under the file:// store, print the cookie id.
	p1 := write_program(dir, 'attach.cx', attach_program(url))
	c1, out1 := run(bin, grants, p1)
	assert c1 == 0, 'program 1 (attach under ${url}) exited ${c1}: ${out1}'
	sid := out1
	assert sid.starts_with('s-'), 'program 1 did not print an opaque session id: ${out1}'

	// (1b) PROGRAM TWO — a DIFFERENT process resolves the SAME binding from
	// that id. This is the #1395 consequence closed: a cookie minted by one
	// worker resolves at the other.
	p2 := write_program(dir, 'resolve_file.cx', resolve_program('{store: "${url}"}', sid))
	c2, out2 := run(bin, grants, p2)
	assert c2 == 0, 'program 2 (resolve under ${url}) exited ${c2}: ${out2}'
	assert out2 == 'user-1', 'a file:// session did not cross the process boundary: got "${out2}", want "user-1"'

	// (2) THE SAME PAIR OVER mem:// — the default does NOT survive. Two
	// processes hold disjoint in-process tables, so the id resolves to
	// absence. This is the property §4.3 now states plainly.
	mp1 := write_program(dir, 'attach_mem.cx', attach_program('mem://'))
	mc1, mout1 := run(bin, '', mp1)
	assert mc1 == 0, 'mem:// attach exited ${mc1}: ${mout1}'
	msid := mout1
	assert msid.starts_with('s-'), 'mem:// attach did not print a session id: ${mout1}'
	mp2 := write_program(dir, 'resolve_mem.cx', resolve_program('{store: "mem://"}', msid))
	mc2, mout2 := run(bin, '', mp2)
	assert mc2 == 0, 'mem:// resolve exited ${mc2}: ${mout2}'
	assert mout2 == 'ABSENT', 'a mem:// session survived a process boundary — the default must NOT: got "${mout2}"'

	// (3) TENANT PARTITION — a reader scoped to a DIFFERENT tenant cannot
	// by-id the tenant-my-api session, even holding its id: it never forms
	// that tenant key at all (§9).
	p3 := write_program(dir, 'resolve_tenant_b.cx',
		resolve_program('{store: "${url}" tenant: "other-tenant"}', sid))
	c3, out3 := run(bin, grants, p3)
	assert c3 == 0, 'tenant-scoped resolve exited ${c3}: ${out3}'
	assert out3 == 'ABSENT', 'a tenant-B-scoped read reached a tenant-A session: got "${out3}"'

	// (4) ... and the SAME read scoped to the OWNING tenant resolves, so (3)
	// is a partition rather than a blanket failure of the tenant key.
	p4 := write_program(dir, 'resolve_tenant_a.cx',
		resolve_program('{store: "${url}" tenant: "my-api"}', sid))
	c4, out4 := run(bin, grants, p4)
	assert c4 == 0, 'owning-tenant resolve exited ${c4}: ${out4}'
	assert out4 == 'user-1', 'the owning tenant could not read its own session: got "${out4}"'
}
