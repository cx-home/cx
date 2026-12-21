module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// store_group_take_stream_test.v — cx-private#2029: a voter installing a
// leaseholder's image (install_image -> grp_take_stream) reads each entry,
// and each payload it lacks, from the leaseholder's journal over the store
// wire. It held its own store's group-commit scope, and so the store's
// op-lock, across those reads, 1,024 entries a scope: on box-p (m2029u, 11-15)
// node 1 held its op-lock ~20 s through one image install while every wire
// request to it, a writer's journal attach among them, waited on
// store_lock_enter — the ownership move's over-bar stall. The reads of a
// chunk happen before its scope opens; the scope covers only the local writes.

fn gts_open(name string) cx.Node {
	caps_set_all()
	jh := jrn_open([cx.mk_string('mem://${name}'), cx.mk_string('t')]) or {
		panic('journal-open unclaimed')
	}
	assert !is_err_value(jh), 'journal-open refused: ${render_canonical(jh)}'
	return jh
}

fn gts_append(jh cx.Node, stream string, i int) {
	ev := (cx.parse('[ev i="${i}" pad="${'p'.repeat(64)}"]') or { panic('parse event') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('did:key:test')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream))])
	r := journal_stdlib_builtin('journal-append', [jh, ev, at]) or { panic('append') }
	assert !is_err_value(r), 'append refused: ${render_canonical(r)}'
}

fn gts_head_hash(jh cx.Node, stream string) string {
	e := jrn_head([jh, store_str(stream)]) or { panic('no head') }
	assert e.is_element()
	return jrn_entry_attr(e.element(), 'hash')
}

fn gts_hash_at(jh cx.Node, stream string, seq int) string {
	j, _, ok := jrn_get_open(jh)
	assert ok
	text := jrn_store_entry_text(j.store_id, j.tenant, stream, seq) or { panic('no entry ${seq}') }
	e := jrn_parse_entry(text) or { panic('entry ${seq} unparsable') }
	return jrn_entry_attr(e, 'hash')
}

// 2,600 entries (three chunks) taken into an empty journal: every entry
// lands, hash for hash, and no read of the source runs inside the
// destination's group-commit scope
fn test_an_image_install_reads_the_leaseholder_outside_its_store_lock() {
	src := gts_open('gts-src')
	for i in 0 .. 2600 {
		gts_append(src, 'agg', i)
	}
	want := gts_head_hash(src, 'agg')
	dst := gts_open('gts-dst')
	g_grp_take_reads = 0
	g_grp_take_reads_held = 0
	grp_take_stream(dst, src, 'agg', 0, 2600, want) or { panic(err) }
	assert grp_pitr_seq(dst, 'agg') == 2600
	assert gts_head_hash(dst, 'agg') == want
	assert g_grp_take_reads >= 3, '${g_grp_take_reads} reads of the source'
	assert g_grp_take_reads_held == 0, '${g_grp_take_reads_held} of ${g_grp_take_reads} source reads ran inside the destination store lock'
}

// a take from a seq on (the voter already holds a prefix) lands the rest and
// keeps the chain
fn test_an_image_install_continues_from_the_seq_the_voter_holds() {
	src := gts_open('gts-src2')
	for i in 0 .. 1500 {
		gts_append(src, 'agg', i)
	}
	dst := gts_open('gts-dst2')
	grp_take_stream(dst, src, 'agg', 0, 700, gts_hash_at(src, 'agg', 700)) or { panic(err) }
	assert grp_pitr_seq(dst, 'agg') == 700
	want := gts_head_hash(src, 'agg')
	grp_take_stream(dst, src, 'agg', 700, 1500, want) or { panic(err) }
	assert grp_pitr_seq(dst, 'agg') == 1500
	assert gts_head_hash(dst, 'agg') == want
}

// cx-private#2073: a voter installing an image read the leaseholder one entry
// at a time (the entry's pointer and text, then its payload): at 10 M
// (box-p-p2m2f) n1 took 238 k entries that way for one image, slower than the
// group appended, and never finished the next. It reads them in windows of
// up to 1,024 entries, one request each (a journal-slice, which a source
// opened with group= sends to the daemon as one streamed read), the payloads
// with them; every entry and payload lands byte for byte.
fn test_an_image_install_reads_the_leaseholder_in_windows_not_entry_by_entry() {
	src := gts_open('gts-src3')
	for i in 0 .. 2600 {
		gts_append(src, 'agg', i)
	}
	want := gts_head_hash(src, 'agg')
	dst := gts_open('gts-dst3')
	g_grp_take_reads = 0
	grp_take_stream(dst, src, 'agg', 0, 2600, want) or { panic(err) }
	assert grp_pitr_seq(dst, 'agg') == 2600
	assert gts_head_hash(dst, 'agg') == want
	assert g_grp_take_reads <= 3, '${g_grp_take_reads} reads of the source for 2,600 entries (one a window of 1,024 is 3)'
	js, _, _ := jrn_get_open(src)
	jd, _, _ := jrn_get_open(dst)
	for q in [1, 2, 1024, 1025, 2048, 2049, 2600] {
		st := jrn_store_entry_text(js.store_id, js.tenant, 'agg', q) or { panic('src ${q}') }
		dt := jrn_store_entry_text(jd.store_id, jd.tenant, 'agg', q) or { panic('dst ${q}') }
		assert dt == st, 'seq ${q}: the landed entry is not the source entry, byte for byte'
		e := jrn_parse_entry(st) or { panic('parse ${q}') }
		pa := jrn_entry_attr(e, 'payload')
		assert pa != ''
		sp := jrn_store_get_doc_text(js.store_id, pa) or { panic('src payload ${q}') }
		dp := jrn_store_get_doc_text(jd.store_id, pa) or { panic('dst payload ${q} missing') }
		assert dp == sp, 'seq ${q}: the landed payload is not the source payload'
	}
}
