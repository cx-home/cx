module store

import code { caps_set_all, is_err_value, render_canonical }
import crypto.pbkdf2
import crypto.rand
import crypto.sha256
import encoding.base64
import encoding.hex
import cx
import json
import net
import net.mbedtls
import net.http
import os
import testenv
import time

// store_pgwire_test.v — cx-private#1844: the Postgres wire listener over
// store.md §6.6. A real protocol-3.0 client (written here, the bytes psql
// sends) talks to a live daemon; the ORACLE is [$store:sql] over the same
// documents opened locally — the listener's rows must be the translation's
// rows, cell for cell, with absence as the NULL cell.

const pgt_docs = ['[orders id=1 region=east total=10.5 cust=7]', '[orders id=2 region=west total=5 cust=8]',
	'[orders id=3 region=east total=30 cust=7]', '[orders id=4 region=east total=20]']

struct PgtResult {
mut:
	cols  []string
	oids  []int
	rows  [][]string // '\x00NULL' for a NULL cell
	tag   string
	error string
	code  string
}

fn pgt_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	a := l.addr() or { panic('addr') }
	port := a.port() or { panic('port') }
	l.close() or {}
	return int(port)
}

fn pgt_boot(tag string) (int, &os.Process, string, cx.Node) {
	return pgt_boot_tls(tag, '', '')
}

fn pgt_boot_tls(tag string, cert string, key string) (int, &os.Process, string, cx.Node) {
	caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-pgt-${tag}-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	// seed the mount locally (then close it: the daemon takes the writable
	// open), and keep an ORACLE store holding the same documents in the same
	// order
	seed := store_open_impl('file://${tmp}/store', '', '', false, true, map[string]string{})
	assert !is_err_value(seed), 'open: ${render_canonical(seed)}'
	local := store_open_impl('mem://pgt-oracle-${tag}', '', '', false, true, map[string]string{})
	for d in pgt_docs {
		for h in [seed, local] {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or {
				panic('put')
			}
			assert !is_err_value(r), 'put: ${render_canonical(r)}'
		}
	}
	store_stdlib_builtin_inner('store-close', [seed]) or { panic('close') }
	port := pgt_free_port()
	pgport := pgt_free_port()
	tls := if cert != '' { '[tls cert="${cert}" key="${key}"]' } else { '' }
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${port}"] ${tls}
  [stores [store name="main" url="file://${tmp}/store"]]
  [pgwire enabled=true addr="127.0.0.1:${pgport}" auth=AUTH [user name=alice password-env=CX_PGT_PW]]]'.replace('AUTH',
		if tag.starts_with('scram') { 'scram-sha-256' } else { 'password' })
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg') }
	os.setenv('CX_PGT_PW', 's3cret', true)
	return port, pgt_spawn(cfg_path, tmp, port, cert != ''), tmp, local
}

fn pgt_spawn(cfg_path string, tmp string, port int, tls bool) &os.Process {
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${testenv.cx_bin()}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-eval --allow-net=127.0.0.1 --allow-env >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		r0 := http.fetch(http.FetchConfig{
			url:      '${if tls { 'https' } else { 'http' }}://127.0.0.1:${port}/cx-store/v1/ready'
			validate: false
		}) or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			return proc
		}
	}
	proc.signal_kill()
	panic('daemon never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }}')
}

fn pgt_be32(n int) []u8 {
	return [u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
}

// PgtConn is the client's socket — plain TCP, or TLS after an SSLRequest.
struct PgtConn {
mut:
	tcp &net.TcpConn       = unsafe { nil }
	ssl &mbedtls.SSLConn = unsafe { nil }
}

fn (mut c PgtConn) read(mut buf []u8) !int {
	if c.ssl != unsafe { nil } {
		return c.ssl.read(mut buf)
	}
	return c.tcp.read(mut buf)
}

fn (mut c PgtConn) write(b []u8) !int {
	if c.ssl != unsafe { nil } {
		return c.ssl.write(b)
	}
	return c.tcp.write(b)
}

fn (mut c PgtConn) close() ! {
	if c.ssl != unsafe { nil } {
		c.ssl.shutdown()!
	}
	c.tcp.close()!
}

fn pgt_read_exact(mut c PgtConn, n int) []u8 {
	mut out := []u8{}
	for out.len < n {
		mut buf := []u8{len: n - out.len}
		k := c.read(mut buf) or { panic('read: ${err}') }
		if k <= 0 {
			panic('eof')
		}
		out << buf[..k]
	}
	return out
}

fn pgt_msg(mut c PgtConn) (u8, []u8) {
	h := pgt_read_exact(mut c, 5)
	n := int(u32(h[1]) << 24 | u32(h[2]) << 16 | u32(h[3]) << 8 | u32(h[4])) - 4
	return h[0], pgt_read_exact(mut c, n)
}

// pgt_connect runs startup + cleartext auth; answers the conn, or the
// ErrorResponse's message when the server refuses.
fn pgt_connect(pgport int, user string, pw string, db string) (&PgtConn, string) {
	return pgt_connect_opts(pgport, user, pw, db, false)
}

fn pgt_connect_opts(pgport int, user string, pw string, db string, want_tls bool) (&PgtConn, string) {
	mut tcp := net.dial_tcp('127.0.0.1:${pgport}') or { panic('dial: ${err}') }
	tcp.set_read_timeout(10 * time.second)
	mut c := &PgtConn{
		tcp: tcp
	}
	if want_tls {
		mut req := pgt_be32(8)
		req << pgt_be32(80877103)
		c.write(req) or { panic('write') }
		ans := pgt_read_exact(mut c, 1)
		assert ans[0] == `S`, 'the server accepts SSL'
		mut ssl := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{ validate: false }) or {
			panic('ssl: ${err}')
		}
		ssl.connect(mut tcp, 'localhost') or { panic('tls handshake: ${err}') }
		c.ssl = ssl
	}
	mut body := pgt_be32(196608)
	for kv in [['user', user], ['database', db]] {
		body << kv[0].bytes()
		body << 0
		body << kv[1].bytes()
		body << 0
	}
	body << 0
	mut start := pgt_be32(body.len + 4)
	start << body
	c.write(start) or { panic('write') }
	t, b := pgt_msg(mut c)
	if t == `E` {
		return c, pgt_field(b, `M`)
	}
	assert t == `R`, 'an authentication request'
	if b[3] == 3 {
		mut pm := [u8(`p`)]
		pm << pgt_be32(pw.len + 5)
		pm << pw.bytes()
		pm << 0
		c.write(pm) or { panic('write') }
	} else {
		assert b[3] == 10 && b[4..].bytestr().starts_with('SCRAM-SHA-256'), 'SASL SCRAM-SHA-256 offered'
		if failed := pgt_scram(mut c, pw) {
			return c, failed
		}
	}
	for {
		t2, b2 := pgt_msg(mut c)
		if t2 == `E` {
			return c, pgt_field(b2, `M`)
		}
		if t2 == `Z` {
			return c, ''
		}
	}
	return c, ''
}

