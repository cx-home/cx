module main

import os
import net
import time
import cxnet
import testenv
import xap as _

// either_spelling (cx-platform-net#5): the canonical serializer prints an
// atom-like text BARE (canonical.md §2.3) where it once quoted it, so an
// assert on a printed image accepts the value quoted or bare — the shape
// cx-private#1689 gave xap_umbrella_test.v's probe asserts. Only the quotes
// move; every other byte of the expected image is still asserted.
fn either_spelling(s string, quoted string) bool {
	return s.contains(quoted) || s.contains(quoted.replace("'", ''))
}

// sftp_real_socket_test.v — cx-platform/sftp over a REAL loopback session
// (spec/03-approved/platform/sftp.md; cx-private #1457, RULED: 1430-c, SSHL-1).
//
// conformance/platform/sftp.cxd grades every DECISION with no peer; these are
// the round trips it cannot reach, against the in-process SSH/SFTP test server
// (vcx/cxnet/sftp_test_server_notd_wasm32_emcc.v) booted HERE, on 127.0.0.1 and
// a port it picks, and the module's own client — libssh2 behind the V fork,
// over mbedTLS — driven by a cx program in a child process:
//
//   - the ORDER of open (S-1): a peer whose key is not the bound one saw a
//     connection and never a credential, and a host with no bound row is
//     refused before a socket is opened (S-2);
//   - the seven verbs round-tripped under password and public-key auth;
//   - the attack classes live: a path out of the root, a link out of it, a
//     name carrying CR LF, a listing over the bound, a transfer that stops (the
//     stall floor), a transfer cut mid-file and RESUMED from the partial the
//     cut left, and a resume against a source whose address moved;
//   - the status classes a peer answers: :not-found, :exists, :not-empty,
//     :busy.
//
// Loopback only, and the grant names it: `--allow-net=127.0.0.1` (a bare
// --allow-net is denied 127.0.0.0/8 by net.md §4.5's deny set).

fn run_cx(name string, prog string) string {
	p := os.join_path(os.temp_dir(), 'cx_sftp_${os.getpid()}_${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${p}')
	return r.output
}

fn boot(nodes map[string]cxnet.SftpTestNodeSpec) (&cxnet.SftpTestServer, map[string]string) {
	srv, keys := cxnet.sftp_test_server_start([
		cxnet.SftpTestUserSpec{
			name:     'drop'
			password: 'pw'
		},
		cxnet.SftpTestUserSpec{
			name: 'keyed'
			key:  true
		},
	], nodes) or { panic(err) }
	return srv, keys
}

fn prelude(srv &cxnet.SftpTestServer, fingerprint string) string {
	return "[?lib 'cx-platform/sftp']\n" +
		"[?let [= \$kh [known-hosts [host name='127.0.0.1' port=${srv.port} algorithm=${srv.algorithm} fingerprint='${fingerprint}']]]\n" +
		"      [= \$b [binding host='127.0.0.1' port=${srv.port} root='/srv/drop' known-hosts='drop-known-hosts' auth=password credential='drop-password' user='drop']]\n"
}

fn drop_tree() map[string]cxnet.SftpTestNodeSpec {
	mut n := map[string]cxnet.SftpTestNodeSpec{}
	n['/srv/drop/in/orders-1.csv'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  'id,qty\n1,2\n'.bytes()
		mtime: 1789376400
	}
	n['/srv/drop/in/orders-2.csv'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  'id,qty\n3,4\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/archive'] = cxnet.SftpTestNodeSpec{
		kind:  'dir'
		mtime: 1788220800
	}
	return n
}

// S-1: the host key is verified BEFORE the credential is used. The peer
// answered the port, presented its key, and was refused — it never saw a
// password.
fn test_a_host_key_mismatch_never_presents_the_credential() {
	mut srv, _ := boot(drop_tree())
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('mismatch', prelude(srv, 'sha2-256:deadbeef') +
		"  [?let [= \$e [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]] [probe [code [\$string \$e@code]] [presented [\$string \$e@presented]]]]]\n")
	assert either_spelling(out, "[code 'cx-err:CXER6701']"), out
	assert out.contains(srv.fingerprint), 'the refusal names the presented fingerprint: ${out}'
	assert srv.connect_count() == 1, 'the peer was dialled once: ${srv.connect_count()}'
	assert srv.credential_attempts() == 0, 'a refused peer saw a credential: ${srv.credential_attempts()}'
	assert srv.session_count() == 0
}

