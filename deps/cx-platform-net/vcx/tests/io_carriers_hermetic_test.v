@[has_globals]
module main

import os
import net
import code
import cx
import cxnet

// io_carriers_hermetic_test.v — DESIGN-2125 piece P2
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7447330629
// §3.4, §3.5, §4 row P2): the sftp, ftp and ftps carriers of io's address
// surface, graded on the two grids against the in-binary test servers booted
// HERE on 127.0.0.1 (no peer outside this process).
//
//   Grid S — 10 calls (read, write, update, append, stat, exists, remove,
//            rename, list-dir, make-dir) x 3 forms = 30 cells; each cell
//            answers the value the same call answers on a local path.
//   Grid E — missing file, no permission, read-only source, refused x 3
//            forms = 12 cells; each answers the ONE class of §3.5.
//
// The calls reach the carrier through the seam of §3.1 (IoCarrier); `exists`
// and `update` are the dispatcher's compositions of §3.4 (stat; a write with
// cond must-exist / version=), written out below as P1's dispatcher does
// them. The two numbers land in IO_CARRIER_GRID_OUT (a passing V test prints
// nothing) and the test asserts 30 of 30 and 12 of 12.
//
// The servers stand in for the real ones P5 runs (OpenSSH, vsftpd): the ftp
// form runs WITHOUT MLST/MLSD (vsftpd's FEAT), the ftps form with them; the
// sftp read-only source is a read-only mount (OpenSSH answers a create there
// with SSH_FX_FAILURE), the ftp one a write_enable=NO account (vsftpd's
// "550 Permission denied."); no permission is a file the account cannot open
// (OpenSSH SSH_FX_PERMISSION_DENIED; vsftpd "550 Failed to open file." on
// RETR with SIZE still answering).

struct Form {
	name   string
	scheme string
mut:
	carrier code.IoCarrier
	bind    code.IoBinding
	ro_bind code.IoBinding
	host    string
	port    int
	srv_id  int
	file_fn fn (int, string) ?[]u8 = unsafe { nil }
}

// bind_secret keeps a credential for a binding's prefix as io:bind does for
// `auth: [?secret pw]`: the `[?secret]` wrapper in core's registry, never in
// the binding's string fields (code.io_bind_secret; P7X)
fn bind_secret(prefix string, field string, text string) {
	code.io_bind_secret(prefix, field, cx.mk_element(cx.Element{
		name:  '__cx_secret__'
		items: [cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_of(text) })]
	}))
}

struct Cell {
	grid string
	form string
	call string
	ok   bool
	got  string
}

const payload_text = 'id,qty\n1,2\n'
const payload_bytes = [u8(0), 1, 2, 0xff, 0xfe, `\r`, `\n`, 0x80, `x`]

fn addr(f Form, path string) code.IoAddr {
	return code.IoAddr{
		scheme: f.scheme
		host:   f.host
		port:   f.port
		path:   path
	}
}

fn class_of(e IError) string {
	if e is code.IoFail {
		return e.class
	}
	return 'raw(${e.msg()})'
}

// ── the dispatcher's two compositions (§3.4) ─────────────────────────────

fn io_exists(mut c code.IoCarrier, a code.IoAddr, b code.IoBinding) !bool {
	c.stat(a, b) or {
		if class_of(err) == cxnet.io_class_not_found {
			return false
		}
		return err
	}
	return true
}

fn io_update(mut c code.IoCarrier, a code.IoAddr, b code.IoBinding, data []u8, version string) !code.IoEntry {
	cond := if version == '' {
		code.IoCond{
			kind: 'must-exist'
		}
	} else {
		code.IoCond{
			kind:    'version'
			version: version
		}
	}
	return c.write(a, b, data, cond)
}

fn server_file(f Form, path string) ?[]u8 {
	return f.file_fn(f.srv_id, path)
}

// ── Grid S: one form's ten cells ──────────────────────────────────────────

