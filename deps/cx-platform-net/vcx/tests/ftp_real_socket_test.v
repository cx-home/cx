module main

import os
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

// ftp_real_socket_test.v — cx-platform/ftp over a REAL loopback FTPS session
// (spec/03-approved/platform/ftp.md; cx-private #1458, RULED: 1430-e, 1430-c).
//
// conformance/platform/ftp.cxd grades every DECISION with no peer; these are
// the round trips it cannot reach, against the in-process FTPS test server
// (vcx/cxnet/ftp_test_server_notd_wasm32_emcc.v) booted HERE, on 127.0.0.1
// and a port it picks, with a TLS identity generated at run time
// (tls_loopback_pair.v, KEY-1), and the module's own client — net's sockets
// and net.md §3.6's mbedTLS — driven by a cx program in a child process:
//
//   - the seven verbs round-tripped under explicit AUTH TLS and implicit TLS,
//     basic auth and the declared anonymous scheme, passive and the declared
//     active mode, MLSD and the LIST fallback;
//   - the attack classes live: a path out of the root, a link out of it, a
//     name carrying CR, a listing over the bound, a PASV reply naming a third
//     host (the bounce), a refused AUTH TLS that is never a cleartext session
//     (the password never crosses), a refused PROT P, a transfer that stalls
//     (the stall floor), a transfer cut mid-file and RESUMED from the partial
//     the cut left, a peer refusing REST, a LIST no reader recognizes;
//   - the reply classes a peer answers: :not-found, :exists, :not-empty,
//     :busy — and `open`'s idempotence per binding.
//
// Loopback only, and the grant names it: `--allow-net=127.0.0.1` (a bare
// --allow-net is denied 127.0.0.0/8 by net.md §4.5's deny set).

struct Ftps {
	cert string
	key  string
	dir  string
}

fn pair() Ftps {
	p := gen_tls_loopback_pair()
	return Ftps{
		cert: os.read_file(p.cert_path) or { panic(err) }
		key:  os.read_file(p.key_path) or { panic(err) }
		dir:  os.dir(p.cert_path)
	}
}

fn run_cx(name string, prog string) string {
	p := os.join_path(os.temp_dir(), 'cx_ftp_${os.getpid()}_${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${p}')
	return r.output
}

fn drop_tree() map[string]cxnet.FtpTestNode {
	mut n := map[string]cxnet.FtpTestNode{}
	n['/srv/drop/in/orders-1.csv'] = cxnet.FtpTestNode{
		data:  'id,qty\n1,2\n'.bytes()
		mtime: 1789376400
	}
	n['/srv/drop/in/orders-2.csv'] = cxnet.FtpTestNode{
		data:  'id,qty\n3,4\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/archive'] = cxnet.FtpTestNode{
		kind:  'dir'
		mtime: 1788220800
	}
	n['/srv/drop/out'] = cxnet.FtpTestNode{
		kind:  'dir'
		mtime: 1788220800
	}
	return n
}

fn boot(f Ftps, cfg_in cxnet.FtpTestConfig, nodes map[string]cxnet.FtpTestNode) &cxnet.FtpTestServer {
	mut cfg := cfg_in
	cfg.cert_pem = f.cert
	cfg.key_pem = f.key
	cfg.users['drop'] = 'pw'
	return cxnet.ftp_test_server_start(cfg, nodes) or { panic(err) }
}

fn done(srv &cxnet.FtpTestServer, f Ftps) {
	cxnet.ftp_test_server_stop(srv.id)
	os.rmdir_all(f.dir) or {}
}

fn esc(s string) string {
	return s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n')
}

// prelude binds $b (the binding) and $o (the resolved credential and the
// transport map — the CA is the test pair's certificate).
fn prelude(srv &cxnet.FtpTestServer, f Ftps, extra string) string {
	return "[?lib 'cx-platform/ftp']\n" +
		"[?let [= \$b [binding host='127.0.0.1' port=${srv.port} root='/srv/drop' tls=:${srv.cfg.tls} auth=basic credential='drop-password' user='drop' ${extra}]]\n" +
		'      [= \$o {credential: \'pw\', tls: {ca: "${esc(f.cert)}", server-name: \'localhost\'}}]\n'
}

