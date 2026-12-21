module main

import os
import net
import cx
import code
import cxnet

// io_carrier_s3_test.v — DESIGN-2125 piece P4
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7447330629
// §3.4, §3.5, §4 row P4): io's s3:// carrier, graded on the two grids against
// the in-memory S3 object double booted HERE on 127.0.0.1
// (cxnet.s3_test_server_start; it checks every request's SigV4).
//
//   Grid S — 10 calls (read, write, update, append, stat, exists, remove,
//            rename, list-dir, make-dir) on s3:// = 10 cells: 9 answer the
//            value the same call answers on a local path; make-dir is not
//            carried on s3 (§3.4) and answers the class 'unsupported'
//            (CXER3412).
//   Grid E — missing file, no permission, read-only source, refused = 4
//            cells; each answers the ONE class of §3.5.
//
// `exists` and `update` are the dispatcher's compositions of §3.4 (stat; a
// write with cond must-exist / version=), written out as P1's dispatcher does
// them. The numbers land in IO_CARRIER_S3_OUT (a passing V test prints
// nothing); the test asserts 10 of 10 and 4 of 4, and that the double saw no
// request with a bad signature.
//
// The credential is bound the way io:bind binds it (§3.3): the access key id
// as the binding's user, the secret under `auth` as a [?secret] value, read by
// the carrier with code.io_binding_value at its effect point. The read-only
// source is a read-only account (a MinIO readonly policy: PUT answers 403
// AccessDenied while GET answers).

struct Cell {
	grid string
	call string
	ok   bool
	got  string
}

const payload_text = 'id,qty\n1,2\n'
const payload_bytes = [u8(0), 1, 2, 0xff, 0xfe, `\r`, `\n`, 0x80, `x`]

fn addr(path string) code.IoAddr {
	return code.IoAddr{
		scheme: 's3'
		host:   'drop'
		path:   path
	}
}

fn class_of(e IError) string {
	if e is code.IoFail {
		return e.class
	}
	return 'raw(${e.msg()})'
}

fn secret_node(text string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_secret__'
		items: [cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_of(text) })]
	})
}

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

fn obj(id int, key string) ?[]u8 {
	return cxnet.s3_test_server_object(id, 'drop/${key}')
}