fn pgt_field(b []u8, f u8) string {
	mut i := 0
	for i < b.len && b[i] != 0 {
		typ := b[i]
		i++
		mut j := i
		for j < b.len && b[j] != 0 {
			j++
		}
		if typ == f {
			return b[i..j].bytestr()
		}
		i = j + 1
	}
	return ''
}

fn pgt_query(mut c PgtConn, q string) PgtResult {
	mut m := [u8(`Q`)]
	m << pgt_be32(q.len + 5)
	m << q.bytes()
	m << 0
	c.write(m) or { panic('write') }
	mut r := PgtResult{}
	for {
		t, b := pgt_msg(mut c)
		match t {
			`T` {
				n := int(b[0]) << 8 | int(b[1])
				mut i := 2
				for _ in 0 .. n {
					mut j := i
					for b[j] != 0 {
						j++
					}
					r.cols << b[i..j].bytestr()
					i = j + 1 + 4 + 2
					r.oids << int(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3]))
					i += 4 + 2 + 4 + 2
				}
			}
			`D` {
				n := int(b[0]) << 8 | int(b[1])
				mut i := 2
				mut row := []string{}
				for _ in 0 .. n {
					l := int(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3]))
					i += 4
					if l == -1 {
						row << '\x00NULL'
						continue
					}
					row << b[i..i + l].bytestr()
					i += l
				}
				r.rows << row
			}
			`C` {
				r.tag = b.bytestr().trim_right('\x00')
			}
			`E` {
				r.error = pgt_field(b, `M`)
				r.code = pgt_field(b, `D`)
			}
			`Z` {
				return r
			}
			else {}
		}
	}
	return r
}

// The ORACLE is [$store:sql] over the same documents: store.cxd
// store-sql-002/003/005 pin its answers for these queries (the corpus runs
// it on the platform cx; this test binary carries no platform prelude), so
// the wire's cells are checked against those rows, absence as NULL.
const pgt_cases = {
	"SELECT id, total, cust FROM orders WHERE region = 'east' ORDER BY id":                                  [
		['1', '10.5', '7'],
		['3', '30', '7'],
		['4', '20', '\x00NULL'],
	]
	'select region, count(*) as n, sum(total) as revenue from orders group by region order by revenue desc': [
		['east', '3', '60.5'],
		['west', '1', '5'],
	]
	'SELECT id, rank() OVER (PARTITION BY region ORDER BY total DESC) AS rk FROM orders ORDER BY id':        [
		['1', '3'],
		['2', '1'],
		['3', '1'],
		['4', '2'],
	]
}

fn test_pgwire_simple_query_equals_store_sql() {
	_, mut proc, tmp, _ := pgt_boot('q')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', 'auth: ${refused}'
	for q, want in pgt_cases {
		r := pgt_query(mut c, q)
		assert r.error == '', '${q}: ${r.error}'
		assert r.rows == want, 'wire ≡ store:sql for `${q}`:\n  wire   ${r.rows}\n  oracle ${want}'
		assert r.tag == 'SELECT ${want.len}', 'tag ${r.tag}'
	}
	// absence is the NULL cell, and the column types are the values' kinds
	r := pgt_query(mut c, 'SELECT id, cust, total FROM orders WHERE id = 4')
	assert r.rows == [['4', '\x00NULL', '20']], 'null cell: ${r.rows}'
	assert r.oids == [20, 25, 20], 'oids: ${r.oids}'
	r2 := pgt_query(mut c, 'SELECT id, total FROM orders ORDER BY id')
	assert r2.oids == [20, 1700], 'numeric: ${r2.oids}'
	// a refusal is an ErrorResponse carrying the cx-err code, and the
	// session stays usable
	r3 := pgt_query(mut c, 'SELECT DISTINCT region FROM orders')
	assert r3.error.contains('DISTINCT') && r3.code == 'cx-err:CXER5012', 'refusal: ${r3.error} ${r3.code}'
	r4 := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
	assert r4.rows == [['4']], 'after a refusal: ${r4.rows}'
	// an empty query
	r5 := pgt_query(mut c, ' ; ')
	assert r5.error == '' && r5.rows.len == 0
	c.write([u8(`X`), 0, 0, 0, 4]) or {}
	c.close() or {}
}

fn test_pgwire_refuses_wrong_password_and_unknown_database() {
	_, mut proc, tmp, _ := pgt_boot('a')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	_, r1 := pgt_connect(pgport, 'alice', 'wrong', 'main')
	assert r1.contains('password authentication failed'), r1
	_, r2 := pgt_connect(pgport, 'mallory', 's3cret', 'main')
	assert r2.contains('password authentication failed'), 'an unknown user answers as a wrong password: ${r2}'
	_, r3 := pgt_connect(pgport, 'alice', 's3cret', 'nope')
	assert r3.contains('does not exist'), r3
}

fn test_pgwire_config_refusals() {
	for cfg, want in {
		'[pgwire enabled=true addr="127.0.0.1:5433" auth=md5 [user name=a password-env=X]]': 'scram-sha-256 or password'
		'[pgwire enabled=true addr="127.0.0.1:5433"]':                             'at least one'
		'[pgwire enabled=true addr="127.0.0.1:5433" [user name=a password=x]]':    'unknown attribute'
	} {
		el := (cx.parse(cfg) or { panic('parse') }).elements[0].element()
		svc_parse_pgwire(el) or {
			assert err.msg().contains(want), '${cfg}: ${err.msg()}'
			continue
		}
		assert false, '${cfg} must refuse'
	}
}

// pgt_daemon_pgport reads the pgwire port back from the config the boot wrote.
fn pgt_daemon_pgport(tmp string) int {
	cfg := os.read_file(os.join_path(tmp, 'svc.cx')) or { panic('cfg') }
	addr := cfg.all_after('[pgwire enabled=true addr="').all_before('"')
	return addr.all_after_last(':').int()
}

// ── the extended query protocol (#1844 piece two) ────────────────────────────

fn pgt_send(mut c PgtConn, typ u8, body []u8) {
	mut m := [typ]
	m << pgt_be32(body.len + 4)
	m << body
	c.write(m) or { panic('write') }
}

fn pgt_cs(s string) []u8 {
	mut b := s.bytes()
	b << 0
	return b
}

fn pgt_be16(n int) []u8 {
	return [u8(n >> 8), u8(n)]
}

fn pgt_parse(mut c PgtConn, name string, q string, types []int) {
	mut b := pgt_cs(name)
	b << pgt_cs(q)
	b << pgt_be16(types.len)
	for t in types {
		b << pgt_be32(t)
	}
	pgt_send(mut c, `P`, b)
}

fn pgt_bind(mut c PgtConn, portal string, stmt string, params []string) {
	mut b := pgt_cs(portal)
	b << pgt_cs(stmt)
	b << pgt_be16(0) // all params text
	b << pgt_be16(params.len)
	for p in params {
		b << pgt_be32(p.len)
		b << p.bytes()
	}
	b << pgt_be16(0) // all results text
	pgt_send(mut c, `B`, b)
}

fn pgt_execute(mut c PgtConn, portal string, max int) {
	mut b := pgt_cs(portal)
	b << pgt_be32(max)
	pgt_send(mut c, `E`, b)
}