fn grid_s(mut f Form) []Cell {
	mut out := []Cell{}
	b := f.bind
	root := '/srv/drop'
	// read — the whole file, octets unchanged (a text file and a binary one)
	{
		t := f.carrier.read(addr(f, '${root}/in/orders-1.csv'), b, 0, -1) or { []u8{} }
		bin := f.carrier.read(addr(f, '${root}/in/blob.bin'), b, 0, -1) or { []u8{} }
		out << Cell{'S', f.name, 'read', t.bytestr() == payload_text && bin == payload_bytes, '${t.len}+${bin.len} octets'}
	}
	// write — create, then replace; a reader sees the whole new file
	{
		mut ok := true
		mut got := ''
		f.carrier.write(addr(f, '${root}/out/new.bin'), b, payload_bytes, code.IoCond{}) or {
			ok = false
			got = 'create: ${err.msg()}'
		}
		f.carrier.write(addr(f, '${root}/out/new.bin'), b, 'second'.bytes(), code.IoCond{}) or {
			ok = false
			got += ' replace: ${err.msg()}'
		}
		s := server_file(f, '${root}/out/new.bin') or { []u8{} }
		ok = ok && s.bytestr() == 'second'
		out << Cell{'S', f.name, 'write', ok, if got != '' { got } else { s.bytestr() }}
	}
	// update — replace an existing file at the version stat answered; a
	// stale version is E_IO_CHANGED and an absent file is not-found
	{
		mut ok := true
		mut got := ''
		a := addr(f, '${root}/in/orders-2.csv')
		st := f.carrier.stat(a, b) or {
			ok = false
			got = 'stat: ${err.msg()}'
			code.IoEntry{}
		}
		io_update(mut f.carrier, a, b, 'id,qty\n3,5\n'.bytes(), st.version) or {
			ok = false
			got += ' update: ${err.msg()}'
		}
		s := server_file(f, '${root}/in/orders-2.csv') or { []u8{} }
		ok = ok && s.bytestr() == 'id,qty\n3,5\n'
		mut stale := ''
		io_update(mut f.carrier, a, b, 'lost\n'.bytes(), st.version + 'x') or {
			stale = class_of(err)
		}
		mut absent := ''
		io_update(mut f.carrier, addr(f, '${root}/in/none.csv'), b, 'x'.bytes(), '') or {
			absent = class_of(err)
		}
		ok = ok && stale == cxnet.io_class_changed && absent == cxnet.io_class_not_found
		s2 := server_file(f, '${root}/in/orders-2.csv') or { []u8{} }
		ok = ok && s2.bytestr() == 'id,qty\n3,5\n'
		out << Cell{'S', f.name, 'update', ok, '${got} stale=${stale} absent=${absent}'}
	}
	// append — octets at the end of an existing file, and of a new one
	{
		mut ok := true
		mut got := ''
		f.carrier.append(addr(f, '${root}/log/a.log'), b, 'two\n'.bytes()) or {
			ok = false
			got = err.msg()
		}
		f.carrier.append(addr(f, '${root}/log/new.log'), b, 'first\n'.bytes()) or {
			ok = false
			got += ' new: ${err.msg()}'
		}
		s := server_file(f, '${root}/log/a.log') or { []u8{} }
		n := server_file(f, '${root}/log/new.log') or { []u8{} }
		ok = ok && s.bytestr() == 'one\ntwo\n' && n.bytestr() == 'first\n'
		out << Cell{'S', f.name, 'append', ok, if got != '' { got } else { s.bytestr() }}
	}
	// stat — one entry: kind, size, a version
	{
		e := f.carrier.stat(addr(f, '${root}/in/orders-1.csv'), b) or {
			code.IoEntry{
				name: err.msg()
			}
		}
		d := f.carrier.stat(addr(f, '${root}/in'), b) or { code.IoEntry{} }
		out << Cell{'S', f.name, 'stat', e.kind == 'file' && e.size == payload_text.len
			&& e.version != '' && e.name == 'orders-1.csv' && d.kind == 'directory', '${e}'}
	}
	// exists — true, false
	{
		y := io_exists(mut f.carrier, addr(f, '${root}/in/orders-1.csv'), b) or { false }
		n := io_exists(mut f.carrier, addr(f, '${root}/in/none.csv'), b) or { true }
		out << Cell{'S', f.name, 'exists', y && !n, '${y} ${n}'}
	}
	// remove — one file; absent afterwards; a second remove is not-found
	{
		mut ok := true
		f.carrier.remove(addr(f, '${root}/tmp/gone.txt'), b) or { ok = false }
		mut again := ''
		f.carrier.remove(addr(f, '${root}/tmp/gone.txt'), b) or { again = class_of(err) }
		ok = ok && server_file(f, '${root}/tmp/gone.txt') == none
			&& again == cxnet.io_class_not_found
		out << Cell{'S', f.name, 'remove', ok, again}
	}
	// rename — the file moves, its octets with it (over an existing target too,
	// as rename(2) does on a local path)
	{
		mut ok := true
		mut got := ''
		f.carrier.rename(addr(f, '${root}/tmp/from.txt'), addr(f, '${root}/archive/to.txt'), b) or {
			ok = false
			got = err.msg()
		}
		f.carrier.rename(addr(f, '${root}/tmp/over.txt'), addr(f, '${root}/archive/to.txt'), b) or {
			ok = false
			got += ' over: ${err.msg()}'
		}
		s := server_file(f, '${root}/archive/to.txt') or { []u8{} }
		ok = ok && s.bytestr() == 'over\n' && server_file(f, '${root}/tmp/from.txt') == none
		out << Cell{'S', f.name, 'rename', ok, if got != '' { got } else { s.bytestr() }}
	}
	// list-dir — the member names
	{
		es := f.carrier.list(addr(f, '${root}/archive'), b) or { []code.IoEntry{} }
		mut names := es.map(it.name)
		names.sort()
		ok := names == ['old.csv', 'sub', 'to.txt']
		out << Cell{'S', f.name, 'list-dir', ok, names.str()}
	}
	// make-dir — a directory exists afterwards; an existing one is `exists`
	{
		mut ok := true
		mut got := ''
		f.carrier.mkdir(addr(f, '${root}/made'), b) or {
			ok = false
			got = err.msg()
		}
		d := f.carrier.stat(addr(f, '${root}/made'), b) or { code.IoEntry{} }
		mut again := ''
		f.carrier.mkdir(addr(f, '${root}/made'), b) or { again = class_of(err) }
		ok = ok && d.kind == 'directory' && again == cxnet.io_class_exists
		out << Cell{'S', f.name, 'make-dir', ok, '${got} kind=${d.kind} again=${again}'}
	}
	return out
}