fn grid_s(mut c code.IoCarrier, b code.IoBinding, id int) []Cell {
	mut out := []Cell{}
	// read — the whole object, octets unchanged (a text file and a binary one)
	{
		t := c.read(addr('/in/orders-1.csv'), b, 0, -1) or { err.msg().bytes() }
		bin := c.read(addr('/in/blob.bin'), b, 0, -1) or { []u8{} }
		part := c.read(addr('/in/orders-1.csv'), b, 3, 3) or { []u8{} }
		out << Cell{'S', 'read', t.bytestr() == payload_text && bin == payload_bytes
			&& part.bytestr() == 'qty', '${t.bytestr()}|${bin.len}|${part.bytestr()}'}
	}
	// write — create, then replace; a reader sees the whole new object
	{
		mut ok := true
		mut got := ''
		c.write(addr('/out/new.bin'), b, payload_bytes, code.IoCond{}) or {
			ok = false
			got = 'create: ${err.msg()}'
		}
		e := c.write(addr('/out/new.bin'), b, 'second'.bytes(), code.IoCond{}) or {
			ok = false
			got += ' replace: ${err.msg()}'
			code.IoEntry{}
		}
		mut excl := ''
		c.write(addr('/out/new.bin'), b, 'third'.bytes(), code.IoCond{ kind: 'must-not-exist' }) or {
			excl = class_of(err)
		}
		s := obj(id, 'out/new.bin') or { []u8{} }
		ok = ok && s.bytestr() == 'second' && e.size == 6 && e.version != ''
			&& excl == cxnet.io_class_exists
		out << Cell{'S', 'write', ok, if got != '' {
			got
		} else {
			'${s.bytestr()} ${e} excl=${excl}'
		}}
	}
	// update — replace an existing object at the version stat answered; a
	// stale version is E_IO_CHANGED and an absent object is not-found
	{
		mut ok := true
		mut got := ''
		a := addr('/in/orders-2.csv')
		st := c.stat(a, b) or {
			ok = false
			got = 'stat: ${err.msg()}'
			code.IoEntry{}
		}
		io_update(mut c, a, b, 'id,qty\n3,5\n'.bytes(), st.version) or {
			ok = false
			got += ' update: ${err.msg()}'
		}
		s := obj(id, 'in/orders-2.csv') or { []u8{} }
		ok = ok && s.bytestr() == 'id,qty\n3,5\n'
		mut stale := ''
		io_update(mut c, a, b, 'lost\n'.bytes(), st.version + 'x') or { stale = class_of(err) }
		mut absent := ''
		io_update(mut c, addr('/in/none.csv'), b, 'x'.bytes(), '') or { absent = class_of(err) }
		ok = ok && stale == cxnet.io_class_changed && absent == cxnet.io_class_not_found
		s2 := obj(id, 'in/orders-2.csv') or { []u8{} }
		ok = ok && s2.bytestr() == 'id,qty\n3,5\n'
		out << Cell{'S', 'update', ok, '${got} stale=${stale} absent=${absent}'}
	}
	// append — at the end of an existing object, and a new one
	{
		mut ok := true
		mut got := ''
		c.append(addr('/log/a.log'), b, 'two\n'.bytes()) or {
			ok = false
			got = err.msg()
		}
		c.append(addr('/log/new.log'), b, 'first\n'.bytes()) or {
			ok = false
			got += ' new: ${err.msg()}'
		}
		s := obj(id, 'log/a.log') or { []u8{} }
		n := obj(id, 'log/new.log') or { []u8{} }
		ok = ok && s.bytestr() == 'one\ntwo\n' && n.bytestr() == 'first\n'
		out << Cell{'S', 'append', ok, if got != '' { got } else { s.bytestr() }}
	}
	// stat — one entry with a version; a key prefix is a directory
	{
		e := c.stat(addr('/in/orders-1.csv'), b) or {
			code.IoEntry{
				name: err.msg()
			}
		}
		d := c.stat(addr('/in'), b) or { code.IoEntry{} }
		out << Cell{'S', 'stat', e.kind == 'file' && e.size == payload_text.len && e.version != ''
			&& e.name == 'orders-1.csv' && e.modified != '' && d.kind == 'directory', '${e} dir=${d.kind}'}
	}
	{
		y := io_exists(mut c, addr('/in/orders-1.csv'), b) or { false }
		n := io_exists(mut c, addr('/in/none.csv'), b) or { true }
		out << Cell{'S', 'exists', y && !n, '${y} ${n}'}
	}
	// remove — one object; absent → not-found
	{
		mut ok := true
		mut got := ''
		c.remove(addr('/tmp/gone.txt'), b) or {
			ok = false
			got = err.msg()
		}
		mut again := ''
		c.remove(addr('/tmp/gone.txt'), b) or { again = class_of(err) }
		ok = ok && obj(id, 'tmp/gone.txt') == none && again == cxnet.io_class_not_found
		out << Cell{'S', 'remove', ok, '${got} again=${again}'}
	}
	// rename — copy + delete; onto an existing object it replaces it
	{
		mut ok := true
		mut got := ''
		c.rename(addr('/tmp/from.txt'), addr('/archive/to.txt'), b) or {
			ok = false
			got = err.msg()
		}
		c.rename(addr('/tmp/over.txt'), addr('/archive/to.txt'), b) or {
			ok = false
			got += ' over: ${err.msg()}'
		}
		mut absent := ''
		c.rename(addr('/tmp/none.txt'), addr('/archive/x.txt'), b) or { absent = class_of(err) }
		s := obj(id, 'archive/to.txt') or { []u8{} }
		ok = ok && s.bytestr() == 'over\n' && obj(id, 'tmp/from.txt') == none
			&& obj(id, 'tmp/over.txt') == none && absent == cxnet.io_class_not_found
		out << Cell{'S', 'rename', ok, if got != '' {
			got
		} else {
			'${s.bytestr()} absent=${absent}'
		}}
	}
	// list-dir — the members of one prefix: objects and sub-prefixes; the
	// double pages at 2 keys, so the listing crosses pages
	{
		es := c.list(addr('/archive'), b) or {
			[code.IoEntry{
				name: err.msg()
			}]
		}
		mut names := es.map(it.name)
		names.sort()
		mut kinds := map[string]string{}
		for e in es {
			kinds[e.name] = e.kind
		}
		ok := names == ['b1.csv', 'b2.csv', 'old.csv', 'sub', 'to.txt']
			&& kinds['sub'] == 'directory' && kinds['old.csv'] == 'file'
		out << Cell{'S', 'list-dir', ok, '${names} ${kinds}'}
	}
	// make-dir — not carried on s3 (§3.4): the class 'unsupported' (CXER3412)
	{
		mut got := ''
		c.mkdir(addr('/made'), b) or { got = class_of(err) }
		out << Cell{'S', 'make-dir', got == cxnet.io_class_unsupported, got}
	}
	return out
}