// pgt_collect reads every backend message up to ReadyForQuery, as type
// letters plus the data rows and the first error.
fn pgt_collect(mut c PgtConn) (string, [][]string, string) {
	mut kinds := ''
	mut rows := [][]string{}
	mut errm := ''
	for {
		t, b := pgt_msg(mut c)
		kinds += t.ascii_str()
		if t == `D` {
			n := int(b[0]) << 8 | int(b[1])
			mut i := 2
			mut row := []string{}
			for _ in 0 .. n {
				l := int(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3]))
				i += 4
				if l == -1 {
					row << '\x00NULL'
					continue
				}
				row << b[i..i + l].bytestr()
				i += l
			}
			rows << row
		}
		if t == `E` && errm == '' {
			errm = pgt_field(b, `M`)
		}
		if t == `Z` {
			return kinds, rows, errm
		}
	}
	return kinds, rows, errm
}

fn test_pgwire_extended_protocol() {
	_, mut proc, tmp, _ := pgt_boot('x')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	q := 'SELECT id, total FROM orders WHERE region = $1 AND total > $2 ORDER BY id'
	{
		// the driver flow: Parse, Bind, Describe portal, Execute, Sync
		pgt_parse(mut c, '', q, [25, 0])
		pgt_bind(mut c, '', '', ['east', '15'])
		pgt_send(mut c, `D`, [u8(`P`), 0])
		pgt_execute(mut c, '', 0)
		pgt_send(mut c, `S`, []u8{})
		kinds, rows, errm := pgt_collect(mut c)
		assert errm == '', errm
		assert kinds == '12TDDCZ', 'message flow: ${kinds}'
		assert rows == [['3', '30'], ['4', '20']], 'bound rows: ${rows}'
	}
	{
		// a named statement described, then a portal run in two Executes
		pgt_parse(mut c, 's1', q, []int{})
		pgt_send(mut c, `D`, [u8(`S`), `s`, `1`, 0])
		pgt_bind(mut c, 'p1', 's1', ['east', '0'])
		pgt_execute(mut c, 'p1', 2)
		pgt_execute(mut c, 'p1', 0)
		pgt_send(mut c, `S`, []u8{})
		kinds, rows, errm := pgt_collect(mut c)
		assert errm == '', errm
		assert kinds == '1tT2DDsDCZ', 'suspended portal flow: ${kinds}'
		assert rows == [['1', '10.5'], ['3', '30'], ['4', '20']], 'all rows across Executes: ${rows}'
	}
	{
		// a refusal discards every message until Sync, then the session works
		pgt_parse(mut c, '', 'SELECT DISTINCT region FROM orders', []int{})
		pgt_bind(mut c, '', '', []string{})
		pgt_execute(mut c, '', 0)
		pgt_send(mut c, `S`, []u8{})
		kinds, _, errm := pgt_collect(mut c)
		assert errm.contains('DISTINCT') && kinds == '12EZ', '${kinds} ${errm}'
		r := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
		assert r.rows == [['4']]
	}
	c.close() or {}
}

// ── presented authority (#1844 piece three) ──────────────────────────────────
// Under [xsp [grants …]] a pg session acts as its user's principal and every
// translated query's slices are `read` decisions of the ONE decision function
// the XSP profile uses — a grant's over= slice reaches exactly its documents.

fn test_pgwire_queries_are_decided_by_the_pep() {
	alice := 'did:key:z6MkpgAliceTestPrincipal0000000000000000000000'
	cfg := XspConfig{
		identity_did: 'did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT'
		grants:       [XspGrant{
			did:  alice
			caps: ['read']
			over: '//orders'
		}]
	}
	for principal, want in {
		alice:          [true, false]
		'floor:guest':  [false, false]
	} {
		mut s := PgSession{
			pep:   &SxConn{
				principal: principal
				mount:     'main'
			}
			ctx:   ServeContext{
				xsp_cfg: cfg
			}
			mount: 'main'
		}
		sx_seat_config_roots(mut s.pep, cfg)
		for i, q in ['SELECT id FROM orders', 'SELECT name FROM customers'] {
			src := store_sql_translate(q) or { panic(err.msg()) }
			denial := pg_authorize(mut s, src)
			permitted := denial == none
			assert permitted == want[i], '${principal} on `${q}`: permitted=${permitted}'
		}
	}
	// a join reaches both tables: a grant over one denies it
	mut s := PgSession{
		pep:   &SxConn{
			principal: alice
			mount:     'main'
		}
		ctx:   ServeContext{
			xsp_cfg: cfg
		}
		mount: 'main'
	}
	sx_seat_config_roots(mut s.pep, cfg)
	src := store_sql_translate('SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.cust') or {
		panic(err.msg())
	}
	assert pg_authorize(mut s, src) != none, 'a join over an ungranted table is denied'
}

fn test_pgwire_under_grants_needs_a_principal() {
	base := '[cxstore-service [bind addr="127.0.0.1:7001"] [stores [store name="main" url="mem://"]]
  [xsp enabled=true addr="127.0.0.1:7002" [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_PGT_SEED"]
    [grants [grant did="did:key:z6MkpgAliceTestPrincipal0000000000000000000000" caps="read"]]]
  [pgwire enabled=true addr="127.0.0.1:7003" [user name=alice password-env=CX_PGT_PW USER_EXTRA]]]'
	os.setenv('CX_PGT_SEED', '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
		true)
	parse_service_config(base.replace('USER_EXTRA', '')) or {
		assert err.msg().contains('needs principal='), err.msg()
		parse_service_config(base.replace('USER_EXTRA', 'principal="did:key:z6MkpgAliceTestPrincipal0000000000000000000000"')) or {
			assert false, 'with a principal the config reads: ${err.msg()}'
		}
		return
	}
	assert false, 'a pg user without a principal beside grants must refuse'
}

// pgt_scram is the client half of SCRAM-SHA-256 (what libpq does): it proves
// the password without sending it and checks the server's signature.
fn pgt_scram(mut c PgtConn, pw string) ?string {
	return pgt_scram_gs2(mut c, pw, 'n,,', 'biws')
}

// pgt_scram_gs2 is the client side of SCRAM with a chosen gs2 header (RFC 5802 §7:
// 'n,,' no binding support, 'y,,' supported but not offered, 'p=NAME,,' demanded) and a
// chosen client-final channel-binding attribute `c=` (base64 of the header: biws for
// 'n,,', eSws for 'y,,') — none when the login succeeds, else the ErrorResponse message
fn pgt_scram_gs2(mut c PgtConn, pw string, gs2 string, cbind string) ?string {
	return pgt_scram_mech(mut c, pw, 'SCRAM-SHA-256', gs2, cbind)
}

