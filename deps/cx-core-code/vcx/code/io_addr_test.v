module code

import cx

// io_addr_test.v — the address seam of cx-stdlib/io
// (https://github.com/cx-home/cx-private/issues/2125, DESIGN-2125 §3.1–3.5).

fn test_io_is_address_closed_set() {
	for s in ['file:///tmp/x', 'http://h/x', 'https://h/x', 'ftp://h/x', 'ftps://h/x',
		'sftp://h/x', 's3://bucket/key'] {
		assert io_is_address(s), s
	}
	// anything else is a local path exactly as before
	for s in ['./http://x', 'http:/x', 'gopher://h/x', 'x', '/tmp/a://b', 'HTTP://h/x', '', '://x'] {
		assert !io_is_address(s), s
	}
}

fn test_io_addr_parse_forms() {
	a, u := io_addr_parse('sftp://alice@Drop.Example.com:2222/srv/in/a%20b.csv')!
	assert a.scheme == 'sftp'
	assert a.host == 'drop.example.com'
	assert a.port == 2222
	assert a.path == '/srv/in/a b.csv'
	assert u == 'alice'
	f, _ := io_addr_parse('file:///tmp/x.cx')!
	assert f.scheme == 'file' && f.host == '' && f.path == '/tmp/x.cx'
	l, _ := io_addr_parse('file://localhost/tmp/y')!
	assert l.host == '' && l.path == '/tmp/y'
	s, _ := io_addr_parse('s3://bucket/dir/key.bin')!
	assert s.host == 'bucket' && s.path == '/dir/key.bin' && s.port == 0
	h, _ := io_addr_parse('http://[::1]:8080/x?q=1#f')!
	assert h.host == '::1' && h.port == 8080 && h.path == '/x'
	assert io_addr_string(h) == 'http://[::1]:8080/x'
	r, _ := io_addr_parse('https://example.com')!
	assert r.path == '/'
}

fn test_io_addr_password_refused() {
	io_addr_parse('ftp://bob:secret@h/x') or {
		assert err is IoFail
		f := err as IoFail
		assert f.class == 'auth'
		assert f.cause == 'CXER6310'
		assert !f.message.contains('secret')
		e := io_fail_err('read-file', 'ftp://h/x', err)
		assert err_code_of(e) == 'cx-err:CXER6310'
		return
	}
	assert false, 'a password in an address must be refused'
}

fn test_io_addr_malformed() {
	for s in ['http:///x', 'sftp://h:99999/x', 'ftp://h:12a/x', 'file://otherhost/x'] {
		io_addr_parse(s) or {
			f := err as IoFail
			assert f.class == 'unsupported', s
			continue
		}
		assert false, 'must refuse ${s}'
	}
}

fn test_io_class_codes() {
	assert io_test_code('not-found') == 'CXER3401 E_IO_NOT_FOUND'
	assert io_test_code('unsupported') == 'CXER3412 E_IO_UNSUPPORTED'
	assert io_test_code('read-only') == 'CXER3415 E_IO_READ_ONLY'
	assert io_test_code('unreachable') == 'CXER3416 E_IO_UNREACHABLE'
	assert io_test_code('changed') == 'CXER3417 E_IO_CHANGED'
	assert io_test_code('not-empty') == 'CXER3423 E_IO_NOT_EMPTY'
	// every class of the closed set maps to a code; only 'os' is the fallback
	for c in io_fail_classes {
		ccode, _ := io_class_code(c)
		if c != 'os' {
			assert ccode != 'CXER3414', c
		}
	}
	e := io_fail_err('read-file', 'sftp://h/x', IoFail{
		class:   'not-found'
		cause:   'CXER6708'
		message: 'no such file'
	})
	assert err_code_of(e) == 'cx-err:CXER3401'
	assert io_test_attr(e, 'cause') == 'CXER6708'
}