fn test_the_seven_verbs_round_trip_under_explicit_tls() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('verbs', prelude(srv, f, 'mode=:passive') +
		'      [= \$s [\$ftp:open \$b \$o]]\n' + "      [= \$l [\$ftp:list \$s 'in']]\n" +
		"      [= \$st [\$ftp:stat \$s 'in/orders-1.csv']]\n" +
		"      [= \$g [\$ftp:get \$s 'in/orders-1.csv']]\n" +
		"      [= \$p [\$ftp:put \$s 'out/new.csv' [\$bytes-from-string-utf8 'a,b\\n1,2\\n']]]\n" +
		"      [= \$r [\$ftp:rename \$s 'out/new.csv' 'archive/new.csv']]\n" +
		"      [= \$m [\$ftp:mkdir \$s 'out/2026']]\n" + "      [= \$d [\$ftp:delete \$s 'in/orders-2.csv']]\n" +
		"      [= \$dd [\$ftp:delete \$s 'out/2026']]\n" +
		'  [probe [entries [\$count [?to-sequence [?for [in \$e \$l/entry] [yield \$e]]]]] [kind \$st@kind] [size \$st@size]\n' +
		'         [got [\$bytes-to-string-utf8 [\$first \$g/data]]] [complete \$g@complete] [put \$p@bytes]\n' +
		'         [to [\$string \$r@to]] [made [\$string \$m@path]] [deleted \$d@kind] [rmd \$dd@kind] [session [\$string \$s@data-protected]]]]\n')
	assert out.contains('[entries 2]'), out
	assert out.contains('[kind :file]'), out
	assert out.contains('[size 11]'), out
	assert either_spelling(out, "[got 'id,qty\\n1,2\\n']"), out
	assert out.contains('[complete true]'), out
	assert out.contains('[put 8]'), out
	assert either_spelling(out, "[to '/srv/drop/archive/new.csv']"), out
	assert either_spelling(out, "[made '/srv/drop/out/2026']"), out
	assert out.contains('[deleted :file]'), out
	assert out.contains('[rmd :dir]'), out
	assert either_spelling(out, "[session 'true']"), out
	b := srv.file('/srv/drop/archive/new.csv') or { panic('the put never arrived: ${out}') }
	assert b.bytestr() == 'a,b\n1,2\n'
	assert !srv.has('/srv/drop/in/orders-2.csv')
	_, logins, clear := srv.counts()
	assert logins == 1
	assert clear == 0, 'a PASS crossed the control channel in the clear'
}

fn test_the_listing_is_the_contracts_listing() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('listing', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"      [= \$l [\$ftp:list \$s '']]\n" +
		'  [probe [path [\$string \$l@path]] [complete \$l@complete] [names [\$str-join [?to-sequence [?for [in \$e \$l/entry] [yield [\$string \$e@name]]]] \',\']]]]\n')
	assert either_spelling(out, "[path '/srv/drop']"), out
	assert out.contains('[complete true]'), out
	assert either_spelling(out, "[names 'archive,in,out']"), out
}

fn test_implicit_tls_and_the_anonymous_scheme() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		tls:       'implicit'
		anonymous: true
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('implicit', "[?lib 'cx-platform/ftp']\n" +
		"[?let [= \$b [binding host='127.0.0.1' port=${srv.port} root='/srv/drop' tls=:implicit auth=anonymous]]\n" +
		'      [= \$s [\$ftp:open \$b {tls: {ca: "${esc(f.cert)}", server-name: \'localhost\'}}]]\n' +
		"      [= \$g [\$ftp:get \$s 'in/orders-2.csv']]\n" +
		'  [probe [tls \$s@tls] [got [\$bytes-to-string-utf8 [\$first \$g/data]]]]]\n')
	assert out.contains('[tls :implicit]'), out
	assert either_spelling(out, "[got 'id,qty\\n3,4\\n']"), out
}

fn test_active_mode_is_a_declared_opt_in_and_works() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('active', prelude(srv, f, 'mode=:active') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"      [= \$g [\$ftp:get \$s 'in/orders-1.csv']]\n" +
		'  [probe [mode \$s@mode] [complete \$g@complete]]]\n')
	assert out.contains('[mode :active]'), out
	assert out.contains('[complete true]'), out
}