// pgt_scram_mech: pgt_scram_gs2 with the mechanism named in SASLInitialResponse chosen
// (SCRAM-SHA-256-PLUS, cx-platform-store#105)
fn pgt_scram_mech(mut c PgtConn, pw string, mech string, gs2 string, cbind string) ?string {
	cnonce := base64.encode(rand.bytes(18) or { panic('rand') })
	client_first_bare := 'n=,r=${cnonce}'
	client_first := '${gs2}${client_first_bare}'
	mut b := mech.bytes()
	b << 0
	b << pgt_be32(client_first.len)
	b << client_first.bytes()
	pgt_send(mut c, `p`, b)
	t, cont := pgt_msg(mut c)
	if t == `E` {
		return pgt_field(cont, `M`)
	}
	assert t == `R` && cont[3] == 11, 'SASLContinue'
	server_first := cont[4..].bytestr()
	sa := pg_scram_attrs(server_first)
	salt := base64.decode(sa['s'] or { '' })
	iters := (sa['i'] or { '0' }).int()
	nonce := sa['r'] or { '' }
	assert nonce.starts_with(cnonce), 'the server nonce extends ours'
	salted := pbkdf2.key(pw.bytes(), salt, iters, 32, sha256.new()) or { panic('pbkdf2') }
	client_key := pg_hmac(salted, 'Client Key'.bytes())
	stored_key := sha256.sum(client_key)
	without_proof := 'c=${cbind},r=${nonce}'
	auth_msg := '${client_first_bare},${server_first},${without_proof}'
	client_sig := pg_hmac(stored_key, auth_msg.bytes())
	mut proof := []u8{len: 32}
	for i in 0 .. 32 {
		proof[i] = client_key[i] ^ client_sig[i]
	}
	pgt_send(mut c, `p`, '${without_proof},p=${base64.encode(proof)}'.bytes())
	t2, fin := pgt_msg(mut c)
	if t2 == `E` {
		return pgt_field(fin, `M`)
	}
	assert t2 == `R` && fin[3] == 12, 'SASLFinal'
	server_key := pg_hmac(salted, 'Server Key'.bytes())
	want := 'v=${base64.encode(pg_hmac(server_key, auth_msg.bytes()))}'
	assert fin[4..].bytestr() == want, 'the server proves it holds the password'
	return none
}

fn test_pgwire_scram_sha_256() {
	_, mut proc, tmp, _ := pgt_boot('scram')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', 'scram: ${refused}'
	r := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
	assert r.rows == [['4']], 'a query after SCRAM: ${r.rows}'
	c.close() or {}
	_, bad := pgt_connect(pgport, 'alice', 'wrong', 'main')
	assert bad.contains('password authentication failed'), 'a wrong password fails SCRAM: ${bad}'
	_, ghost := pgt_connect(pgport, 'nobody', 's3cret', 'main')
	assert ghost.contains('password authentication failed'), 'an unknown user fails alike: ${ghost}'
}

// pgt_login_gs2: startup, then SCRAM with the chosen gs2 header and `c=` — '' when the
// session reaches ReadyForQuery, else the server's message
fn pgt_login_gs2(pgport int, pw string, gs2 string, cbind string) (&PgtConn, string) {
	c, refused, offered := pgt_login_x(pgport, false, pw, 'SCRAM-SHA-256', gs2, cbind)
	if offered != '' {
		assert offered == 'SCRAM-SHA-256\x00\x00', 'SCRAM-SHA-256 alone is offered (no -PLUS): ${offered}'
	}
	return c, refused
}

// pgt_login_x: startup (over TLS after an SSLRequest when `tls`), then SCRAM naming
// `mech` with the chosen gs2 header and `c=` — (conn, '' or the server's message, the
// mechanism list AuthenticationSASL offered)
fn pgt_login_x(pgport int, tls bool, pw string, mech string, gs2 string, cbind string) (&PgtConn, string, string) {
	mut tcp := net.dial_tcp('127.0.0.1:${pgport}') or { panic('dial: ${err}') }
	tcp.set_read_timeout(10 * time.second)
	mut c := &PgtConn{
		tcp: tcp
	}
	if tls {
		mut req := pgt_be32(8)
		req << pgt_be32(80877103)
		c.write(req) or { panic('write') }
		ans := pgt_read_exact(mut c, 1)
		assert ans[0] == `S`, 'the server accepts SSL'
		mut ssl := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{ validate: false }) or {
			panic('ssl: ${err}')
		}
		ssl.connect(mut tcp, 'localhost') or { panic('tls handshake: ${err}') }
		c.ssl = ssl
	}
	mut body := pgt_be32(196608)
	for kv in [['user', 'alice'], ['database', 'main']] {
		body << kv[0].bytes()
		body << 0
		body << kv[1].bytes()
		body << 0
	}
	body << 0
	mut start := pgt_be32(body.len + 4)
	start << body
	c.write(start) or { panic('write') }
	t, b := pgt_msg(mut c)
	if t == `E` {
		return c, pgt_field(b, `M`), ''
	}
	assert t == `R` && b[3] == 10, 'SASL offered'
	offered := b[4..].bytestr()
	if failed := pgt_scram_mech(mut c, pw, mech, gs2, cbind) {
		return c, failed, offered
	}
	for {
		t2, b2 := pgt_msg(mut c)
		if t2 == `E` {
			return c, pgt_field(b2, `M`), offered
		}
		if t2 == `Z` {
			return c, '', offered
		}
	}
	return c, '', offered
}

// cx-platform-store#104 piece D: the gs2 header. A client that supports channel binding
// (libpq's channel_binding=prefer, pgjdbc) sends 'y,,' when the server offers no
// SCRAM-SHA-256-PLUS: the server goes on as for 'n,,' — and checks the client-final c= is
// base64 of the header it received. When -PLUS is offered (a later piece), 'y' becomes a
// downgrade signal and must be refused: this test asserts -PLUS is NOT offered, so that
// change has to revisit the 'y,,' case here.
fn test_pgwire_scram_gs2_header() {
	_, mut proc, tmp, _ := pgt_boot('scram-gs2')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	// 'y,,' + c=eSws logs in (red before the piece: refused straight after client-first)
	mut cy, ry := pgt_login_gs2(pgport, 's3cret', 'y,,', 'eSws')
	assert ry == '', "'y,,' + c=eSws: ${ry}"
	r := pgt_query(mut cy, 'SELECT count(*) AS n FROM orders')
	assert r.rows == [['4']], "a query after a 'y,,' login: ${r.rows}"
	cy.close() or {}
	// 'n,,' + c=biws logs in, as before
	mut cn, rn := pgt_login_gs2(pgport, 's3cret', 'n,,', 'biws')
	assert rn == '', "'n,,' + c=biws: ${rn}"
	cn.close() or {}
	// c= must be base64 of the header received
	_, ryb := pgt_login_gs2(pgport, 's3cret', 'y,,', 'biws')
	assert ryb.contains('password authentication failed'), "'y,,' + c=biws: ${ryb}"
	_, rne := pgt_login_gs2(pgport, 's3cret', 'n,,', 'eSws')
	assert rne.contains('password authentication failed'), "'n,,' + c=eSws: ${rne}"
	// binding demanded: refused, saying binding is not offered
	_, rp := pgt_login_gs2(pgport, 's3cret', 'p=tls-server-end-point,,', base64.encode('p=tls-server-end-point,,'.bytes()))
	assert rp.contains('channel binding') && rp.contains('not offered'), "'p=…': ${rp}"
	// an authzid keeps today's refusal
	_, ra := pgt_login_gs2(pgport, 's3cret', 'n,a=alice,', base64.encode('n,a=alice,'.bytes()))
	assert ra.contains('password authentication failed'), 'an authzid: ${ra}'
	// a wrong password fails under each header
	for h in [['n,,', 'biws'], ['y,,', 'eSws']] {
		_, rw := pgt_login_gs2(pgport, 'wrong', h[0], h[1])
		assert rw.contains('password authentication failed'), "a wrong password under '${h[0]}': ${rw}"
	}
}