// ── Grid E: one form's four cells ─────────────────────────────────────────

fn grid_e(mut f Form, closed_port int) []Cell {
	mut out := []Cell{}
	b := f.bind
	root := '/srv/drop'
	mut missing := ''
	f.carrier.read(addr(f, '${root}/in/none.csv'), b, 0, -1) or { missing = class_of(err) }
	out << Cell{'E', f.name, 'missing', missing == cxnet.io_class_not_found, missing}
	mut denied := ''
	f.carrier.read(addr(f, '${root}/secret/keys.txt'), b, 0, -1) or { denied = class_of(err) }
	out << Cell{'E', f.name, 'no-permission', denied == cxnet.io_class_permission, denied}
	mut ro := ''
	f.carrier.write(addr(f, '${root}/ro/x.csv'), f.ro_bind, 'x'.bytes(), code.IoCond{}) or {
		ro = class_of(err)
	}
	out << Cell{'E', f.name, 'read-only', ro == cxnet.io_class_read_only, ro}
	mut refused := ''
	a := code.IoAddr{
		scheme: f.scheme
		host:   '127.0.0.1'
		port:   closed_port
		path:   '${root}/in/orders-1.csv'
	}
	// the binding names the closed port too (a known-hosts row for it), so
	// the only thing wrong is that nothing answers there
	dead_prefix := '${f.scheme}://127.0.0.1:${closed_port}/srv/drop/'
	bind_secret(dead_prefix, 'auth', 'pw')
	mut rrows := b.rows.clone()
	if kh := b.rows['known-hosts'] {
		// the same key, bound for any port of the host
		f4 := kh.fields()
		rrows['known-hosts'] = '${f4[0]} * ${f4[2]} ${f4[3]}'
	}
	rb := code.IoBinding{
		...b
		prefix: dead_prefix
		rows:   rrows
	}
	f.carrier.read(a, rb, 0, -1) or { refused = class_of(err) }
	out << Cell{'E', f.name, 'refused', refused == cxnet.io_class_unreachable, refused}
	return out
}

