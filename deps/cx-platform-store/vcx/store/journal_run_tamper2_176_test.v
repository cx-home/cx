module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#176 S1 (the active-log arms are
// https://github.com/cx-home/cx-platform-store/issues/177's: the log's open cuts a damaged
// record and all after it, lane on and off alike):
// the sealed arms through the store's own blob and alias writes (a sealed run blob is not
//     on disk byte for byte): a frame's payload, a frame's entry field, two frames swapped,
//     the last frame dropped, the catalog's row, an older (another) run object in a row's
//     place — then a fresh run directory and a fresh journal handle read it. Printed as
//     S1-176-SEALED; any VALID-TRUE fails the test.

const t2_n = 120

fn t2_open(url string, lane bool) !cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		return error('open none')
	}
	if is_err_value(j) {
		return error(render_canonical(j))
	}
	return j
}

fn t2_append(j cx.Node, i int) {
	ev := (cx.parse('[fact n=${i} k="pv${i}q"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('actor-${i}q')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn t2_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_t2176_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn t2_verdict(r cx.Node) string {
	t := render_canonical(r)
	if is_err_value(r) {
		return 'verify-refused'
	}
	if t.contains('valid=true') {
		return 'VALID-TRUE(${t2_attr(t, 'checked-to')})'
	}
	return 'valid-false(${t2_attr(t, 'first-bad-seq')} ${t2_attr(t, 'reason')})'
}

fn t2_attr(t string, name string) string {
	i := t.index(' ${name}=') or { return '?' }
	rest := t[i + name.len + 2..]
	e := rest.index_any(' ]')
	return if e < 0 { rest } else { rest[..e] }
}

fn t2_frame(f JrnRunFrame, payload string, actor string) JrnRunFrame {
	return JrnRunFrame{
		actor:     actor
		authority: f.authority
		ts:        f.ts
		payload:   payload
		hash:      f.hash
	}
}

// t2_put_run — a run's blob through the store's own blob write; its key
fn t2_put_run(mut ms MemStore, r &JrnRun) string {
	body := jrn_run_encode(r) or { panic(err) }
	return store_put_blob_local(mut ms, jrun_blob_encode(body)) or { panic(err) }
}

// t2_set_rows — the catalog and the default stream's list name `rows`
fn t2_set_rows(mut ms MemStore, rows []JrunSealed) {
	ck := store_put_blob_local(mut ms, jrun_cat_encode(rows)) or { panic(err) }
	store_alias_set_local(mut ms, jrun_catalog_alias, ck)
	if _ := store_alias(ms, jrun_list_alias('acme', '')) {
		store_alias_set_local(mut ms, jrun_list_alias('acme', ''), ck)
	}
}

fn t2_row(c JrunSealed, first_seq int, count int, key string) JrunSealed {
	return JrunSealed{
		tenant:    c.tenant
		stream:    c.stream
		first_seq: first_seq
		count:     count
		head:      c.head
		key:       key
	}
}

// (2) the sealed arms
fn test_the_sealed_arms_through_the_store_176() {
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
	}
	mut res := []string{}
	mut bad := []string{}
	for arm in ['payload', 'entry-field', 'swap', 'drop-last', 'catalog-count', 'older-run'] {
		root := t2_root('s${arm}')
		j := t2_open('file://${root}/s', true) or { panic(err) }
		for i in 1 .. t2_n + 1 {
			t2_append(j, i)
		}
		jj, _, _ := jrn_get_open(j)
		sid := jj.store_id
		mut ms := store_lookup(sid) or { panic('store') }
		cat := jrun_catalog(mut ms) or { panic(err) }
		assert cat.len >= 2, 'two sealed runs: ${cat.len}'
		c0 := cat[0]
		r := jrun_sealed_read(ms, c0.key) or { panic(err) }
		mut fr := r.frames.clone()
		mut rows := cat.clone()
		k := 3
		match arm {
			'payload' {
				fr[k] = t2_frame(fr[k], fr[k].payload.replace('pv', 'pw'), fr[k].actor)
			}
			'entry-field' {
				fr[k] = t2_frame(fr[k], fr[k].payload, fr[k].actor + 'x')
			}
			'swap' {
				a := fr[k]
				fr[k] = fr[k + 1]
				fr[k + 1] = a
			}
			'drop-last' {
				fr = fr[..fr.len - 1].clone()
			}
			else {}
		}
		match arm {
			'catalog-count' {
				rows[0] = t2_row(c0, c0.first_seq, c0.count - 1, c0.key)
			}
			'older-run' {
				rows[1] = t2_row(cat[1], cat[1].first_seq, cat[1].count, c0.key)
			}
			else {
				nr := JrnRun{
					tenant:    r.tenant
					stream:    r.stream
					algo:      r.algo
					first_seq: r.first_seq
					prev_hash: r.prev_hash
					frames:    fr
				}
				rows[0] = t2_row(c0, c0.first_seq, c0.count, t2_put_run(mut ms, &nr))
			}
		}
		t2_set_rows(mut ms, rows)
		// a fresh directory (rebuilt from the catalog) and a fresh handle (no entry cache)
		jrn_run_dir_drop(sid)
		j2 := journal_stdlib_builtin('journal-attach', [jrn_store_handle(sid), cx.mk_string('acme')]) or {
			cx.mk_null()
		}
		v := if is_err_value(j2) || !j2.is_element() {
			'refused-attach'
		} else {
			vr := journal_stdlib_builtin('journal-verify', [j2, cx.mk_map([])]) or {
				cx.mk_null()
			}
			t2_verdict(vr)
		}
		res << 'sealed-${arm}=${v}'
		if v.starts_with('VALID-TRUE') {
			bad << arm
		}
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		os.rmdir_all(root) or {}
	}
	println('S1-176-SEALED: ${res.join(' ')}')
	assert bad.len == 0, 'valid=true over a changed sealed run: ${bad.join(', ')} (${res.join(' ')})'
}