// S-2: no trust-on-first-use. A host with no bound row is refused before a
// socket is opened, so the peer never even sees the connection.
fn test_an_unknown_host_is_refused_before_the_socket() {
	mut srv, _ := boot(drop_tree())
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('unknown', "[?lib 'cx-platform/sftp']\n" +
		"[?let [= \$b [binding host='127.0.0.1' port=${srv.port} root='/srv/drop' known-hosts='drop-known-hosts' auth=password credential='drop-password' user='drop']]\n" +
		"  [\$string [\$sftp:open \$b {known-hosts: [known-hosts], credential: 'pw'}]@code]]\n")
	assert either_spelling(out, "'cx-err:CXER6702'"), out
	time.sleep(50 * time.millisecond)
	assert srv.credential_attempts() == 0
}

fn test_the_seven_verbs_round_trip_under_password_auth() {
	mut srv, _ := boot(drop_tree())
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('verbs', prelude(srv, srv.fingerprint) +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$l [\$sftp:list \$s 'in']]\n" + "      [= \$g [\$sftp:get \$s 'in/orders-1.csv']]\n" +
		"      [= \$p [\$sftp:put \$s 'archive/new.csv' 'a,b\\n']]\n" +
		"      [= \$st [\$sftp:stat \$s 'archive/new.csv']]\n" +
		"      [= \$mk [\$sftp:mkdir \$s 'in/2026']]\n" +
		"      [= \$rn [\$sftp:rename \$s 'archive/new.csv' 'in/2026/new.csv']]\n" +
		"      [= \$dl [\$sftp:delete \$s 'in/2026/new.csv']]\n" +
		"      [= \$c [\$sftp:close \$s]]\n" +
		'  [probe [state [\$string \$s@state]] [entries [\$count [?to-sequence [?for [in \$e \$l/entry] [yield 1]]]]] [got \$g@bytes] [put \$p@bytes \$p@complete] [size \$st@size] [made \$mk@path] [to \$rn@to] [gone \$dl@kind]]]\n')
	assert either_spelling(out, "[state 'open']"), out
	assert out.contains('[entries 2]'), out
	assert out.contains('[got 11]'), out
	assert out.contains('[put 4 true]'), out
	assert out.contains('[size 4]'), out
	assert either_spelling(out, "[made '/srv/drop/in/2026']"), out
	assert either_spelling(out, "[to '/srv/drop/in/2026/new.csv']"), out
	assert out.contains('[gone :file]'), out
	assert srv.session_count() == 1
	assert (cxnet.sftp_test_server_file(srv.id, '/srv/drop/in/2026/new.csv') or { []u8{} }).len == 0, 'the deleted file is gone from the tree'
}

// cx-private#1746 (owner ruling (a)): a server whose ONLY host key is
// ssh-ed25519 is verified and served. libssh2's mbedTLS backend carried no
// Ed25519, so the key exchange with such a peer failed and open refused it
// CXER6704; the fork now checks the host-key signature with crypto.ed25519
// (one crypto stack). The bound row pins ssh-ed25519 and the peer's
// fingerprint, and the session reaches a listing; a wrong fingerprint is
// still CXER6701 before any credential.
fn test_an_ed25519_only_server_is_verified_and_served() {
	srv, _ := cxnet.sftp_test_server_start_with([
		cxnet.SftpTestUserSpec{
			name:     'drop'
			password: 'pw'
		},
	], drop_tree(), 'ssh-ed25519') or { panic(err) }
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	assert srv.algorithm == 'ssh-ed25519'
	out := run_cx('ed25519', prelude(srv, srv.fingerprint) +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$l [\$sftp:list \$s 'in']]\n" + "      [= \$c [\$sftp:close \$s]]\n" +
		'  [probe [state [\$string \$s@state]] [algorithm [\$string \$s/host-key/@algorithm]] [entries [\$count [?to-sequence [?for [in \$e \$l/entry] [yield 1]]]]]]]\n')
	assert either_spelling(out, "[state 'open']"), 'an ed25519-only server was not served: ${out}'
	assert out.contains('ssh-ed25519'), out
	assert out.contains('[entries 2]'), out
	assert srv.session_count() == 1
	bad := run_cx('ed25519-mismatch', prelude(srv, 'sha2-256:deadbeef') +
		"  [?let [= \$e [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]] [probe [code [\$string \$e@code]]]]]\n")
	assert either_spelling(bad, "[code 'cx-err:CXER6701']"), bad
	assert srv.credential_attempts() == 1, 'the mismatched open presented a credential: ${srv.credential_attempts()}'
}

