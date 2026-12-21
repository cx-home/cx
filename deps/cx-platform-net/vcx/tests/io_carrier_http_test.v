module main

import os
import net
import code
import cxnet

// io_carrier_http_test.v — DESIGN-2125 piece P3
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7447330629
// §3.4, §3.5, §4 row P3): the http and https carrier of io's address surface,
// graded on the two grids against the in-binary http file server booted HERE
// on 127.0.0.1 (cxnet.http_test_server_start; no peer outside this process).
//
//   Grid S — 10 calls (read, write, update, append, stat, exists, remove,
//            rename, list-dir, make-dir) x 2 forms = 20 cells: the 7 carried
//            calls answer the value the same call answers on a local path;
//            rename, list-dir and make-dir are NOT carried on plain http(s)
//            (§3.4) and each answers the class 'unsupported' (io: CXER3412)
//            — 14 carried + 6 CXER3412.
//   Grid E — missing file, no permission, read-only source, refused x 2
//            forms = 8 cells; each answers the ONE class of §3.5.
//
// The calls reach the carrier through the seam of §3.1 (IoCarrier); `exists`
// and `update` are the dispatcher's compositions of §3.4 (stat; a write with
// cond must-exist / version=), written out below as P1's dispatcher does
// them. The two numbers land in IO_CARRIER_HTTP_GRID_OUT (a passing V test
// prints nothing) and the test asserts 20 of 20 and 8 of 8.
//
// The server stands in for the real one P5 runs (nginx with PUT / DELETE on):
// the read-only source is a location without write methods (405), no
// permission a file the worker cannot open (403).

struct Form {
	name   string
	scheme string
mut:
	carrier code.IoCarrier
	bind    code.IoBinding
	host    string
	port    int
	srv_id  int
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
const root = '/srv/drop'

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
	return cxnet.http_test_server_file_of(f.srv_id, path)
}

// ── Grid S: one form's ten cells ──────────────────────────────────────────