// pgt_cbind_b64: base64 of gs2 header ‖ the tls-server-end-point binding of `cert`,
// the binding computed by OpenSSL (DER of the certificate, hashed by `alg`): an oracle
// outside the listener's code
fn pgt_cbind_b64(gs2 string, cert string, alg string) string {
	r := os.execute('openssl x509 -in "${cert}" -outform DER | openssl dgst -${alg} -binary | od -An -tx1 | tr -d " \\n"')
	assert r.exit_code == 0, 'openssl: ${r.output}'
	mut b := gs2.bytes()
	b << hex.decode(r.output.trim_space()) or { panic('hex: ${r.output}') }
	return base64.encode(b)
}

// cx-platform-store#105 piece E: SCRAM-SHA-256-PLUS (tls-server-end-point) on a TLS session.
// Red before the piece: the TLS session offers SCRAM-SHA-256 alone.
fn test_pgwire_scram_plus_binds_the_tls_session() {
	tmpc := os.join_path(os.temp_dir(), 'cx-pgt-plus-${os.getpid()}')
	os.mkdir_all(tmpc) or {}
	defer {
		os.rmdir_all(tmpc) or {}
	}
	for alg in ['sha256', 'sha384'] {
		gen := os.execute('openssl req -x509 -newkey rsa:2048 -${alg} -nodes -keyout "${tmpc}/key-${alg}.pem" -out "${tmpc}/cert-${alg}.pem" -days 1 -subj "/CN=localhost" 2>&1')
		assert gen.exit_code == 0, 'openssl mints a test certificate: ${gen.output}'
	}
	for alg in ['sha256', 'sha384'] {
		cert := '${tmpc}/cert-${alg}.pem'
		_, mut proc, tmp, _ := pgt_boot_tls('scram-plus-${alg}', cert, '${tmpc}/key-${alg}.pem')
		pgport := pgt_daemon_pgport(tmp)
		pgt_scram_plus_cases(pgport, cert, alg)
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
}

fn pgt_scram_plus_cases(pgport int, cert string, alg string) {
	plus := 'SCRAM-SHA-256-PLUS'
	ep := 'p=tls-server-end-point,,'
	// the right binding logs in, and the session answers
	mut c, r, offered := pgt_login_x(pgport, true, 's3cret', plus, ep, pgt_cbind_b64(ep, cert, alg))
	assert offered == 'SCRAM-SHA-256-PLUS\x00SCRAM-SHA-256\x00\x00', '${alg}: a TLS session offers -PLUS first: ${offered}'
	assert r == '', '${alg}: -PLUS with the right binding: ${r}'
	q := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
	assert q.rows == [['4']], '${alg}: a query on a bound session: ${q.rows}'
	c.close() or {}
	// the wrong binding data fails as a wrong proof does; so does a wrong password
	junk := 'x'.repeat(48)
	_, rw, _ := pgt_login_x(pgport, true, 's3cret', plus, ep, base64.encode('${ep}${junk}'.bytes()))
	assert rw.contains('password authentication failed'), '${alg}: wrong binding data: ${rw}'
	_, rpw, _ := pgt_login_x(pgport, true, 'wrong', plus, ep, pgt_cbind_b64(ep, cert, alg))
	assert rpw.contains('password authentication failed'), '${alg}: wrong password under -PLUS: ${rpw}'
	// another binding type is refused
	tu := 'p=tls-unique,,'
	_, rt, _ := pgt_login_x(pgport, true, 's3cret', plus, tu, base64.encode(tu.bytes()))
	assert rt.contains('not supported'), '${alg}: p=tls-unique: ${rt}'
	// the mechanism must agree with the flag
	_, rn, _ := pgt_login_x(pgport, true, 's3cret', plus, 'n,,', 'biws')
	assert rn.contains('negotiation error'), '${alg}: -PLUS with n,,: ${rn}'
	_, rpl, _ := pgt_login_x(pgport, true, 's3cret', 'SCRAM-SHA-256', ep, pgt_cbind_b64(ep, cert, alg))
	assert rpl.contains('negotiation error'), '${alg}: SCRAM-SHA-256 with p=: ${rpl}'
	// 'y,,' with -PLUS offered is a downgrade: refused on TLS (RFC 5802 §6)
	_, ry, _ := pgt_login_x(pgport, true, 's3cret', 'SCRAM-SHA-256', 'y,,', 'eSws')
	assert ry.contains('thinks the server does not'), '${alg}: y,, on TLS with -PLUS offered: ${ry}'
	// 'n,,' logs in on TLS; off TLS no -PLUS is offered: 'y,,' and 'n,,' log in, 'p=' refused
	mut cn, rnn, _ := pgt_login_x(pgport, true, 's3cret', 'SCRAM-SHA-256', 'n,,', 'biws')
	assert rnn == '', '${alg}: n,, on TLS: ${rnn}'
	cn.close() or {}
	mut cy, ryo, offo := pgt_login_x(pgport, false, 's3cret', 'SCRAM-SHA-256', 'y,,', 'eSws')
	assert offo == 'SCRAM-SHA-256\x00\x00' && ryo == '', '${alg}: y,, off TLS: ${offo} ${ryo}'
	cy.close() or {}
	mut co, rno, _ := pgt_login_x(pgport, false, 's3cret', 'SCRAM-SHA-256', 'n,,', 'biws')
	assert rno == '', '${alg}: n,, off TLS: ${rno}'
	co.close() or {}
	_, rpo, _ := pgt_login_x(pgport, false, 's3cret', plus, ep, base64.encode(ep.bytes()))
	assert rpo.contains('password authentication failed') || rpo.contains('not offered'), '${alg}: p= off TLS: ${rpo}'
	_, rpo2, _ := pgt_login_x(pgport, false, 's3cret', 'SCRAM-SHA-256', ep, base64.encode(ep.bytes()))
	assert rpo2.contains('not offered'), '${alg}: p= off TLS: ${rpo2}'
}

struct PgtTimed {
	rows  [][]string
	err   string
	start i64
	end   i64
}

fn pgt_bg_query(c &PgtConn, q string) PgtTimed {
	mut cc := unsafe { c }
	start := i64(time.sys_mono_now())
	r := pgt_query(mut cc, q)
	return PgtTimed{
		rows:  r.rows
		err:   r.error
		start: start
		end:   i64(time.sys_mono_now())
	}
}

// cx-platform-store#103 piece C through the listener, on DBeaver's path: session 2's
// count(*) by Parse / Bind / Execute answers while session 1's column-path join (simple
// query) still runs on the same col-cached mount — red before the piece (the read held
// the op lock for its whole run)
fn test_pgwire_a_short_extended_read_answers_while_a_join_runs() {
	caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-pgt-bindrun-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	seed := store_open_impl('file://${tmp}/store', '', '', false, true, map[string]string{})
	assert !is_err_value(seed), 'open: ${render_canonical(seed)}'
	n := 2000
	ks := [300, 100, 30, 10, 3, 1]
	for i in 0 .. n {
		mut gs := ''
		for k in ks {
			gs += ' g${k}=${i % k}'
		}
		for d in ['[customers id=${i}${gs}]', '[orders id=${i} total=${(i * 37) % 900}${gs}]'] {
			r := store_stdlib_builtin_inner('store-put-doc-text', [seed, store_str(d)]) or {
				panic('put')
			}
			assert !is_err_value(r), 'put: ${render_canonical(r)}'
		}
	}
	store_stdlib_builtin_inner('store-close', [seed]) or { panic('close') }
	port := pgt_free_port()
	pgport := pgt_free_port()
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, '[cxstore-service
  [bind addr="127.0.0.1:${port}"]
  [stores [store name="main" url="file://${tmp}/store" col-cache=400000000]]
  [pgwire enabled=true addr="127.0.0.1:${pgport}" auth=password [user name=alice password-env=CX_PGT_PW]]]') or {
		panic('cfg')
	}
	os.setenv('CX_PGT_PW', 's3cret', true)
	mut proc := pgt_spawn(cfg_path, tmp, port, false)
	defer {
		proc.signal_kill()
	}
	mut c1, r1 := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert r1 == '', r1
	mut c2, r2 := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert r2 == '', r2
	// the first statement visits the documents and fills the col-cache
	w := pgt_query(mut c2, 'SELECT count(*) AS n FROM customers')
	assert w.rows == [['${n}']], 'warm: ${w.rows} ${w.error}'
	mut q := ''
	mut alone := i64(0)
	for k in ks {
		q = 'SELECT count(*) AS n, sum(o.total) AS t FROM orders o JOIN customers c ON c.g${k} = o.g${k}'
		a := pgt_bg_query(c1, q)
		assert a.err == '', '${q}: ${a.err}'
		alone = a.end - a.start
		if alone > 1_500_000_000 {
			break
		}
	}
	assert alone > 1_500_000_000, 'no join ran over 1.5 s alone (${alone / 1_000_000} ms): the test cannot tell'
	t1 := spawn pgt_bg_query(c1, q)
	time.sleep(200 * time.millisecond)
	s2 := i64(time.sys_mono_now())
	pgt_parse(mut c2, '', 'SELECT count(*) AS n FROM customers', []int{})
	pgt_bind(mut c2, '', '', []string{})
	pgt_execute(mut c2, '', 0)
	pgt_send(mut c2, `S`, []u8{})
	kinds, rows, errm := pgt_collect(mut c2)
	e2 := i64(time.sys_mono_now())
	a1 := t1.wait()
	assert errm == '' && a1.err == '', '${errm} / ${a1.err}'
	assert rows == [['${n}']], 'extended count(*): ${kinds} ${rows}'
	wait2 := (e2 - s2) / 1_000_000
	println('bind-then-run (wire): join ${(a1.end - a1.start) / 1_000_000} ms (alone ${alone / 1_000_000} ms); Parse/Bind/Execute count(*) ${wait2} ms, answered ${(a1.end - e2) / 1_000_000} ms before the join')
	assert e2 < a1.end, 'the extended count(*) answered after the join ended (waited ${wait2} ms): the read held the op lock for its whole run'
	assert wait2 < 500, 'the extended count(*) waited ${wait2} ms (bar under 500 ms)'
	c1.close() or {}
	c2.close() or {}
}