fn test_the_list_fallback_and_an_unreadable_list() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		mlsd: false
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('list', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"      [= \$l [\$ftp:list \$s 'in']]\n" +
		'  [probe [facts \$s@facts] [names [\$str-join [?to-sequence [?for [in \$e \$l/entry] [yield [\$string \$e@name]]]] \',\']] [size [\$first \$l/entry]@size]]]\n')
	assert out.contains('[facts false]'), out
	assert either_spelling(out, "[names 'orders-1.csv,orders-2.csv']"), out
	assert out.contains('[size 11]'), out
	f2 := pair()
	mut srv2 := boot(f2, cxnet.FtpTestConfig{
		mlsd:       false
		list_shape: 'garbage'
	}, drop_tree())
	defer {
		done(srv2, f2)
	}
	out2 := run_cx('garbage', prelude(srv2, f2, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"  [\$string [\$ftp:list \$s 'in']@code]]\n")
	assert either_spelling(out2, "'cx-err:CXER6819'"), out2
}

fn test_a_pasv_reply_naming_a_third_host_is_never_dialed() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		epsv:      false
		pasv_host: '203.0.113.9'
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('bounce', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"  [\$string [\$ftp:list \$s 'in']@code]]\n")
	assert either_spelling(out, "'cx-err:CXER6802'"), out
}

fn test_a_refused_auth_tls_is_a_failed_session_and_never_sends_the_password() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		auth_tls: false
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('noauth', prelude(srv, f, '') + '  [\$string [\$ftp:open \$b \$o]@code]]\n')
	assert either_spelling(out, "'cx-err:CXER6801'"), out
	_, logins, clear := srv.counts()
	assert logins == 0
	assert clear == 0, 'the password crossed in the clear after a refused AUTH TLS'
}

fn test_a_refused_prot_p_is_the_quiet_downgrade_refused() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		prot_p: false
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('noprot', prelude(srv, f, '') + '  [\$string [\$ftp:open \$b \$o]@code]]\n')
	assert either_spelling(out, "'cx-err:CXER6801'"), out
}

fn test_a_transfer_that_stalls_meets_the_stall_floor() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		stall_after: 4
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('stall', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"  [\$string [\$ftp:get \$s 'in/orders-1.csv' {bounds: [bounds stall-seconds=1]}]@code]]\n")
	assert either_spelling(out, "'cx-err:CXER6815'"), out
}

fn test_a_cut_transfer_resumes_from_the_partial_it_left() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		cut_after: 6
	}, drop_tree())
	defer {
		done(srv, f)
	}
	addr := 'sha2-256:source-of-orders-1'
	out := run_cx('resume', "[?lib 'cx-stdlib/bytes']\n" + prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"      [= \$one [\$ftp:get \$s 'in/orders-1.csv' {address: '${addr}'}]]\n" +
		'      [= \$part [\$first [?to-sequence [?for [in \$p \$one/partial] [yield \$p]]]]]\n' +
		"      [= \$two [\$ftp:get \$s 'in/orders-1.csv' {address: '${addr}', partial: \$part}]]\n" +
		'  [probe [cut [\$string \$one@code]] [retryable \$one@retryable] [held \$part@bytes]\n' +
		'         [resumed \$two@resumed] [offset \$two@offset] [complete \$two@complete]\n' +
		'         [whole [\$bytes-to-string-utf8 [\$bytes:concat ([\$first \$one/data], [\$first \$two/data])]]]]]\n')
	assert either_spelling(out, "[cut 'cx-err:CXER6800']"), out
	assert out.contains('[retryable true]'), out
	assert out.contains('[held 6]'), out
	assert out.contains('[resumed true]'), out
	assert out.contains('[offset 6]'), out
	assert out.contains('[complete true]'), out
	assert either_spelling(out, "[whole 'id,qty\\n1,2\\n']"), out
}

fn test_a_peer_refusing_rest_is_not_resumable() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		rest: false
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('norest', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"  [\$string [\$ftp:get \$s 'in/orders-1.csv' {address: 'sha2-256:a', partial: [partial bytes=4 address='sha2-256:a']}]@code]]\n")
	assert either_spelling(out, "'cx-err:CXER6816'"), out
}

