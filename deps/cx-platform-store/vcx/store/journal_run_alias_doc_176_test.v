module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// cx-platform-store#176 S2 (RULING DECIDE-1 01:47 ET 12-10 (1)): verify checks an entry
// document found at a stream's entry alias even when the run holds that seq, and reports a
// failing one as the chain's failure at that seq. A laned entry has no entry alias, so the
// forged document of conformance/platform/journal.cxd journal-063 / -064 / -066 and
// audit.cxd audit-111 / -112 / -114 was never read: verify answered valid=true (red with the
// lane on, green with CX_JRN_RUN=0).

fn jt_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jt_append(j cx.Node, ev string, stream string) {
	mut kv := [cx.mk_entry('actor', cx.mk_string('u')), cx.mk_entry('authority', cx.mk_string('g'))]
	if stream != '' {
		kv << cx.mk_entry('stream', cx.mk_string(stream))
	}
	e := (cx.parse(ev) or { panic('parse') }).elements[0]
	r := journal_stdlib_builtin('journal-append', [j, e, cx.mk_map(kv)]) or { panic('append') }
	assert !is_err_value(r), 'append: ${render_canonical(r)}'
}

fn jt_store(j cx.Node) cx.Node {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jrn_store_handle(jj.store_id)
}

// jt_forge — put `doc` and point `alias` at it (the cases' storage attacker)
fn jt_forge(j cx.Node, doc string, alias string) {
	n := (cx.parse(doc) or { panic('parse forged') }).elements[0]
	h := store_stdlib_builtin('store-put-doc', [jt_store(j), n]) or { panic('put') }
	assert h.is_string(), 'put: ${render_canonical(h)}'
	a := store_stdlib_builtin('store-set-alias', [jt_store(j), cx.mk_string(alias), h]) or {
		panic('alias')
	}
	assert !is_err_value(a), 'alias: ${render_canonical(a)}'
}

fn jt_verify(j cx.Node, stream string) string {
	mut kv := []cx.MapEntry{}
	if stream != '' {
		kv << cx.mk_entry('stream', cx.mk_string(stream))
	}
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map(kv)]) or { panic('verify') }
	return render_canonical(r)
}

fn jt_laned(j cx.Node, stream string, seq int) bool {
	jj, _, _ := jrn_get_open(j)
	_, _ := jrn_run_find(jj.store_id, 'acme', stream, seq) or { return false }
	return true
}

// journal-063's shape: a forged entry 1 at the default stream's alias
fn test_a_forged_genesis_entry_at_a_laned_seq_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-a')
	jt_append(j, '[x 1]', '')
	assert jt_laned(j, '', 1)
	assert jt_verify(j, '').contains('valid=true')
	jt_forge(j, "[entry seq=1 tenant=acme actor=u authority=g ts='epoch:00:00:01' prev-hash=b3:GENESIS hash='sha256:0000000000000000000000000000000000000000000000000000000000000000' [event [x 1]]]",
		'cx-journal/entry/acme/1')
	v := jt_verify(j, '')
	assert v.contains('valid=false') && v.contains('first-bad-seq=1')
		&& v.contains("reason=':genesis-invalid'"), v
}

// journal-064's shape: a forged entry 2 whose prev-hash does not chain
fn test_a_forged_link_at_a_laned_seq_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-b')
	jt_append(j, '[x 1]', '')
	jt_append(j, '[y 2]', '')
	assert jt_laned(j, '', 2)
	jt_forge(j, "[entry seq=2 tenant=acme actor=u authority=g ts='epoch:00:00:02' prev-hash='sha256:wronglink' hash='sha256:whatever' [event [y 2]]]",
		'cx-journal/entry/acme/2')
	v := jt_verify(j, '')
	assert v.contains('valid=false') && v.contains('first-bad-seq=2')
		&& v.contains("reason=':link-broken'"), v
}

// audit-111's shape: a named stream's alias space
fn test_a_forged_entry_on_a_laned_named_stream_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-c')
	jt_append(j, '[x 1]', 'orders')
	assert jt_laned(j, 'orders', 1)
	assert jt_verify(j, 'orders').contains('valid=true')
	jt_forge(j, "[entry seq=1 tenant=acme stream=orders actor=mallory authority=g ts='epoch:00:00:01' prev-hash=b3:GENESIS hash='sha256:00' [event [x 1]]]",
		'cx-journal/entry/acme/s/orders/1')
	v := jt_verify(j, 'orders')
	assert v.contains('valid=false') && v.contains('first-bad-seq=1'), v
	// the default stream is untouched
	assert !jt_verify(j, '').contains('valid=false')
}