// ── the servers ───────────────────────────────────────────────────────────

fn sftp_form() Form {
	mut n := map[string]cxnet.SftpTestNodeSpec{}
	n['/srv/drop/in/orders-1.csv'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  payload_text.bytes()
		mtime: 1789376400
	}
	n['/srv/drop/in/orders-2.csv'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  'id,qty\n3,4\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/in/blob.bin'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  payload_bytes.clone()
		mtime: 1789376700
	}
	n['/srv/drop/log/a.log'] = cxnet.SftpTestNodeSpec{
		kind:  'file'
		data:  'one\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/tmp/gone.txt'] = cxnet.SftpTestNodeSpec{
		kind: 'file'
		data: 'bye\n'.bytes()
	}
	n['/srv/drop/tmp/from.txt'] = cxnet.SftpTestNodeSpec{
		kind: 'file'
		data: 'from\n'.bytes()
	}
	n['/srv/drop/tmp/over.txt'] = cxnet.SftpTestNodeSpec{
		kind: 'file'
		data: 'over\n'.bytes()
	}
	n['/srv/drop/archive/old.csv'] = cxnet.SftpTestNodeSpec{
		kind: 'file'
		data: 'old\n'.bytes()
	}
	n['/srv/drop/archive/sub'] = cxnet.SftpTestNodeSpec{
		kind: 'dir'
	}
	n['/srv/drop/out'] = cxnet.SftpTestNodeSpec{
		kind: 'dir'
	}
	n['/srv/drop/secret/keys.txt'] = cxnet.SftpTestNodeSpec{
		kind:   'file'
		data:   'k\n'.bytes()
		status: 3
	}
	n['/srv/drop/ro'] = cxnet.SftpTestNodeSpec{
		kind:      'dir'
		read_only: true
	}
	srv, _ := cxnet.sftp_test_server_start([
		cxnet.SftpTestUserSpec{
			name:     'drop'
			password: 'pw'
		},
	], n) or { panic(err) }
	prefix := 'sftp://127.0.0.1:${srv.port}/srv/drop/'
	bind_secret(prefix, 'auth', 'pw')
	kh := '127.0.0.1 ${srv.port} ${srv.algorithm} ${srv.fingerprint}'
	bind := code.IoBinding{
		prefix:      prefix
		user:        'drop'
		auth:        'bound'
		known_hosts: kh
		rows:        {
			'known-hosts': kh
		}
	}
	return Form{
		name:    'sftp'
		scheme:  'sftp'
		carrier: cxnet.new_sftp_io_carrier()
		bind:    bind
		ro_bind: bind
		host:    '127.0.0.1'
		port:    srv.port
		srv_id:  srv.id
		file_fn: fn (id int, p string) ?[]u8 {
			return cxnet.sftp_test_server_file(id, p)
		}
	}
}