fn test_the_confinement_the_names_and_the_bounds_hold_live() {
	f := pair()
	mut nodes := drop_tree()
	nodes['/srv/drop/in/nightly'] = cxnet.FtpTestNode{
		kind:   'link'
		target: '/etc'
		mtime:  1789376400
	}
	mut srv := boot(f, cxnet.FtpTestConfig{}, nodes)
	defer {
		done(srv, f)
	}
	out := run_cx('attacks', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		'  [probe [escape [\$string [\$ftp:get \$s \'../../etc/passwd\']@code]]\n' +
		'         [link [\$string [\$ftp:list \$s \'in\']@code]]\n' +
		'         [crlf [\$string [\$ftp:get \$s "in/x\\r\\nDELE /srv/drop/in/orders-1.csv"]@code]]\n' +
		'         [bound [\$string [\$ftp:list \$s \'\' {bounds: [bounds max-entries=2]}]@code]]]]\n')
	assert either_spelling(out, "[escape 'cx-err:CXER6805']"), out
	assert either_spelling(out, "[link 'cx-err:CXER6806']"), out
	assert either_spelling(out, "[crlf 'cx-err:CXER6807']"), out
	assert either_spelling(out, "[bound 'cx-err:CXER6813']"), out
	assert srv.has('/srv/drop/in/orders-1.csv'), 'a CRLF in a path reached the peer as a second command'
	mut bad := drop_tree()
	bad['/srv/drop/in/evil\rname.csv'] = cxnet.FtpTestNode{
		data:  'x'.bytes()
		mtime: 1789376400
	}
	mut srv2 := boot(f, cxnet.FtpTestConfig{}, bad)
	defer {
		cxnet.ftp_test_server_stop(srv2.id)
	}
	out2 := run_cx('evilname', prelude(srv2, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"  [\$string [\$ftp:list \$s 'in']@code]]\n")
	assert either_spelling(out2, "'cx-err:CXER6807'"), out2
}

fn test_the_reply_classes_a_peer_answers() {
	f := pair()
	mut nodes := drop_tree()
	nodes['/srv/drop/archive/old.csv'] = cxnet.FtpTestNode{
		data:  'x'.bytes()
		mtime: 1789376400
	}
	mut srv := boot(f, cxnet.FtpTestConfig{
		busy: ['/srv/drop/in/orders-2.csv']
	}, nodes)
	defer {
		done(srv, f)
	}
	out := run_cx('classes', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		'      [= \$busy [\$ftp:get \$s \'in/orders-2.csv\']]\n' +
		'  [probe [missing [\$string [\$ftp:get \$s \'in/nope.csv\']@code]]\n' +
		'         [gone [\$string [\$ftp:delete \$s \'in/nope.csv\']@code]]\n' +
		'         [notempty [\$string [\$ftp:delete \$s \'archive\']@code]]\n' +
		'         [exists [\$string [\$ftp:mkdir \$s \'archive\']@code]]\n' +
		'         [overwrite [\$string [\$ftp:put \$s \'in/orders-1.csv\' [\$bytes-from-string-utf8 \'z\']]@code]]\n' +
		'         [busy [\$string \$busy@code]] [retry \$busy@retryable]]]\n')
	assert either_spelling(out, "[missing 'cx-err:CXER6808']"), out
	assert either_spelling(out, "[gone 'cx-err:CXER6808']"), out
	assert either_spelling(out, "[notempty 'cx-err:CXER6811']"), out
	assert either_spelling(out, "[exists 'cx-err:CXER6810']"), out
	assert either_spelling(out, "[overwrite 'cx-err:CXER6810']"), out
	assert either_spelling(out, "[busy 'cx-err:CXER6812']"), out
	assert out.contains('[retry true]'), out
	b := srv.file('/srv/drop/in/orders-1.csv') or { panic(out) }
	assert b.bytestr() == 'id,qty\n1,2\n', 'put overwrote implicitly'
}

fn test_open_is_idempotent_per_binding() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('idem', prelude(srv, f, '') + '      [= \$one [\$ftp:open \$b \$o]]\n' +
		'      [= \$two [\$ftp:open \$b \$o]]\n' + '  [probe [same [= \$one@id \$two@id]]]]\n')
	assert out.contains('[same true]'), out
	connects, logins, _ := srv.counts()
	assert connects == 1, 'a second control connection for one binding: ${connects}'
	assert logins == 1
}

// ── session reuse (https://github.com/cx-home/cx-platform-net/issues/30,
// DESIGN-30 S2) ─────────────────────────────────────────────────────────
// The test server under require-reuse is vsftpd's default
// require_ssl_reuse=YES: control and data channels share one session store,
// and a data channel whose TLS handshake did not resume the control
// channel's session is closed and the command answered 522. The client
// keeps the control channel's session and offers it on every data channel.
// Grid: {explicit, implicit} x {read, write, update, list}, 8 cells here
// (io ftps explicit x 4 are io_address_surface_test.v's); the grid lands in
// FTPS_REUSE_GRID_OUT (a passing V test prints nothing).