fn test_public_key_auth_reads_the_bound_key() {
	mut srv, keys := boot(drop_tree())
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	pem := keys['keyed'] or { panic('no generated key') }
	key_file := os.join_path(os.temp_dir(), 'cx_sftp_key_${os.getpid()}.pem')
	os.write_file(key_file, pem) or { panic(err) }
	defer {
		os.rm(key_file) or {}
	}
	prog := "[?lib 'cx-platform/sftp']\n[?lib 'cx-stdlib/io']\n" +
		"[?let [= \$kh [known-hosts [host name='127.0.0.1' port=${srv.port} algorithm=${srv.algorithm} fingerprint='${srv.fingerprint}']]]\n" +
		"      [= \$b [binding host='127.0.0.1' port=${srv.port} root='/srv/drop' known-hosts='drop-known-hosts' auth=public-key credential='drop-key' user='keyed']]\n" +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: [\$io:read-file '${key_file}']}]]\n" +
		"  [probe [state [\$string \$s@state]]]]\n"
	p := os.join_path(os.temp_dir(), 'cx_sftp_${os.getpid()}_key.cx')
	os.write_file(p, prog) or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-read=${os.temp_dir()} ${p}')
	assert either_spelling(r.output, "[state 'open']"), r.output
	assert srv.session_count() == 1
}

fn test_the_attack_classes_refuse_over_a_live_session() {
	mut tree := drop_tree()
	tree['/srv/drop/in/nightly'] = cxnet.SftpTestNodeSpec{
		kind:   'link'
		target: '/etc/shadow'
	}
	tree['/srv/drop/evil/ok\r\nDELE x'] = cxnet.SftpTestNodeSpec{
		kind: 'file'
		data: 'z'.bytes()
	}
	for i in 0 .. 3 {
		tree['/srv/drop/full/f${i}'] = cxnet.SftpTestNodeSpec{
			kind: 'file'
			data: 'x'.bytes()
		}
	}
	tree['/srv/drop/in/slow.csv'] = cxnet.SftpTestNodeSpec{
		kind:     'file'
		data:     []u8{len: 100000, init: `x`}
		stall_at: 10
	}
	mut srv, _ := boot(tree)
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('attacks', prelude(srv, srv.fingerprint) +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$esc [\$sftp:get \$s '../../etc/passwd']]\n" + "      [= \$abs [\$sftp:list \$s '/etc']]\n" +
		"      [= \$link [\$sftp:list \$s 'in']]\n" + "      [= \$ctl [\$sftp:list \$s 'evil']]\n" +
		"      [= \$over [\$sftp:list \$s 'full' {bounds: [bounds max-entries=2]}]]\n" +
		"      [= \$at [\$sftp:list \$s 'full' {bounds: [bounds max-entries=3]}]]\n" +
		"      [= \$slow [\$sftp:get \$s 'in/slow.csv' {bounds: [bounds stall-seconds=1]}]]\n" +
		'  [probe [esc [\$string \$esc@code]] [abs [\$string \$abs@code]] [link [\$string \$link@code]] [ctl [\$string \$ctl@code]] [over [\$string \$over@code]] [at [\$count [?to-sequence [?for [in \$e \$at/entry] [yield 1]]]]] [slow [\$string \$slow@code]]]]\n')
	assert either_spelling(out, "[esc 'cx-err:CXER6705']"), out
	assert either_spelling(out, "[abs 'cx-err:CXER6705']"), out
	assert either_spelling(out, "[link 'cx-err:CXER6706']"), out
	assert either_spelling(out, "[ctl 'cx-err:CXER6707']"), out
	assert either_spelling(out, "[over 'cx-err:CXER6713']"), out
	assert out.contains('[at 3]'), out
	assert either_spelling(out, "[slow 'cx-err:CXER6715']"), out
}

// A transfer cut mid-file answers CXER6700 (retryable: the operation did not
// complete) carrying the partial the cut left, and a resume from that partial
// under the same source address fetches exactly the remainder — while a
// resume under an address that moved is refused and never restarted.
fn test_a_truncated_transfer_resumes_from_the_partial_it_left() {
	mut tree := drop_tree()
	body := []u8{len: 1000000, init: u8(`a` + index % 26)}
	tree['/srv/drop/in/big.csv'] = cxnet.SftpTestNodeSpec{
		kind:    'file'
		data:    body
		drop_at: 600000
	}
	mut srv, _ := boot(tree)
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('resume', prelude(srv, srv.fingerprint) +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$cut [\$sftp:get \$s 'in/big.csv' {address: 'sha2-256:v1'}]]\n" +
		"      [= \$part [\$first \$cut/partial]]\n" +
		"      [= \$s2 [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$moved [\$sftp:get \$s2 'in/big.csv' {address: 'sha2-256:v2', partial: \$part}]]\n" +
		"      [= \$rest [\$sftp:get \$s2 'in/big.csv' {address: 'sha2-256:v1', partial: \$part}]]\n" +
		'  [probe [cut [\$string \$cut@code] \$cut@retryable] [held \$part@bytes] [moved [\$string \$moved@code]] [rest \$rest@offset \$rest@bytes \$rest@resumed \$rest@complete] [sum [+ \$part@bytes \$rest@bytes]]]]\n')
	assert either_spelling(out, "[cut 'cx-err:CXER6700' true]"), out
	assert either_spelling(out, "[moved 'cx-err:CXER6716']"), out
	assert out.contains('[sum 1000000]'), 'the partial and the resumed remainder are the whole file: ${out}'
	assert out.contains(' true true]'), 'the remainder was a resume and completed: ${out}'
	assert srv.connect_count() == 2, 'the lost session was re-established once: ${srv.connect_count()}'
}