fn grid_s(mut f Form) []Cell {
	mut out := []Cell{}
	b := f.bind
	// read — the whole file, octets unchanged (a text file and a binary one)
	{
		mut got := ''
		t := f.carrier.read(addr(f, '${root}/in/orders-1.csv'), b, 0, -1) or {
			got = err.msg()
			[]u8{}
		}
		bin := f.carrier.read(addr(f, '${root}/in/blob.bin'), b, 0, -1) or { []u8{} }
		// a ranged read (offset, limit) answers the slice
		part := f.carrier.read(addr(f, '${root}/in/orders-1.csv'), b, 3, 3) or { []u8{} }
		out << Cell{'S', f.name, 'read', t.bytestr() == payload_text && bin == payload_bytes
			&& part.bytestr() == payload_text[3..6], '${t.len}+${bin.len}+${part.len} octets ${got}'}
	}
	// write — create, then replace; a reader sees the whole new file
	{
		mut ok := true
		mut got := ''
		f.carrier.write(addr(f, '${root}/out/new.bin'), b, payload_bytes, code.IoCond{}) or {
			ok = false
			got = 'create: ${err.msg()}'
		}
		s1 := server_file(f, '${root}/out/new.bin') or { []u8{} }
		f.carrier.write(addr(f, '${root}/out/new.bin'), b, 'second'.bytes(), code.IoCond{}) or {
			ok = false
			got += ' replace: ${err.msg()}'
		}
		s := server_file(f, '${root}/out/new.bin') or { []u8{} }
		// must-not-exist over an existing file is `exists`
		mut excl := ''
		f.carrier.write(addr(f, '${root}/out/new.bin'), b, 'x'.bytes(), code.IoCond{
			kind: 'must-not-exist'
		}) or { excl = class_of(err) }
		ok = ok && s1 == payload_bytes && s.bytestr() == 'second' && excl == cxnet.io_class_exists
		out << Cell{'S', f.name, 'write', ok, if got != '' {
			got
		} else {
			'${s.bytestr()} excl=${excl}'
		}}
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
		io_update(mut f.carrier, a, b, 'lost\n'.bytes(), st.version) or { stale = class_of(err) }
		mut absent := ''
		io_update(mut f.carrier, addr(f, '${root}/in/none.csv'), b, 'x'.bytes(), '') or {
			absent = class_of(err)
		}
		mut absent_v := ''
		io_update(mut f.carrier, addr(f, '${root}/in/none.csv'), b, 'x'.bytes(), st.version) or {
			absent_v = class_of(err)
		}
		ok = ok && st.version != '' && stale == cxnet.io_class_changed
			&& absent == cxnet.io_class_not_found && absent_v == cxnet.io_class_not_found
		s2 := server_file(f, '${root}/in/orders-2.csv') or { []u8{} }
		ok = ok && s2.bytestr() == 'id,qty\n3,5\n' && server_file(f, '${root}/in/none.csv') == none
		out << Cell{'S', f.name, 'update', ok, '${got} stale=${stale} absent=${absent} absent_v=${absent_v}'}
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
	// stat — one entry: kind, size, a version, a modified time
	{
		e := f.carrier.stat(addr(f, '${root}/in/orders-1.csv'), b) or {
			code.IoEntry{
				name: err.msg()
			}
		}
		out << Cell{'S', f.name, 'stat', e.kind == 'file' && e.size == payload_text.len
			&& e.version != '' && e.name == 'orders-1.csv' && e.modified.ends_with('Z'), '${e}'}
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
		mut got := ''
		f.carrier.remove(addr(f, '${root}/tmp/gone.txt'), b) or {
			ok = false
			got = err.msg()
		}
		mut again := ''
		f.carrier.remove(addr(f, '${root}/tmp/gone.txt'), b) or { again = class_of(err) }
		ok = ok && server_file(f, '${root}/tmp/gone.txt') == none
			&& again == cxnet.io_class_not_found
		out << Cell{'S', f.name, 'remove', ok, '${got} again=${again}'}
	}
	// rename, list-dir, make-dir — not carried by plain http(s): the one
	// class 'unsupported' (io CXER3412), and nothing changes on the server
	{
		mut r := ''
		f.carrier.rename(addr(f, '${root}/tmp/from.txt'), addr(f, '${root}/archive/to.txt'), b) or {
			r = class_of(err)
		}
		ok := r == cxnet.io_class_unsupported && server_file(f, '${root}/tmp/from.txt') != none
		out << Cell{'S', f.name, 'rename', ok, r}
	}
	{
		mut r := ''
		f.carrier.list(addr(f, '${root}/archive'), b) or { r = class_of(err) }
		out << Cell{'S', f.name, 'list-dir', r == cxnet.io_class_unsupported, r}
	}
	{
		mut r := ''
		f.carrier.mkdir(addr(f, '${root}/made'), b) or { r = class_of(err) }
		out << Cell{'S', f.name, 'make-dir', r == cxnet.io_class_unsupported, r}
	}
	return out
}

// ── Grid E: one form's four cells ─────────────────────────────────────────

fn grid_e(mut f Form, closed_port int) []Cell {
	mut out := []Cell{}
	b := f.bind
	mut missing := ''
	f.carrier.read(addr(f, '${root}/in/none.csv'), b, 0, -1) or { missing = class_of(err) }
	out << Cell{'E', f.name, 'missing', missing == cxnet.io_class_not_found, missing}
	mut denied := ''
	f.carrier.read(addr(f, '${root}/secret/keys.txt'), b, 0, -1) or { denied = class_of(err) }
	out << Cell{'E', f.name, 'no-permission', denied == cxnet.io_class_permission, denied}
	mut ro := ''
	f.carrier.write(addr(f, '${root}/ro/x.csv'), b, 'x'.bytes(), code.IoCond{}) or {
		ro = class_of(err)
	}
	out << Cell{'E', f.name, 'read-only', ro == cxnet.io_class_read_only
		&& server_file(f, '${root}/ro/x.csv') == none, ro}
	mut refused := ''
	a := code.IoAddr{
		scheme: f.scheme
		host:   '127.0.0.1'
		port:   closed_port
		path:   '${root}/in/orders-1.csv'
	}
	rb := code.IoBinding{
		...b
		prefix: '${f.scheme}://127.0.0.1:${closed_port}/srv/drop/'
	}
	f.carrier.read(a, rb, 0, -1) or { refused = class_of(err) }
	out << Cell{'E', f.name, 'refused', refused == cxnet.io_class_unreachable, refused}
	return out
}

// ── the server ────────────────────────────────────────────────────────────

fn tree() map[string]cxnet.HttpTestNode {
	mut n := map[string]cxnet.HttpTestNode{}
	n['/srv/drop/in/orders-1.csv'] = cxnet.HttpTestNode{
		data:  payload_text.bytes()
		mtime: 1789376400
	}
	n['/srv/drop/in/orders-2.csv'] = cxnet.HttpTestNode{
		data:  'id,qty\n3,4\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/in/blob.bin'] = cxnet.HttpTestNode{
		data:  payload_bytes.clone()
		mtime: 1789376700
	}
	n['/srv/drop/log/a.log'] = cxnet.HttpTestNode{
		data:  'one\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/tmp/gone.txt'] = cxnet.HttpTestNode{
		data:  'bye\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/tmp/from.txt'] = cxnet.HttpTestNode{
		data:  'from\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/archive/old.csv'] = cxnet.HttpTestNode{
		data:  'old\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/secret/keys.txt'] = cxnet.HttpTestNode{
		data:  'k\n'.bytes()
		mtime: 1789376700
	}
	n['/srv/drop/ro/kept.csv'] = cxnet.HttpTestNode{
		data:  'kept\n'.bytes()
		mtime: 1789376700
	}
	return n
}

fn http_form(name string, tls bool, cert string, key string) Form {
	srv := cxnet.http_test_server_start(cxnet.HttpTestConfig{
		tls:       tls
		cert_pem:  cert
		key_pem:   key
		read_only: ['/srv/drop/ro']
		forbidden: ['/srv/drop/secret/keys.txt']
	}, tree()) or { panic(err) }
	scheme := if tls { 'https' } else { 'http' }
	// plain http needs no binding (§3.3); https trusts the test's own CA
	bind := if tls {
		code.IoBinding{
			prefix: '${scheme}://127.0.0.1:${srv.port}/srv/drop/'
			rows:   {
				'ca':          cert
				'server-name': 'localhost'
			}
		}
	} else {
		code.IoBinding{}
	}
	return Form{
		name:    name
		scheme:  scheme
		carrier: cxnet.new_http_io_carrier()
		bind:    bind
		host:    '127.0.0.1'
		port:    srv.port
		srv_id:  srv.id
	}
}

fn closed_port() int {
	// a port nothing listens on: bind one, read it, close it
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := int((l.addr() or { panic(err) }).port() or { panic(err) })
	l.close() or {}
	return port
}

fn test_io_carrier_http_grids() {
	code.caps_set_list(['net']) or { panic(err) }
	code.caps_set_net_hosts(['127.0.0.1'])
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut forms := [http_form('http', false, cert, key), http_form('https', true, cert, key)]
	dead := closed_port()
	mut cells := []Cell{}
	for mut f in forms {
		cells << grid_s(mut f)
		cells << grid_e(mut f, dead)
	}
	s_ok := cells.filter(it.grid == 'S' && it.ok).len
	s_all := cells.filter(it.grid == 'S').len
	s_unsup := cells.filter(it.grid == 'S' && it.ok && it.call in ['rename', 'list-dir', 'make-dir']).len
	e_ok := cells.filter(it.grid == 'E' && it.ok).len
	e_all := cells.filter(it.grid == 'E').len
	mut lines := []string{}
	lines << 'GRID S ${s_ok} of ${s_all} (bar 20 of 20: 14 carried + 6 CXER3412; ${s_unsup} CXER3412 read)'
	lines << 'GRID E ${e_ok} of ${e_all} (bar 8 of 8)'
	for c in cells {
		lines << '${c.grid} ${c.form:-5} ${c.call:-14} ${if c.ok { 'ok  ' } else { 'FAIL' }} ${c.got}'
	}
	out := os.getenv_opt('IO_CARRIER_HTTP_GRID_OUT') or {
		os.join_path(os.temp_dir(), 'io_carrier_http_grid.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	println(lines.join('\n'))
	assert s_all == 20
	assert e_all == 8
	assert s_ok == 20, lines.join('\n')
	assert e_ok == 8, lines.join('\n')
}

// F2 (DESIGN-2125 RULING 4): a peer that ignores If-Match (stock nginx's dav
// PUT) must not turn a stale update into an overwrite — the carrier checks
// the current version itself. One cell a form: stat, a second writer
// changes the file, the update with the first version answers `changed`
// and the file keeps the second writer's octets.
fn test_io_carrier_http_stale_update_ignoring_peer() {
	code.caps_set_list(['net']) or { panic(err) }
	code.caps_set_net_hosts(['127.0.0.1'])
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut lines := []string{}
	mut ok_n := 0
	for tls in [false, true] {
		srv := cxnet.http_test_server_start(cxnet.HttpTestConfig{
			tls:             tls
			cert_pem:        cert
			key_pem:         key
			ignore_if_match: true
		}, tree()) or { panic(err) }
		scheme := if tls { 'https' } else { 'http' }
		b := if tls {
			code.IoBinding{
				prefix: '${scheme}://127.0.0.1:${srv.port}/srv/drop/'
				rows:   {
					'ca':          cert
					'server-name': 'localhost'
				}
			}
		} else {
			code.IoBinding{}
		}
		f := Form{
			name:    scheme
			scheme:  scheme
			carrier: cxnet.new_http_io_carrier()
			bind:    b
			host:    '127.0.0.1'
			port:    srv.port
			srv_id:  srv.id
		}
		mut c := f.carrier
		a := addr(f, '${root}/in/orders-2.csv')
		st := c.stat(a, b) or { panic(err) }
		c.write(a, b, 'id,qty\n9,9\n'.bytes(), code.IoCond{}) or { panic(err) }
		mut got := ''
		c.write(a, b, 'id,qty\n3,5\n'.bytes(), code.IoCond{
			kind:    'version'
			version: st.version
		}) or { got = class_of(err) }
		kept := (server_file(f, '${root}/in/orders-2.csv') or { []u8{} }).bytestr()
		ok := got == cxnet.io_class_changed && kept == 'id,qty\n9,9\n'
		if ok {
			ok_n++
		}
		lines << '${scheme} stale-update ${if ok { 'ok' } else { 'FAIL' }} class=${got} kept=${kept.replace('\n', '|')}'
	}
	lines << 'STALE UPDATE ${ok_n} of 2 (bar 2 of 2)'
	out := os.getenv_opt('IO_CARRIER_HTTP_STALE_OUT') or {
		os.join_path(os.temp_dir(), 'io_carrier_http_stale.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert ok_n == 2, lines.join('\n')
}

// cond_form — one in-binary server with `cfg` over `nodes`, and the form that
// reaches it (https trusts the test's own CA)
fn cond_form(tls bool, cert string, key string, cfg cxnet.HttpTestConfig, nodes map[string]cxnet.HttpTestNode) Form {
	mut c := cfg
	c.tls = tls
	c.cert_pem = cert
	c.key_pem = key
	srv := cxnet.http_test_server_start(c, nodes) or { panic(err) }
	scheme := if tls { 'https' } else { 'http' }
	b := if tls {
		code.IoBinding{
			prefix: '${scheme}://127.0.0.1:${srv.port}/srv/drop/'
			rows:   {
				'ca':          cert
				'server-name': 'localhost'
			}
		}
	} else {
		code.IoBinding{}
	}
	return Form{
		name:    scheme
		scheme:  scheme
		carrier: cxnet.new_http_io_carrier()
		bind:    b
		host:    '127.0.0.1'
		port:    srv.port
		srv_id:  srv.id
	}
}

const race_path = '/srv/drop/log/race.log'

fn race_tree() map[string]cxnet.HttpTestNode {
	mut nodes := tree()
	nodes[race_path] = cxnet.HttpTestNode{
		data:  'a\n'.bytes()
		mtime: 1789376700
	}
	return nodes
}

// append_race_cell — a STAGED race: the server appends a second writer's
// line right after it answers the carrier's GET; the append loses 0 lines
// (the file holds both lines)
fn append_race_cell(f Form) (bool, string) {
	mut c := f.carrier
	mut got := 'null'
	c.append(addr(f, race_path), f.bind, 'mine\n'.bytes()) or { got = class_of(err) }
	held := (server_file(f, race_path) or { []u8{} }).bytestr()
	have := held.split('\n')
	mut lost := 0
	for want in ['a', 'peer', 'mine'] {
		if want !in have {
			lost++
		}
	}
	ok := got == 'null' && lost == 0
	return ok, '${f.scheme} append-race ${if ok {
		'ok'
	} else {
		'FAIL'
	}} class=${got} lost=${lost} held=${held.replace('\n', '|')}'
}

fn probes_left(f Form) []string {
	return cxnet.http_test_server_paths(f.srv_id).filter(it.contains('/.cx-probe-'))
}

// https://github.com/cx-home/cx-platform-net/issues/32 (DESIGN-32 S1, S6): a
// peer that ignores If-Match AND If-None-Match on PUT (stock nginx's dav)
// must not turn a conditional write into an overwrite — the carrier checks
// the condition itself just before the PUT. Three cells a form:
//   update-absent  update of an absent file (must-exist), on the ignoring
//                  peer: not-found, no file
//   excl-existing  exclusive write onto an existing file through the carrier
//                  seam (must-not-exist), on the ignoring peer: exists, the
//                  octets kept
//   append-race    a staged append race on a peer that HONOURS the headers
//                  (S6: an append needs one): 0 lines lost
fn test_io_carrier_http_conditions_ignoring_peer() {
	code.caps_set_list(['net']) or { panic(err) }
	code.caps_set_net_hosts(['127.0.0.1'])
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut lines := []string{}
	mut ok_n := 0
	for tls in [false, true] {
		f := cond_form(tls, cert, key, cxnet.HttpTestConfig{
			ignore_if_match:      true
			ignore_if_none_match: true
		}, tree())
		hf := cond_form(tls, cert, key, cxnet.HttpTestConfig{
			race_path:   race_path
			race_octets: 'peer\n'.bytes()
		}, race_tree())
		scheme := f.scheme
		b := f.bind
		mut c := f.carrier
		// update-absent
		{
			mut got := 'null'
			io_update(mut c, addr(f, '${root}/out/absent.csv'), b, 'id\n'.bytes(), '') or {
				got = class_of(err)
			}
			made := if _ := server_file(f, '${root}/out/absent.csv') { true } else { false }
			ok := got == cxnet.io_class_not_found && !made
			if ok {
				ok_n++
			}
			lines << '${scheme} update-absent ${if ok { 'ok' } else { 'FAIL' }} class=${got} created=${made}'
		}
		// excl-existing
		{
			mut got := 'null'
			c.write(addr(f, '${root}/in/orders-2.csv'), b, 'x'.bytes(), code.IoCond{
				kind: 'must-not-exist'
			}) or { got = class_of(err) }
			kept := (server_file(f, '${root}/in/orders-2.csv') or { []u8{} }).bytestr()
			ok := got == cxnet.io_class_exists && kept == 'id,qty\n3,4\n'
			if ok {
				ok_n++
			}
			lines << '${scheme} excl-existing ${if ok { 'ok' } else { 'FAIL' }} class=${got} kept=${kept.replace('\n', '|')}'
		}
		// append-race (honouring peer)
		{
			ok, line := append_race_cell(hf)
			if ok {
				ok_n++
			}
			lines << line
		}
		cxnet.http_test_server_stop(f.srv_id)
		cxnet.http_test_server_stop(hf.srv_id)
	}
	lines << 'CONDITIONS ${ok_n} of 6 (bar 6 of 6)'
	out := os.getenv_opt('IO_CARRIER_HTTP_CONDITIONS_OUT') or {
		os.join_path(os.temp_dir(), 'io_carrier_http_conditions.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert ok_n == 6, lines.join('\n')
}

// https://github.com/cx-home/cx-platform-net/issues/32 (DESIGN-32 S6): an
// append over http(s) is safe only on a peer that applies If-Match to a PUT,
// so the carrier proves the peer first. Two cells a form:
//   ignoring   the peer ignores If-Match / If-None-Match on PUT: the append is
//              refused (class unsupported), the file keeps its octets, and no
//              '.cx-probe-*' scratch file is left behind
//   honouring  the peer applies them: the append lands, and a staged race is
//              retried with 0 lines lost
fn test_io_carrier_http_append_proof() {
	code.caps_set_list(['net']) or { panic(err) }
	code.caps_set_net_hosts(['127.0.0.1'])
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut lines := []string{}
	mut ok_n := 0
	for tls in [false, true] {
		f := cond_form(tls, cert, key, cxnet.HttpTestConfig{
			ignore_if_match:      true
			ignore_if_none_match: true
		}, tree())
		hf := cond_form(tls, cert, key, cxnet.HttpTestConfig{
			race_path:   race_path
			race_octets: 'peer\n'.bytes()
		}, race_tree())
		scheme := f.scheme
		// ignoring
		{
			mut c := f.carrier
			mut got := 'null'
			c.append(addr(f, '${root}/log/a.log'), f.bind, 'two\n'.bytes()) or {
				got = class_of(err)
			}
			kept := (server_file(f, '${root}/log/a.log') or { []u8{} }).bytestr()
			left := probes_left(f)
			ok := got == cxnet.io_class_unsupported && kept == 'one\n' && left.len == 0
			if ok {
				ok_n++
			}
			lines << '${scheme} ignoring ${if ok { 'ok' } else { 'FAIL' }} class=${got} kept=${kept.replace('\n', '|')} probes-left=${left.len}'
		}
		// honouring
		{
			ok, line := append_race_cell(hf)
			left := probes_left(hf)
			okh := ok && left.len == 0
			if okh {
				ok_n++
			}
			lines << '${scheme} honouring ${line} probes-left=${left.len}'
		}
		cxnet.http_test_server_stop(f.srv_id)
		cxnet.http_test_server_stop(hf.srv_id)
	}
	lines << 'APPEND PROOF ${ok_n} of 4 (bar 4 of 4)'
	out := os.getenv_opt('IO_CARRIER_HTTP_APPEND_OUT') or {
		os.join_path(os.temp_dir(), 'io_carrier_http_append.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert ok_n == 4, lines.join('\n')
}