fn ftp_tree() map[string]cxnet.FtpTestNode {
	mut n := map[string]cxnet.FtpTestNode{}
	n['/srv/drop/in/orders-1.csv'] = cxnet.FtpTestNode{
		data:  payload_text.bytes()
		mtime: 1789376400
	}
	n['/srv/drop/in/orders-2.csv'] = cxnet.FtpTestNode{
		data:  'id,qty\n3,4\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/in/blob.bin'] = cxnet.FtpTestNode{
		data:  payload_bytes.clone()
		mtime: 1789376700
	}
	n['/srv/drop/log/a.log'] = cxnet.FtpTestNode{
		data:  'one\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/tmp/gone.txt'] = cxnet.FtpTestNode{
		data: 'bye\n'.bytes()
	}
	n['/srv/drop/tmp/from.txt'] = cxnet.FtpTestNode{
		data: 'from\n'.bytes()
	}
	n['/srv/drop/tmp/over.txt'] = cxnet.FtpTestNode{
		data: 'over\n'.bytes()
	}
	n['/srv/drop/archive/old.csv'] = cxnet.FtpTestNode{
		data: 'old\n'.bytes()
	}
	n['/srv/drop/archive/sub'] = cxnet.FtpTestNode{
		kind: 'dir'
	}
	n['/srv/drop/out'] = cxnet.FtpTestNode{
		kind: 'dir'
	}
	n['/srv/drop/secret/keys.txt'] = cxnet.FtpTestNode{
		data: 'k\n'.bytes()
	}
	n['/srv/drop/ro'] = cxnet.FtpTestNode{
		kind: 'dir'
	}
	return n
}

fn ftp_form(name string, tls string, mlst bool, cert string, key string) Form {
	mut cfg := cxnet.FtpTestConfig{
		tls:             if tls == 'implicit' { 'implicit' } else { 'explicit' }
		cert_pem:        cert
		key_pem:         key
		mlsd:            mlst
		unreadable:      ['/srv/drop/secret/keys.txt']
		read_only_users: ['viewer']
	}
	cfg.users['drop'] = 'pw'
	cfg.users['viewer'] = 'pw'
	srv := cxnet.ftp_test_server_start(cfg, ftp_tree()) or { panic(err) }
	scheme := if tls == '' { 'ftp' } else { 'ftps' }
	prefix := '${scheme}://127.0.0.1:${srv.port}/srv/drop/'
	// one prefix, two accounts: both passwords are 'pw'
	bind_secret(prefix, 'auth', 'pw')
	bind := code.IoBinding{
		prefix: prefix
		user:   'drop'
		auth:   'bound'
		rows:   {
			'ca':          cert
			'server-name': 'localhost'
		}
	}
	ro := code.IoBinding{
		...bind
		user: 'viewer'
	}
	return Form{
		name:    name
		scheme:  scheme
		carrier: cxnet.new_ftp_io_carrier()
		bind:    bind
		ro_bind: ro
		host:    '127.0.0.1'
		port:    srv.port
		srv_id:  srv.id
		file_fn: fn (id int, p string) ?[]u8 {
			return cxnet.ftp_test_server_file_of(id, p)
		}
	}
}

fn closed_port() int {
	// a port nothing listens on: bind one, read it, close it
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := int((l.addr() or { panic(err) }).port() or { panic(err) })
	l.close() or {}
	return port
}

fn test_io_carriers_grids() {
	code.caps_set_list(['net']) or { panic(err) }
	code.caps_set_net_hosts(['127.0.0.1'])
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut forms := [sftp_form(), ftp_form('ftp', '', false, cert, key),
		ftp_form('ftps', 'explicit', true, cert, key)]
	dead := closed_port()
	mut cells := []Cell{}
	for mut f in forms {
		cells << grid_s(mut f)
		cells << grid_e(mut f, dead)
	}
	s_ok := cells.filter(it.grid == 'S' && it.ok).len
	s_all := cells.filter(it.grid == 'S').len
	e_ok := cells.filter(it.grid == 'E' && it.ok).len
	e_all := cells.filter(it.grid == 'E').len
	mut lines := []string{}
	lines << 'GRID S ${s_ok} of ${s_all} (bar 30 of 30)'
	lines << 'GRID E ${e_ok} of ${e_all} (bar 12 of 12)'
	for c in cells {
		lines << '${c.grid} ${c.form:-5} ${c.call:-14} ${if c.ok { 'ok  ' } else { 'FAIL' }} ${c.got}'
	}
	out := os.getenv_opt('IO_CARRIER_GRID_OUT') or {
		os.join_path(os.temp_dir(), 'io_carrier_grid.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	println(lines.join('\n'))
	assert s_all == 30
	assert e_all == 12
	assert s_ok == 30, lines.join('\n')
	assert e_ok == 12, lines.join('\n')
}