fn test_pgwire_tls_upgrade() {
	tmpc := os.join_path(os.temp_dir(), 'cx-pgt-cert-${os.getpid()}')
	os.mkdir_all(tmpc) or {}
	defer {
		os.rmdir_all(tmpc) or {}
	}
	gen := os.execute('openssl req -x509 -newkey rsa:2048 -nodes -keyout "${tmpc}/key.pem" -out "${tmpc}/cert.pem" -days 1 -subj "/CN=localhost" 2>&1')
	if gen.exit_code != 0 {
		eprintln('skip: openssl unavailable to mint a test certificate: ${gen.output}')
		return
	}
	_, mut proc, tmp, _ := pgt_boot_tls('scram-tls', '${tmpc}/cert.pem', '${tmpc}/key.pem')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect_opts(pgport, 'alice', 's3cret', 'main', true)
	assert refused == '', 'tls + scram: ${refused}'
	r := pgt_query(mut c, 'SELECT id FROM orders WHERE total > 15 ORDER BY id')
	assert r.rows == [['3'], ['4']], 'a query over TLS: ${r.rows}'
	c.close() or {}
}

fn test_pgwire_off_loopback_needs_tls_and_scram() {
	base := '[cxstore-service [bind addr="127.0.0.1:7101"] [stores [store name="main" url="mem://"]] TLS
  [pgwire enabled=true addr="0.0.0.0:7103" auth=AUTH [user name=alice password-env=CX_PGT_PW]]]'
	parse_service_config(base.replace('TLS', '').replace('AUTH', 'scram-sha-256')) or {
		assert err.msg().contains('off loopback needs'), err.msg()
		parse_service_config(base.replace('TLS', '[tls cert="-----BEGIN CERTIFICATE-----x" key="-----BEGIN PRIVATE KEY-----x"]').replace('AUTH',
			'password')) or {
			assert err.msg().contains('auth=scram-sha-256'), 'cleartext off loopback refuses even with TLS: ${err.msg()}'
			return
		}
		assert false, 'cleartext off loopback must refuse'
		return
	}
	assert false, 'off loopback without [tls] must refuse'
}

// ── what tools send around their queries (#1844 piece five) ──────────────────

fn test_pgwire_session_statements_and_catalog() {
	_, mut proc, tmp, _ := pgt_boot('cat')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	assert pgt_query(mut c, 'SET extra_float_digits = 3').tag == 'SET'
	assert pgt_query(mut c, "SET application_name = 'PostgreSQL JDBC Driver'").tag == 'SET'
	sh := pgt_query(mut c, 'SHOW transaction isolation level')
	assert sh.rows == [['serializable']], 'SHOW: ${sh.rows}'
	assert pgt_query(mut c, 'SHOW nope').error.contains('unrecognized configuration parameter')
	assert pgt_query(mut c, 'BEGIN').tag == 'BEGIN'
	inside := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
	assert inside.rows == [['4']], 'a read inside a transaction'
	assert pgt_query(mut c, 'COMMIT').tag == 'COMMIT'
	v := pgt_query(mut c, 'select version()')
	assert v.rows.len == 1 && v.rows[0][0].starts_with('PostgreSQL'), 'version(): ${v.rows}'
	assert pgt_query(mut c, 'SELECT current_database()').rows == [['main']]
	// the catalog, derived from the mount's documents
	t := pgt_query(mut c, "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' ORDER BY table_name")
	assert t.error == '' && t.rows == [['orders']], 'tables: ${t.rows} ${t.error}'
	cols := pgt_query(mut c, "SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name = 'orders' ORDER BY ordinal_position")
	assert cols.rows == [['id', 'bigint', 'NO'], ['region', 'text', 'NO'],
		['total', 'numeric', 'NO'], ['cust', 'bigint', 'YES']], 'columns: ${cols.rows} ${cols.error}'
	mixed := pgt_query(mut c, 'SELECT o.id FROM orders o, information_schema.tables t')
	assert mixed.error.contains('not both'), 'catalog and documents in one query refuse: ${mixed.error}'
	c.close() or {}
}