fn test_io_binding_prefix() {
	io_bind(IoBinding{ prefix: 'sftp://h/srv/in', auth: 'a1' })
	io_bind(IoBinding{ prefix: 'sftp://h/srv/in/deep/', auth: 'a2' })
	assert (io_binding_for('sftp://h/srv/in/x') or { IoBinding{} }).auth == 'a1'
	assert (io_binding_for('sftp://h/srv/in/deep/x') or { IoBinding{} }).auth == 'a2'
	assert io_binding_for('sftp://h/srv/inbox/x') == none
	io_bind(IoBinding{ prefix: 'sftp://h/srv/in', auth: 'a3' })
	assert (io_binding_for('sftp://h/srv/in/x') or { IoBinding{} }).auth == 'a3'
}

fn io_test_secret(text string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  secret_marker_name
		items: [cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_of(text) })]
	})
}

// seam ruling 1: a carrier reads a bound credential with the consuming read,
// the binding itself carries no credential, and a miss is the 'unbound' class.
fn test_io_binding_value_consuming_read() {
	prefix := 'sftp://hv/srv/'
	io_bind_forget(prefix)
	io_bind_secret(prefix, 'auth', io_test_secret('s3cr3t-value'))
	io_bind(IoBinding{
		prefix: prefix
		auth:   'bound'
		rows:   {
			'known-hosts': 'hv 22 ssh-rsa SHA256:abc'
		}
	})
	b := io_binding_for('sftp://hv/srv/x') or { IoBinding{} }
	assert io_binding_value(b, 'auth')! == 's3cr3t-value'
	assert io_binding_value(b, 'known-hosts')! == 'hv 22 ssh-rsa SHA256:abc'
	// a bare word under [?secret] is a text node: the same credential
	io_bind_secret(prefix, 'passphrase', cx.mk_element(cx.Element{
		name:  secret_marker_name
		items: [cx.mk_text_node(cx.TextNode{ value: 'bare-word' })]
	}))
	assert io_binding_value(b, 'passphrase')! == 'bare-word'
	g_io_binding_secrets.delete(io_binding_value_key(prefix, 'passphrase'))
	assert io_binding_has(b, 'auth')
	assert !io_binding_has(b, 'passphrase')
	assert !'${b}'.contains('s3cr3t-value')
	mut class := ''
	mut msg := ''
	io_binding_value(b, 'passphrase') or {
		if err is IoFail {
			class = err.class
		}
		msg = err.msg()
		''
	}
	assert class == 'unbound'
	assert !msg.contains('s3cr3t-value')
	// a credential key never reads from the binding's plain rows
	io_bind(IoBinding{
		prefix: 'ftp://hp/in/'
		rows:   {
			'auth': 'bare'
		}
	})
	bp := io_binding_for('ftp://hp/in/x') or { IoBinding{} }
	assert !io_binding_has(bp, 'auth')
	// no binding at all
	mut c2 := ''
	io_binding_value(IoBinding{}, 'auth') or {
		if err is IoFail {
			c2 = err.class
		}
		''
	}
	assert c2 == 'unbound'
}

// a re-bind drops the earlier binding's kept values
fn test_io_bind_forget_drops_kept_values() {
	prefix := 's3://bucket-f/'
	io_bind_secret(prefix, 'secret', io_test_secret('old-key'))
	io_bind(IoBinding{ prefix: prefix })
	b := io_binding_for('s3://bucket-f/k') or { IoBinding{} }
	assert io_binding_value(b, 'secret')! == 'old-key'
	io_bind_forget(prefix)
	assert !io_binding_has(b, 'secret')
	// a neighbour prefix is untouched
	io_bind_secret('s3://bucket-f2/', 'secret', io_test_secret('other'))
	io_bind_forget(prefix)
	io_bind(IoBinding{ prefix: 's3://bucket-f2/' })
	b2 := io_binding_for('s3://bucket-f2/k') or { IoBinding{} }
	assert io_binding_value(b2, 'secret')! == 'other'
}

fn io_test_attr(n cx.Node, name string) string {
	for a in n.element().attrs {
		if a.name == name && a.value.is_string() {
			return a.value.string_value()
		}
	}
	return ''
}

fn io_test_code(class string) string {
	c, n := io_class_code(class)
	return '${c} ${n}'
}
