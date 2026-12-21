module store

// audit_emit_layer_213d_test.v — https://github.com/cx-home/cx-platform-store/issues/213 piece D (the
// audit layer, DESIGN-213): `[$audit-emit-bound $record $opts $padded]` makes emit's shape check
// itself, so the plain bound emit is ONE native call at the top of `emit`, ahead of its cx body
// (a--refuse's frame, the record passed twice, the ?match / map-size glue: ~33 K of the layer's
// ~43.5 K instructions an emit on mem://, ps213-p4a's read of 12-17).
// Red: the three-argument call answers null (emit then pays the cx body as today).
// It answers the receipt only where emit's body would append: a record the native shape
// check (with the registry's padded rows) accepts, empty opts, a bound held journal, the switch on.
// Anything else answers null and emit's body runs unchanged, so a refused record gets the
// same finding under the same code, and nothing is appended.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import testenv

fn ael_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn ael_rec(module_name string, decision string, detail string) cx.Node {
	return (cx.parse("[audit module='${module_name}' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=${decision} at='2026-12-17T04:00:00.000001Z' [detail [${detail} gateway='order-events' attempts=1]]]") or {
		panic('parse audit')
	}).elements[0]
}

fn ael_padded() cx.Node {
	return cx.mk_map([cx.mk_entry('connector', cx.mk_string(' outbound ')),
		cx.mk_entry('sso', cx.mk_string(' login logout '))])
}

fn ael_attr(r cx.Node, name string) string {
	for a in r.element().attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return '<none>'
}

fn ael_head_seq(j cx.Node) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('cx:audit')]) or { cx.mk_null() }
	return render_canonical(h)
}

fn ael_store(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

fn ael_bind(j cx.Node) {
	b := audit_bind_install([j, cx.mk_string('tenant-17'), cx.mk_string('cx:audit')])
	assert !is_err_value(b), render_canonical(b)
}

fn test_the_bound_emit_takes_its_shape_check_213d() {
	was := g_audit_213_d
	defer {
		g_audit_213_d = was
	}
	g_audit_213_d = true
	// the one-argument form (today's) and the three-argument form append the same entry
	// and answer the same receipt, on two journals
	j1 := ael_open('mem://ael-213d-one')
	ael_bind(j1)
	r1 := audit_emit_bound_fast([ael_rec('connector', ':announced', 'outbound')])
	audit_bind_release()
	j3 := ael_open('mem://ael-213d-three')
	ael_bind(j3)
	r3 := audit_emit_bound_fast([ael_rec('connector', ':announced', 'outbound'),
		cx.mk_empty_map(), ael_padded()])
	assert r3.is_element() && r3.element().name == 'audit-receipt', 'the three-argument form answered ${render_canonical(r3)}, not a receipt'
	for a in ['bound', 'stream', 'tenant', 'seq', 'at'] {
		assert ael_attr(r1, a) == ael_attr(r3, a), '${a}: ${ael_attr(r1, a)} against ${ael_attr(r3, a)}'
	}
	assert ael_attr(r3, 'seq') == '1'
	assert ael_attr(r3, 'hash').len > 0
	p1, _ := jrn_run_payload_at(ael_store(j1), 'tenant-17', 'cx:audit', 1) or {
		panic('no entry 1 (one)')
	}
	p3, _ := jrn_run_payload_at(ael_store(j3), 'tenant-17', 'cx:audit', 1) or {
		panic('no entry 1 (three)')
	}
	assert p1 == p3, 'the stored payloads differ'
	// emit's body answers these: null, and the chain does not move
	before := ael_head_seq(j3)
	refused := {
		'a detail outside the module row':   [ael_rec('connector', ':announced', 'inbound'),
			cx.mk_empty_map(), ael_padded()]
		'a decision outside the closed five': [ael_rec('connector', ':maybe', 'outbound'),
			cx.mk_empty_map(), ael_padded()]
		'an unregistered module':            [ael_rec('nobody', ':announced', 'outbound'),
			cx.mk_empty_map(), ael_padded()]
		'an opt':                            [ael_rec('connector', ':announced', 'outbound'),
			cx.mk_map([cx.mk_entry('now', cx.mk_string('2026-12-17T04:00:00Z'))]), ael_padded()]
		'opts that are not a map':           [ael_rec('connector', ':announced', 'outbound'),
			cx.mk_string(''), ael_padded()]
		'no registry':                       [ael_rec('connector', ':announced', 'outbound'),
			cx.mk_empty_map(), cx.mk_null()]
	}
	for what, args in refused {
		r := audit_emit_bound_fast(args)
		assert r.is_null(), '${what}: answered ${render_canonical(r)}, not null'
	}
	assert ael_head_seq(j3) == before, 'a refused record moved the chain'
	// the switch: CX_STORE_213_D=0 sends every emit through the cx body, as before the piece
	g_audit_213_d = false
	off := audit_emit_bound_fast([ael_rec('connector', ':announced', 'outbound'), cx.mk_empty_map(),
		ael_padded()])
	assert off.is_null(), 'switched off: answered ${render_canonical(off)}'
	assert ael_head_seq(j3) == before
	audit_bind_release()
	// unbound: null (emit's body writes the fallback line)
	g_audit_213_d = true
	ub := audit_emit_bound_fast([ael_rec('connector', ':announced', 'outbound'), cx.mk_empty_map(),
		ael_padded()])
	assert ub.is_null(), 'unbound: answered ${render_canonical(ub)}'
	journal_stdlib_builtin('journal-close', [j1]) or { cx.mk_null() }
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_null() }
	println('audit-emit-layer 213d: the three-argument bound emit appends what the one-argument form does; ${refused.len} refusals answer null')
}