// ── the standard pg_catalog (cx-platform-store#92) ──────────────────────────

struct PgtCapture {
	client string
	step   string
	stmt   string @[json: 'sql']
	cols   []string
	params []string
}

fn pgt_captures(name string) []PgtCapture {
	text := os.read_file(os.join_path(os.dir(@FILE), '..', '..', 'conformance', 'pgwire', name)) or {
		panic('read ${name}: ${err}')
	}
	mut out := []PgtCapture{}
	for line in text.split_into_lines() {
		if line.trim_space() != '' {
			out << json.decode(PgtCapture, line) or { panic('decode: ${err}') }
		}
	}
	return out
}

// psql's \l \dn \dt \d statements, as psql sent them to PostgreSQL 16
// (conformance/pgwire/psql.jsonl, captured on the wire), replayed against a
// live daemon: every one answers with PostgreSQL's columns, and the answers
// are the mount's database, schema, tables and typed columns.
fn test_pgwire_pg_catalog_psql_replay() {
	_, mut proc, tmp, _ := pgt_boot('pgcat')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	mut oid := ''
	caps := pgt_captures('psql.jsonl')
	assert caps.len >= 13
	for cap in caps {
		q := cap.stmt.replace('$' + '{OID}', oid)
		r := pgt_query(mut c, q)
		assert r.error == '', '${cap.step}: ${r.error}\n${q}'
		assert r.cols == cap.cols, '${cap.step}: ${r.cols} != ${cap.cols}'
		if cap.step == '\\l' {
			assert r.rows.len == 1 && r.rows[0][0] == 'main', '\\l: ${r.rows}'
		}
		if cap.step == '\\dn' {
			assert r.rows == [['public', 'alice']], '\\dn: ${r.rows}'
		}
		if cap.step == '\\dt' {
			assert r.rows == [['public', 'orders', 'table', 'alice']], '\\dt: ${r.rows}'
		}
		if cap.stmt.contains('Get matching relations to describe') {
			assert r.rows.len == 1 && r.rows[0][2] == 'orders', 'describe: ${r.rows}'
			oid = r.rows[0][0]
		}
		if cap.stmt.contains('Get per-column information') {
			got := r.rows.map('${it[0]} ${it[1]} ${it[3]}')
			assert got == ['id bigint t', 'region text t', 'total numeric t', 'cust bigint f'], '\\d: ${got}'
		}
	}
	// the extended protocol, as the JDBC driver sends a metadata query: a
	// parameter bound at Bind, the answer typed
	pgt_parse(mut c, '', 'SELECT c.relname, a.attname, a.atttypid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid WHERE c.relname = $1 AND a.attnum > 0 ORDER BY a.attnum',
		[]int{})
	pgt_bind(mut c, '', '', ['orders'])
	pgt_send(mut c, `D`, [u8(`P`), 0])
	pgt_execute(mut c, '', 0)
	pgt_send(mut c, `S`, []u8{})
	kinds, rows, errm := pgt_collect(mut c)
	assert errm == '', 'extended: ${errm}'
	assert kinds == '12TDDDDCZ', 'extended messages: ${kinds}'
	assert rows.map(it[1] + ':' + it[2]) == ['id:20', 'region:25', 'total:1700', 'cust:20']
	// a named statement as the JDBC driver runs it after prepareThreshold:
	// a binary int8 parameter, binary results (int8, numeric)
	pgt_parse(mut c, 'S_1', 'SELECT id, total FROM orders WHERE id = $1', [20])
	mut bb := pgt_cs('')
	bb << pgt_cs('S_1')
	bb << pgt_be16(1)
	bb << pgt_be16(1) // the parameter in binary
	bb << pgt_be16(1)
	bb << pgt_be32(8)
	bb << [u8(0), 0, 0, 0, 0, 0, 0, 1]
	bb << pgt_be16(1)
	bb << pgt_be16(1) // every result column in binary
	pgt_send(mut c, `B`, bb)
	pgt_send(mut c, `D`, [u8(`P`), 0])
	pgt_execute(mut c, '', 0)
	pgt_send(mut c, `S`, []u8{})
	bk, brows, berr := pgt_collect(mut c)
	assert berr == '', 'binary: ${berr}'
	assert bk == '12TDCZ', 'binary messages: ${bk}'
	assert brows[0][0].bytes().hex() == '0000000000000001', 'int8 binary: ${brows[0][0].bytes().hex()}'
	// numeric 10.5: ndigits 2, weight 0, sign +, dscale 1, digits 10 5000
	assert brows[0][1].bytes().hex() == '0002000000000001000a1388', 'numeric binary: ${brows[0][1].bytes().hex()}'
	// a catalog statement in binary: the oid column stays text-typed oid (no
	// binary form asked by the driver), an int2 column answers binary
	pgt_parse(mut c, 'S_2', "SELECT attnum FROM pg_catalog.pg_attribute WHERE attname = 'total'", []int{})
	mut cb := pgt_cs('')
	cb << pgt_cs('S_2')
	cb << pgt_be16(0)
	cb << pgt_be16(0)
	cb << pgt_be16(1)
	cb << pgt_be16(1)
	pgt_send(mut c, `B`, cb)
	pgt_execute(mut c, '', 0)
	pgt_send(mut c, `S`, []u8{})
	_, crows, cerr := pgt_collect(mut c)
	assert cerr == '' && crows.len == 1 && crows[0][0].bytes().hex() == '0003', 'int2 binary: ${crows} ${cerr}'
	// a statement outside the catalog answers a SQLSTATE and the session
	// stays usable
	bad := pgt_query(mut c, 'SELECT * FROM pg_catalog.pg_nonesuch')
	assert bad.error.contains('does not exist'), bad.error
	after := pgt_query(mut c, 'SELECT count(*) AS n FROM orders')
	assert after.rows == [['4']], 'after a refusal: ${after.rows}'
	// DBeaver's data tab: SELECT t.* FROM public.orders t
	tab := pgt_query(mut c, 'SELECT t.* FROM public.orders t LIMIT 2')
	assert tab.error == '' && tab.rows.len == 2 && tab.cols[0] == 'id', 'data tab: ${tab.error} ${tab.rows}'
	c.close() or {}
}