const reuse_cells = [
	['read',
		"      [= \$g [\$ftp:get \$s 'in/orders-1.csv']]\n" +
			'  [probe [e [\$string \$g@code]] [got [\$bytes-to-string-utf8 [\$first \$g/data]]]]]\n',
		'1,2'],
	['write',
		"      [= \$p [\$ftp:put \$s 'out/new.csv' [\$bytes-from-string-utf8 'a,b\\n1,2\\n']]]\n" +
			'  [probe [e [\$string \$p@code]] [put \$p@bytes]]]\n',
		'[put 8]'],
	['update',
		"      [= \$d [\$ftp:delete \$s 'in/orders-2.csv']]\n" +
			"      [= \$p [\$ftp:put \$s 'in/orders-2.csv' [\$bytes-from-string-utf8 'id,qty\\n3,5\\n']]]\n" +
			"      [= \$g [\$ftp:get \$s 'in/orders-2.csv']]\n" +
			'  [probe [e [\$string \$d@code] [\$string \$p@code] [\$string \$g@code]] [got [\$bytes-to-string-utf8 [\$first \$g/data]]]]]\n',
		'3,5'],
	['list',
		"      [= \$l [\$ftp:list \$s 'in']]\n" +
			'  [probe [e [\$string \$l@code]] [entries [\$count [?to-sequence [?for [in \$e \$l/entry] [yield \$e]]]]]]]\n',
		'[entries 2]'],
]

fn reuse_grid_out(name string, lines []string) {
	out := os.getenv_opt('FTPS_REUSE_GRID_OUT') or {
		os.join_path(os.temp_dir(), 'ftps_reuse_grid.txt')
	}
	os.write_file(out.replace('.txt', '-${name}.txt'), lines.join('\n') + '\n') or {}
}

fn test_ftps_data_channels_resume_the_control_session() {
	f := pair()
	defer {
		os.rmdir_all(f.dir) or {}
	}
	mut lines := []string{}
	mut ok_n := 0
	mut refused := 0
	for tls in ['explicit', 'implicit'] {
		for c in reuse_cells {
			mut srv := boot(f, cxnet.FtpTestConfig{
				tls:           tls
				require_reuse: true
			}, drop_tree())
			out := run_cx('reuse-${tls}-${c[0]}', prelude(srv, f, '') +
				'      [= \$s [\$ftp:open \$b \$o]]\n' + c[1])
			mut ok := out.contains(c[2]) && !out.contains('cx-err:')
			if c[0] == 'write' {
				b := srv.file('/srv/drop/out/new.csv') or { []u8{} }
				ok = ok && b.bytestr() == 'a,b\n1,2\n'
			}
			n := srv.reuse_refusals()
			refused += n
			cxnet.ftp_test_server_stop(srv.id)
			if ok {
				ok_n++
			}
			lines << 'ftp ${tls:-8} ${c[0]:-6} ${if ok { 'ok  ' } else { 'FAIL' }} refused=${n} ${out.replace('\n', ' ')}'
		}
	}
	lines.insert(0,
		'REUSE cx-platform/ftp ${ok_n} of 8 against require-reuse=true (bar 8 of 8); data handshakes refused ${refused}')
	reuse_grid_out('ftp', lines)
	assert ok_n == 8, lines.join('\n')
}

// the refusal case: a server whose control channel issues no session — the
// client has none to offer — answers every protected data channel 522, and
// the client answers CXER6801 naming session reuse
fn test_a_withheld_session_is_cxer6801_naming_session_reuse() {
	f := pair()
	mut srv := boot(f, cxnet.FtpTestConfig{
		require_reuse:   true
		control_session: false
	}, drop_tree())
	defer {
		done(srv, f)
	}
	out := run_cx('reuse-withheld', prelude(srv, f, '') + '      [= \$s [\$ftp:open \$b \$o]]\n' +
		"      [= \$g [\$ftp:get \$s 'in/orders-1.csv']]\n" +
		"  [probe [code [\$string \$g@code]] [reuse [\$str-contains [\$string \$g@message] 'session reuse']]]]\n")
	ok := either_spelling(out, "[code 'cx-err:CXER6801']") && out.contains('[reuse true]')
	reuse_grid_out('refusal', [
		'REFUSAL ${if ok { 1 } else { 0 }} of 1 (bar 1 of 1) refused=${srv.reuse_refusals()} ${out.replace('\n',
			' ')}',
	])
	assert ok, out
	assert srv.reuse_refusals() >= 1, out
}