// cx-platform-net#15: a connection's socket is closed by ONE owner. The
// server's stop used to close every accepted connection while that
// connection's serve thread closed it again on its way out, so a serve thread
// that ran late (a stalled read waking on `stopping`, a box at load 40) closed
// a descriptor NUMBER that a later socket had been given — the next test's
// live session was cut mid-transfer (the resume case lost its second session
// after 300,000 octets, 2026-10-09). Here the serve thread is held 400 ms
// past the stop; sockets opened in that window must all survive it.
fn test_a_stopped_servers_late_close_never_reaches_a_reused_descriptor() {
	mut srv, _ := boot(drop_tree())
	srv.close_delay_ms = 400
	mut probe := net.dial_tcp('127.0.0.1:${srv.port}') or { panic(err) }
	for i := 0; srv.connect_count() < 1 && i < 400; i++ {
		time.sleep(5 * time.millisecond)
	}
	assert srv.connect_count() == 1
	cxnet.sftp_test_server_stop(srv.id)
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := (l.addr() or { panic(err) }).port() or { panic(err) }
	mut near := []&net.TcpConn{}
	mut far := []&net.TcpConn{}
	for _ in 0 .. 8 {
		near << net.dial_tcp('127.0.0.1:${port}') or { panic(err) }
		far << l.accept() or { panic(err) }
	}
	time.sleep(900 * time.millisecond)
	for i in 0 .. near.len {
		near[i].write_string('ping${i}') or { assert false, 'pair ${i}: the write failed: ${err}' }
		far[i].set_read_timeout(2 * time.second)
		mut buf := []u8{len: 16}
		n := far[i].read(mut buf) or {
			assert false, 'pair ${i}: the read failed: ${err}'
			0
		}
		assert buf[..n].bytestr() == 'ping${i}', 'pair ${i}: a socket opened after the stop was cut'
	}
	for i in 0 .. near.len {
		near[i].close() or {}
		far[i].close() or {}
	}
	l.close() or {}
	probe.close() or {}
}

fn test_the_peers_statuses_land_in_their_classes() {
	mut tree := drop_tree()
	tree['/srv/drop/in/busy.csv'] = cxnet.SftpTestNodeSpec{
		kind:   'file'
		data:   'q'.bytes()
		status: 4
	}
	mut srv, _ := boot(tree)
	defer {
		cxnet.sftp_test_server_stop(srv.id)
	}
	out := run_cx('statuses', prelude(srv, srv.fingerprint) +
		"      [= \$s [\$sftp:open \$b {known-hosts: \$kh, credential: 'pw'}]]\n" +
		"      [= \$absent [\$sftp:delete \$s 'in/nope.csv']]\n" +
		"      [= \$exists [\$sftp:put \$s 'in/orders-1.csv' 'again']]\n" +
		"      [= \$mk [\$sftp:mkdir \$s 'archive']]\n" + "      [= \$ne [\$sftp:delete \$s 'in']]\n" +
		"      [= \$busy [\$sftp:get \$s 'in/busy.csv']]\n" +
		'  [probe [absent [\$string \$absent@code]] [exists [\$string \$exists@code]] [mk [\$string \$mk@code]] [ne [\$string \$ne@code]] [busy [\$string \$busy@code] \$busy@retryable]]]\n')
	assert either_spelling(out, "[absent 'cx-err:CXER6708']"), out
	assert either_spelling(out, "[exists 'cx-err:CXER6710']"), out
	assert either_spelling(out, "[mk 'cx-err:CXER6710']"), out
	assert either_spelling(out, "[ne 'cx-err:CXER6711']"), out
	assert either_spelling(out, "[busy 'cx-err:CXER6712' true]"), out
}