fn grid_e(mut c code.IoCarrier, b code.IoBinding, ro code.IoBinding, closed_port int) []Cell {
	mut out := []Cell{}
	mut missing := ''
	c.read(addr('/in/none.csv'), b, 0, -1) or { missing = class_of(err) }
	out << Cell{'E', 'missing', missing == cxnet.io_class_not_found, missing}
	mut denied := ''
	c.read(addr('/secret/keys.txt'), b, 0, -1) or { denied = class_of(err) }
	out << Cell{'E', 'no-permission', denied == cxnet.io_class_permission, denied}
	mut rocls := ''
	c.write(addr('/ro/x.csv'), ro, 'x'.bytes(), code.IoCond{}) or { rocls = class_of(err) }
	out << Cell{'E', 'read-only', rocls == cxnet.io_class_read_only, rocls}
	mut refused := ''
	rb := code.IoBinding{
		...b
		endpoint: 'http://127.0.0.1:${closed_port}'
	}
	c.read(addr('/in/orders-1.csv'), rb, 0, -1) or { refused = class_of(err) }
	out << Cell{'E', 'refused', refused == cxnet.io_class_unreachable, refused}
	return out
}

fn closed_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	p := (l.addr() or { panic(err) }).port() or { panic(err) }
	l.close() or {}
	return int(p)
}

fn seed() map[string]cxnet.S3TestObject {
	mut o := map[string]cxnet.S3TestObject{}
	t := i64(1789376400)
	for k, v in {
		'in/orders-1.csv':   payload_text.bytes()
		'in/orders-2.csv':   'id,qty\n3,4\n'.bytes()
		'in/blob.bin':       payload_bytes.clone()
		'log/a.log':         'one\n'.bytes()
		'tmp/gone.txt':      'bye\n'.bytes()
		'tmp/from.txt':      'from\n'.bytes()
		'tmp/over.txt':      'over\n'.bytes()
		'archive/old.csv':   'old\n'.bytes()
		'archive/b1.csv':    'b1\n'.bytes()
		'archive/b2.csv':    'b2\n'.bytes()
		'archive/sub/x.txt': 'x\n'.bytes()
		'secret/keys.txt':   'k\n'.bytes()
		'ro/held.csv':       'held\n'.bytes()
	} {
		o['drop/${k}'] = cxnet.S3TestObject{
			data:     v
			modified: t
		}
	}
	return o
}