// pgt_collect_cols: as pgt_collect, plus the RowDescription's column names.
fn pgt_collect_cols(mut c PgtConn) ([]string, [][]string, string) {
	mut cols := []string{}
	mut rows := [][]string{}
	mut errm := ''
	for {
		t, b := pgt_msg(mut c)
		if t == `T` {
			n := int(b[0]) << 8 | int(b[1])
			mut i := 2
			for _ in 0 .. n {
				mut j := i
				for b[j] != 0 {
					j++
				}
				cols << b[i..j].bytestr()
				i = j + 1 + 18
			}
		}
		if t == `D` {
			n := int(b[0]) << 8 | int(b[1])
			mut i := 2
			mut row := []string{}
			for _ in 0 .. n {
				l := int(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3]))
				i += 4
				if l == -1 {
					row << '\x00NULL'
					continue
				}
				row << b[i..i + l].bytestr()
				i += l
			}
			rows << row
		}
		if t == `E` && errm == '' {
			errm = pgt_field(b, `M`)
		}
		if t == `Z` {
			return cols, rows, errm
		}
	}
	return cols, rows, errm
}

// the JDBC driver's DatabaseMetaData and DBeaver's navigator statements
// (conformance/pgwire/drivers.jsonl), sent as those clients send them — the
// extended protocol, parameters bound at Bind — against a live daemon
fn test_pgwire_pg_catalog_driver_replay() {
	_, mut proc, tmp, _ := pgt_boot('pgdrv')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	oid := pgt_query(mut c, "SELECT oid FROM pg_catalog.pg_class WHERE relname = 'orders'").rows[0][0]
	for cap in pgt_captures('drivers.jsonl') {
		mut ps := []string{}
		for p in cap.params {
			ps << if p == '$' + '{DB}' {
				'main'
			} else if p == '$' + '{OID:orders}' {
				oid
			} else {
				p
			}
		}
		pgt_parse(mut c, '', cap.stmt, []int{})
		pgt_bind(mut c, '', '', ps)
		pgt_send(mut c, `D`, [u8(`P`), 0])
		pgt_execute(mut c, '', 0)
		pgt_send(mut c, `S`, []u8{})
		cols, rows, errm := pgt_collect_cols(mut c)
		assert errm == '', '${cap.step}: ${errm}'
		assert cols == cap.cols, '${cap.step}: ${cols} != ${cap.cols}'
		if cap.step.starts_with('getTables') {
			assert rows.map(it[2] + ':' + it[3]) == ['orders:TABLE'], '${rows}'
		}
		if cap.step.contains('table columns') {
			assert rows.map(it[2]) == ['id', 'region', 'total', 'cust'], '${rows}'
		}
	}
	c.close() or {}
}

// DBeaver's Data tab (cx-platform-store#102): SELECT * through Parse / Bind / Describe /
// Execute with a row limit of 200 answers the RowDescription and the rows of the
// named-column statement — the table's catalog columns (orders id=4 has no cust: NULL)
fn test_pgwire_select_star_extended_equals_the_named_columns() {
	_, mut proc, tmp, _ := pgt_boot('pgstar')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	mut got := [][]string{}
	for q in ['SELECT * FROM public.orders', 'SELECT id, region, total, cust FROM public.orders'] {
		pgt_parse(mut c, '', q, []int{})
		pgt_bind(mut c, '', '', []string{})
		pgt_send(mut c, `D`, [u8(`P`), 0])
		pgt_execute(mut c, '', 200)
		pgt_send(mut c, `S`, []u8{})
		cols, rows, errm := pgt_collect_cols(mut c)
		assert errm == '', '${q}: ${errm}'
		mut lines := [cols.join(',')]
		for r in rows {
			lines << r.join(',')
		}
		got << lines
	}
	assert got[0] == got[1], 'SELECT *:\n${got[0]}\nnamed:\n${got[1]}'
	assert got[0][0] == 'id,region,total,cust' && got[0].len == 5, '${got[0]}'
	assert got[0][4] == '4,east,20,\x00NULL', '${got[0]}'
	c.close() or {}
}

// under grants the catalog shows only the tables the principal may read:
// each table is the `read` decision its SELECT would be
fn test_pgwire_pg_catalog_is_decided_per_table() {
	alice := 'did:key:z6MkpgAliceTestPrincipal0000000000000000000000'
	cfg := XspConfig{
		identity_did: 'did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT'
		grants:       [XspGrant{
			did:  alice
			caps: ['read']
			over: '//orders'
		}]
	}
	caps_set_all()
	local := store_open_impl('mem://pgt-pgcat-pep', '', '', false, true, map[string]string{})
	for d in ['[orders id=1 total=5]', '[customers id=7 name=ann]'] {
		store_stdlib_builtin_inner('store-put-doc-text', [local, store_str(d)]) or { panic('put') }
	}
	for principal, want in {
		alice:         ['orders']
		'floor:guest': []string{}
	} {
		mut s := PgSession{
			pep:   &SxConn{
				principal: principal
				mount:     'main'
			}
			ctx:   ServeContext{
				xsp_cfg: cfg
			}
			mount: 'main'
			user:  'alice'
			local: local
		}
		sx_seat_config_roots(mut s.pep, cfg)
		res, perr := pg_catalog_run(mut s, "SELECT relname FROM pg_catalog.pg_class WHERE relnamespace = 2200 ORDER BY 1",
			[]?string{}, false)
		assert perr == none
		assert res.rows.map(it[0] or { '' }) == want, '${principal}: ${res.rows}'
	}
}

// ── the bounded write side over the wire (#1846) ─────────────────────────────

fn test_pgwire_bounded_writes() {
	_, mut proc, tmp, _ := pgt_boot('w')
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	pgport := pgt_daemon_pgport(tmp)
	mut c, refused := pgt_connect(pgport, 'alice', 's3cret', 'main')
	assert refused == '', refused
	assert pgt_query(mut c, "INSERT INTO orders (id, region, total) VALUES (9, 'north', 1.5)").tag == 'INSERT 0 1'
	assert pgt_query(mut c, 'UPDATE orders SET total = 3 WHERE id = 9').tag == 'UPDATE 1'
	got := pgt_query(mut c, 'SELECT id, total FROM orders WHERE id = 9')
	assert got.rows == [['9', '3']], 'the updated record: ${got.rows}'
	many := pgt_query(mut c, "UPDATE orders SET total = 0 WHERE region = 'east'")
	assert many.error.contains('ONE record per statement'), 'a spanning UPDATE refuses: ${many.error}'
	none_ := pgt_query(mut c, 'DELETE FROM orders WHERE id = 99')
	assert none_.tag == 'DELETE 0'
	// the extended protocol, with parameters
	pgt_parse(mut c, '', 'DELETE FROM orders WHERE id = $1', []int{})
	pgt_bind(mut c, '', '', ['9'])
	pgt_execute(mut c, '', 0)
	pgt_send(mut c, `S`, []u8{})
	kinds, _, errm := pgt_collect(mut c)
	assert errm == '' && kinds == '12CZ', 'extended DELETE: ${kinds} ${errm}'
	assert pgt_query(mut c, 'SELECT count(*) AS n FROM orders').rows == [['4']]
	// a write inside BEGIN is refused (a read-only bracket)
	assert pgt_query(mut c, 'BEGIN').tag == 'BEGIN'
	in_txn := pgt_query(mut c, "INSERT INTO orders (id) VALUES (10)")
	assert in_txn.error.contains('read-only bracket'), in_txn.error
	assert pgt_query(mut c, 'ROLLBACK').tag == 'ROLLBACK'
	c.close() or {}
}