// a document byte-equal to the true entry passes every check: harmless, verify stays valid
fn test_a_true_entry_document_at_the_alias_keeps_verify_valid() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-d')
	jt_append(j, '[x 1]', '')
	jt_append(j, '[y 2]', '')
	jj, _, _ := jrn_get_open(j)
	t := jrn_entry_text(jj, 2) or { panic('entry 2') }
	jt_forge(j, t, 'cx-journal/entry/acme/2')
	v := jt_verify(j, '')
	assert v.contains('valid=true'), v
}

// jt_forge_consistent — an entry at `seq` of `stream` with another payload address and its
// own hash recomputed (the right prev-hash): it passes every check of jrn_verify_step
fn jt_forge_consistent(j cx.Node, stream string, seq int) {
	jj, _, _ := jrn_get_open(j)
	f := jrun_frame_of(jj.store_id, 'acme', stream, seq) or { panic('frame ${seq}') }
	addr := 'sha2-256:' + 'ab'.repeat(32)
	st := if stream == '' { '' } else { stream }
	canonical := jrn_canonical_bytes(seq, 'acme', st, f.actor, f.authority, f.ts, f.prev_hash,
		addr)
	h := jrn_compute_hash(jj.hash_algo, canonical) or { panic('hash') }
	n := jrn_build_entry(seq, 'acme', st, f.actor, f.authority, f.ts, f.prev_hash, h, addr)
	alias := jrn_entry_alias_s('acme', stream, seq)
	jt_forge(j, render_canonical(n), alias)
}

// design-store151n early read of S2: a forged entry consistent with itself, at a middle
// seq and at the head, on the default stream and a named one
fn test_a_self_consistent_forged_entry_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	for stream in ['', 'orders'] {
		for seq in [2, 3] {
			j := jt_open('mem://jt176-e-${stream}-${seq}')
			for i in 1 .. 4 {
				jt_append(j, '[x ${i}]', stream)
			}
			assert jt_verify(j, stream).contains('valid=true')
			jt_forge_consistent(j, stream, seq)
			v := jt_verify(j, stream)
			assert v.contains('valid=false') && v.contains('first-bad-seq=${seq}')
				&& v.contains("reason=':link-broken'"), 'stream "${stream}" seq ${seq}: ${v}'
		}
	}
}

// design-store151n early read (1): a laned append writes no entry alias, so an alias at a
// laned seq whose document cannot be read never arises lawfully — it fails as a missing
// entry does (seq-gap), never passes silently
fn test_an_unreadable_alias_document_at_a_laned_seq_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-f')
	jt_append(j, '[x 1]', '')
	jt_append(j, '[y 2]', '')
	jt_forge(j, "[entry seq=2 tenant=acme actor=u authority=g ts='epoch:00:00:02' prev-hash='sha256:x' hash='sha256:y']",
		'cx-journal/entry/acme/2')
	jj, _, _ := jrn_get_open(j)
	dh := jrn_store_get_alias(jj.store_id, 'cx-journal/entry/acme/2') or { panic('alias') }
	r := store_stdlib_builtin('store-delete-doc', [jt_store(j), cx.mk_string(dh)]) or {
		panic('delete')
	}
	assert render_canonical(r) == 'true'
	v := jt_verify(j, '')
	assert v.contains('valid=false') && v.contains('first-bad-seq=2')
		&& v.contains("reason=':seq-gap'"), v
}

// a walk of 64 seqs or more takes the alias pass, not the per-seq lookups: a forged entry
// there fails verify too (named + default stream aliases share the prefix)
fn test_a_forged_entry_on_a_long_laned_walk_fails_verify() {
	defer {
		g_jrn_run_lane = false
	}
	j := jt_open('mem://jt176-g')
	for i in 1 .. 71 {
		jt_append(j, '[x ${i}]', '')
		jt_append(j, '[y ${i}]', 'other')
	}
	assert jt_verify(j, '').contains('valid=true')
	jt_forge_consistent(j, '', 65)
	v := jt_verify(j, '')
	assert v.contains('valid=false') && v.contains('first-bad-seq=65')
		&& v.contains("reason=':link-broken'"), v
	assert jt_verify(j, 'other').contains('valid=true')
}
