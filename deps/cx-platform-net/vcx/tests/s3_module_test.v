module main

import cx
import code
import cxnet
import xap as _

// s3_module_test.v — DESIGN-2125 piece P4
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7447330629
// §3.1, §4 row P4): cx-platform/s3, the third instantiation of
// file_surface.md, loads (`[?lib 'cx-platform/s3']` answered CXER0213 before
// it) and its seven verbs run against the in-memory S3 double booted HERE on
// 127.0.0.1 — the same carrier io's s3:// addresses run. The credential is
// bound once for the root as io:bind binds it; the session holds none.

const payload_text = 'id,qty\n1,2\n'

fn secret_node(text string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_secret__'
		items: [cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_of(text) })]
	})
}

fn run(body string) cx.Node {
	src := "[?lib 'cx-platform/s3']\n[?let [= \$s [\$s3:open 's3://drop']]\n  ${body}]"
	prog := cx.parse_program(src) or { panic('parse: ${err}\n${src}') }
	mut env := code.new_env()
	return code.eval(prog.body, mut env) or { panic('eval: ${err}\n${src}') }
}

fn el_name(n cx.Node) string {
	if n.is_element() {
		return n.element().name
	}
	return if n.is_null() { 'null' } else { 'scalar' }
}

fn attr(n cx.Node, name string) string {
	if !n.is_element() {
		return ''
	}
	return code.http_attr(n.element(), name) or { '' }
}

fn err_code(n cx.Node) string {
	if el_name(n) != 'err' {
		return ''
	}
	return attr(n, 'code').all_after('cx-err:')
}

fn children(n cx.Node) []cx.Node {
	if !n.is_element() {
		return []
	}
	return n.element().items.filter(it.is_element())
}

fn seed() map[string]cxnet.S3TestObject {
	mut o := map[string]cxnet.S3TestObject{}
	for k, v in {
		'in/orders-1.csv':   payload_text.bytes()
		'in/orders-2.csv':   'id,qty\n3,4\n'.bytes()
		'archive/old.csv':   'old\n'.bytes()
		'archive/sub/x.txt': 'x\n'.bytes()
	} {
		o['drop/${k}'] = cxnet.S3TestObject{
			data:     v
			modified: 1789376400
		}
	}
	return o
}

fn test_s3_module_seven_verbs() {
	code.caps_set_all()
	srv := cxnet.s3_test_server_start(cxnet.S3TestConfig{
		users:   [cxnet.S3TestUser{
			access: 'AKIAMOD'
			secret: 'mod-secret'
		}]
		buckets: ['drop']
	}, seed()) or { panic(err) }
	defer {
		cxnet.s3_test_server_stop(srv.id)
	}
	b := code.IoBinding{
		prefix:   's3://drop/'
		user:     'AKIAMOD'
		auth:     'bound'
		region:   'us-east-1'
		endpoint: 'http://127.0.0.1:${srv.port}'
	}
	code.io_bind(b)
	code.io_bind_secret(b.prefix, 'auth', secret_node('mod-secret'))

	// the module loads, and open answers a session holding only the root
	s := run('\$s')
	assert el_name(s) == 'session', 'open: ${s}'
	assert attr(s, 'root') == 's3://drop'

	// list — one prefix, complete, a sub-prefix is a :dir
	l := run("[\$s3:list \$s 'archive']")
	assert el_name(l) == 'listing', 'list: ${l}'
	mut names := children(l).map(attr(it, 'name'))
	names.sort()
	assert names == ['old.csv', 'sub'], 'list names: ${names}'
	assert attr(l, 'complete') == 'true'

	// stat — the entry, with its version
	st := run("[\$s3:stat \$s 'in/orders-1.csv']")
	assert el_name(st) == 'entry', 'stat: ${st}'
	assert attr(st, 'kind') == 'file'
	assert attr(st, 'size') == '11'
	assert attr(st, 'version') != ''

	// get — the octets
	g := run("[\$s3:get \$s 'in/orders-1.csv']")
	assert el_name(g) == 'transfer', 'get: ${g}'
	assert attr(g, 'size') == '11'

	// put — a new object; an existing key is CXER3403 (never replaced implicitly)
	p := run("[\$s3:put \$s 'out/new.csv' [\$bytes-from-string-utf8 'a,b\\n']]")
	assert el_name(p) == 'transfer', 'put: ${p}'
	held := cxnet.s3_test_server_object(srv.id, 'drop/out/new.csv') or { []u8{} }
	assert held.bytestr() == 'a,b\n'
	p2 := run("[\$s3:put \$s 'out/new.csv' [\$bytes-from-string-utf8 'again']]")
	assert err_code(p2) == 'CXER3403', 'put again: ${p2}'

	// rename — copy + delete
	r := run("[\$s3:rename \$s 'out/new.csv' 'archive/new.csv']")
	assert el_name(r) == 'entry', 'rename: ${r}'
	assert cxnet.s3_test_server_object(srv.id, 'drop/out/new.csv') == none
	moved := cxnet.s3_test_server_object(srv.id, 'drop/archive/new.csv') or { []u8{} }
	assert moved.bytestr() == 'a,b\n'

	// delete — one object; absent is CXER3401, never swallowed
	d := run("[\$s3:delete \$s 'in/orders-2.csv']")
	assert el_name(d) == 'null', 'delete: ${d}'
	d2 := run("[\$s3:delete \$s 'in/orders-2.csv']")
	assert err_code(d2) == 'CXER3401', 'delete again: ${d2}'

	// mkdir — not carried on s3
	m := run("[\$s3:mkdir \$s 'made']")
	assert err_code(m) == 'CXER3412', 'mkdir: ${m}'

	// nothing resolves outside the root
	e := run("[\$s3:stat \$s '../other/x']")
	assert err_code(e) == 'CXER3422', 'escape: ${e}'
}