// ── https://github.com/cx-home/cx-core-code/issues/474: emit as a native-first def ──────────
// `audit-emit-bound` is in ring2_first_register, so the core calls it ahead of emit's frame and
// answers a non-null result; a null runs emit's body unchanged. Every case below must read the
// same with the core's mechanism on and switched off (ael_first_off): the plain bound emit, an
// opt, unbound (the fallback line), a refused record (a--check's finding and code), a detail
// outside the module row, CX_STORE_213_D=0, and the program run with no --allow-write. The
// journal's head after them is seq 2: no case appends twice.

// ael_first_off — the core's switch for the native-first call (pc474/s1 names it)
const ael_first_off = 'CX_NATIVE_FIRST=0'

fn ael_emit_rec(subject string, decision string, detail string) string {
	return "[audit module=connector action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='${subject}' decision=${decision} at='2026-12-17T04:00:00.000001Z' [detail [${detail} gateway='order-events' attempts=1]]]"
}

fn ael_show(tag string, v string) string {
	return '      [= \$w${tag} [\$env:write-line [?str "${tag} {[?match \$${v} [case [err] [?str "ERR {\$${v}@code}"]] [else [\$format-canonical \$${v}]]]}"]]]\n'
}

fn ael_program() string {
	mut p := '[?lib "cx-platform/audit" as=audit]\n[?lib "cx-platform/journal"]\n[?lib "cx-stdlib/env"]\n'
	p += '[?let [= \$u0 [\$audit:unbind]]\n'
	p += '      [= \$a0 [\$audit:emit ${ael_emit_rec('cx.orders.1', ':announced', 'outbound')}]]\n'
	p += ael_show('UNBOUND', 'a0')
	p += '      [= \$j [\$journal:open "mem://ael474" "tenant-17"]]\n'
	p += '      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	p += '      [= \$a1 [\$audit:emit ${ael_emit_rec('cx.orders.2', ':announced', 'outbound')}]]\n'
	p += ael_show('PLAIN', 'a1')
	p += '      [= \$a2 [\$audit:emit ${ael_emit_rec('cx.orders.3', ':announced', 'outbound')} {now: "2026-12-17T04:00:00Z"}]]\n'
	p += ael_show('OPTS', 'a2')
	p += '      [= \$a3 [\$audit:emit ${ael_emit_rec('cx.orders.4', ':maybe', 'outbound')}]]\n'
	p += ael_show('REFUSED', 'a3')
	p += '      [= \$a4 [\$audit:emit ${ael_emit_rec('cx.orders.5', ':announced', 'inbound')}]]\n'
	p += ael_show('DETAIL', 'a4')
	p += '      [= \$h [\$journal:head \$j "cx:audit"]]\n'
	p += '      [= \$hs [?match \$h [case [err] "ERR"] [else [\$string \$h@seq]]]]\n'
	p += '  [\$env:write-line [?str "HEAD {\$hs}"]]]\n'
	return p
}

fn ael_run(dir string, env string, flags string) string {
	r := os.execute('cd "${dir}" && ${env} CX_NATIVE=0 "${testenv.cx_bin()}" ${flags} p.cx 2>&1')
	assert r.exit_code == 0, '${env} ${flags}: rc ${r.exit_code}: ${r.output#[-2000..]}'
	return r.output
}

fn test_emit_reads_the_same_with_the_native_first_call_on_and_off_474() {
	dir := os.join_path(os.temp_dir(), 'ael474-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), ael_program()) or { panic(err) }
	runs := [
		['', '--allow-all'],
		['', '--allow-read'],
		['', ''],
		['CX_STORE_213_D=0', '--allow-all'],
	]
	for r in runs {
		on := ael_run(dir, r[0], r[1])
		off := ael_run(dir, '${r[0]} ${ael_first_off}', r[1])
		what := '`${r[0]} ${r[1]}`'
		assert on == off, '${what}: on and off differ\nON\n${on}\nOFF\n${off}'
		assert on.contains('UNBOUND [audit-receipt bound=false'), '${what}: ${on}'
		assert on.contains('PLAIN [audit-receipt bound=true') && on.contains(' seq=1 '), '${what}: ${on}'
		assert on.contains('OPTS [audit-receipt bound=true') && on.contains(' seq=2 '), '${what}: ${on}'
		assert on.contains('REFUSED ERR cx-err:CXER6203'), '${what}: ${on}'
		assert on.contains('DETAIL ERR cx-err:CXER6201'), '${what}: ${on}'
		assert on.contains('HEAD 2\n'), '${what}: a case appended twice or not at all: ${on}'
	}
	println('audit-emit-layer 474: ${runs.len} runs read the same with the native-first call on and off')
}