fn test_s3_carrier_grids() {
	code.caps_set_all()
	srv := cxnet.s3_test_server_start(cxnet.S3TestConfig{
		users:    [
			cxnet.S3TestUser{
				access: 'AKIARW'
				secret: 'rw-secret/key+1'
			},
			cxnet.S3TestUser{
				access:    'AKIARO'
				secret:    'ro-secret'
				read_only: true
			},
		]
		buckets:  ['drop']
		denied:   ['drop/secret/keys.txt']
		max_keys: 2
	}, seed()) or { panic(err) }
	endpoint := 'http://127.0.0.1:${srv.port}'
	b := code.IoBinding{
		prefix:   's3://drop/'
		user:     'AKIARW'
		auth:     'bound'
		region:   'us-east-1'
		endpoint: endpoint
	}
	code.io_bind(b)
	code.io_bind_secret(b.prefix, 'auth', secret_node('rw-secret/key+1'))
	ro := code.IoBinding{
		prefix:   's3://drop/ro/'
		user:     'AKIARO'
		auth:     'bound'
		region:   'us-east-1'
		endpoint: endpoint
	}
	code.io_bind(ro)
	code.io_bind_secret(ro.prefix, 'auth', secret_node('ro-secret'))
	mut c := code.IoCarrier(cxnet.new_s3_io_carrier())
	mut cells := grid_s(mut c, b, srv.id)
	cells << grid_e(mut c, b, ro, closed_port())
	_, bad := cxnet.s3_test_server_counts(srv.id)
	cxnet.s3_test_server_stop(srv.id)
	mut lines := []string{}
	mut s_ok := 0
	mut e_ok := 0
	mut s_n := 0
	mut e_n := 0
	for x in cells {
		if x.grid == 'S' {
			s_n++
			if x.ok {
				s_ok++
			}
		} else {
			e_n++
			if x.ok {
				e_ok++
			}
		}
		lines << '${x.grid} s3 ${x.call} ${if x.ok { 'PASS' } else { 'FAIL' }} ${x.got}'
	}
	lines << 'GRID S s3 ${s_ok} of ${s_n}'
	lines << 'GRID E s3 ${e_ok} of ${e_n}'
	lines << 'BAD SIGNATURES ${bad}'
	out := os.getenv_opt('IO_CARRIER_S3_OUT') or { '/tmp/io_carrier_s3_grid.txt' }
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert s_n == 10
	assert e_n == 4
	assert bad == 0
	assert s_ok == 10, lines.join('\n')
	assert e_ok == 4, lines.join('\n')
}

// With no binding, the AWS_* environment chain the store reads answers
// (DESIGN-2125 §3.3): access key, secret, region and a path-style endpoint.
// With neither a binding nor the chain, the class 'unbound'.
fn test_s3_carrier_env_chain() {
	code.caps_set_all()
	srv := cxnet.s3_test_server_start(cxnet.S3TestConfig{
		users:   [cxnet.S3TestUser{
			access: 'AKIAENV'
			secret: 'env-secret'
		}]
		buckets: ['drop']
	}, seed()) or { panic(err) }
	defer {
		cxnet.s3_test_server_stop(srv.id)
	}
	mut c := code.IoCarrier(cxnet.new_s3_io_carrier())
	none_bound := code.IoBinding{}
	for k in ['AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_REGION', 'AWS_DEFAULT_REGION',
		'AWS_S3_ENDPOINT', 'AWS_ENDPOINT_URL_S3', 'AWS_ENDPOINT_URL'] {
		os.unsetenv(k)
	}
	mut unbound := ''
	c.read(addr('/in/orders-1.csv'), none_bound, 0, -1) or { unbound = class_of(err) }
	assert unbound == cxnet.io_class_unbound, unbound
	os.setenv('AWS_ACCESS_KEY_ID', 'AKIAENV', true)
	os.setenv('AWS_SECRET_ACCESS_KEY', 'env-secret', true)
	os.setenv('AWS_REGION', 'us-east-1', true)
	os.setenv('AWS_ENDPOINT_URL', 'http://127.0.0.1:${srv.port}', true)
	t := c.read(addr('/in/orders-1.csv'), none_bound, 0, -1) or { err.msg().bytes() }
	assert t.bytestr() == payload_text, t.bytestr()
	os.setenv('AWS_SECRET_ACCESS_KEY', 'wrong', true)
	mut bad := ''
	c.read(addr('/in/orders-1.csv'), none_bound, 0, -1) or { bad = class_of(err) }
	assert bad == cxnet.io_class_auth, bad
	for k in ['AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_REGION', 'AWS_ENDPOINT_URL'] {
		os.unsetenv(k)
	}
}
