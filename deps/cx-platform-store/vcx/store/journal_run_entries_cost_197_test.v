module store

// journal_run_entries_cost_197_test.v — https://github.com/cx-home/cx-platform-store/issues/197 S2
// (design-store197b's PLAN REV 3, section 2, the entries half): the answered entries of a page.
// One page of 1,000 events of the row's shape (journal_run_seal_bg_rows_186_test.v's node build,
// records 1 to 1,000) is put through jrn_run_all_payloads and jrn_run_page, and then through
// jrn_run_page_entries, the call journal-append-all answers a page with, on a mem:// journal with
// the run lane on. Asserted, on this thread:
//   - its bytes a record (gc_thread_allocated) at most jec_bytes_max: each entry, its [event]
//     and its attribute list laid out together, carved from blocks of at most 8 KB, so a kept
//     entry keeps at most 8 KB (store main bd319d7e reads 721; the floor of this shape is 712:
//     8 Attributes of 56 B, the packed [entry] and [event] of 120 B each, the answer's slot —
//     PLAN REV 3's 160 needs an entry carrier built when read, which cx does not have);
//   - its instructions a record (thread_selfcounts) at most jec_instr_max;
//   - every entry rendered byte for byte as jrn_run_entry_with renders it (the classic answer).
// Printed (a read, not asserted): ENT-COST-197 <instructions> instr / <ns> ns / <bytes> B a
// record, the middle of five calls.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import time

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

const jec_instr_max = 1000000

const jec_bytes_max = 716

// the page's hashes + run record, frames on (APPEND-PHASES-197 on main: 308 B a record; a
// -O0 build reads 302): a read of the page writer, not this file's cut
const jec_page_bytes_max = 312

fn jec_instr() u64 {
	$if macos {
		mut c := [2]u64{}
		if C.thread_selfcounts(1, &c[0], usize(16)) != 0 {
			return 0
		}
		return c[0]
	} $else {
		return 0
	}
}

fn jec_text(k int) string {
	return '[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]'
}

fn jec_node(tp cx.Node, k int, text_id bool) cx.Node {
	id := 'acct-${k}'
	e := tp.element()
	mut a := e.attrs.clone()
	a[1].value = cx.sv_of(id)
	idn := if text_id { cx.mk_text(id) } else { cx.mk_string(id) }
	return cx.mk_element(cx.Element{
		name:  'delta'
		attrs: a
		items: [
			cx.mk_element(cx.Element{
				name:  'record'
				items: [
					cx.mk_element(cx.Element{
						name:  'id'
						items: [idn]
					}),
					cx.mk_element(cx.Element{
						name:  'amount'
						items: [cx.mk_int(i64((k * 37) % 10000))]
					}),
				]
			}),
		]
	})
}

fn jec_mid_u(xs []u64) u64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_the_answered_entries_cost_197() {
	caps_set_all()
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('mem://jec197'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j), 'open: ${render_canonical(j)}'
	mut jj, _, _ := jrn_get_open(j)
	msh := store_lookup(jj.store_id) or { panic('store') }
	tp := (cx.parse(jec_text(1)) or { panic('parse') }).elements[0]
	want1 := render_canonical(tp)
	text_id := render_canonical(jec_node(tp, 1, false)) != want1
	assert render_canonical(jec_node(tp, 1, text_id)) == want1, 'node build of record 1'
	mut evs := []cx.Node{cap: 1000}
	mut items := []JrnAllItem{cap: 1000}
	for k in 1 .. 1001 {
		evs << jec_node(tp, k, text_id)
		items << JrnAllItem{
			seq: k
			ts:  jrn_ts_utc(i64(1_797_000_000 + k))
		}
	}
	pays := jrn_run_all_payloads(mut jj, msh, '', evs)
	assert pays.len == evs.len, 'the lane did not take the page (${pays.len} of ${evs.len})'
	cur := pays[0].addr
	pg := jrn_run_page(jj.hash_algo, jj.tenant, '', 'u', 'g', cur, items, pays, true) or {
		panic('the page writer did not take the page')
	}
	// the page's hashes and run record (PLAN REV 3 section 2, design-store197b 13:14 (3)):
	// the hashes the hash of each entry alone, the cost of the page with and without its record
	mut hp := cur
	for i in 0 .. 1000 {
		w, _ := jrn_run_hash_entry(jj.hash_algo, items[i].seq, jj.tenant, '', 'u', 'g', items[i].ts,
			hp, pays[i].addr) or { panic('hash ${i}') }
		assert pg.hashes[i] == w, 'hash ${i + 1}'
		assert unsafe { pg.hashes[i].str[pg.hashes[i].len] } == 0
		hp = w
	}
	mut page_b := u64(0)
	for fr in [false, true] {
		mut pb := []u64{}
		mut pi := []u64{}
		mut pn := []u64{}
		for _ in 0 .. 5 {
			a0 := gc_thread_allocated()
			i0 := jec_instr()
			t0 := time.sys_mono_now()
			pg2 := jrn_run_page(jj.hash_algo, jj.tenant, '', 'u', 'g', cur, items, pays, fr) or {
				panic('page')
			}
			t1 := time.sys_mono_now()
			i1 := jec_instr()
			a1 := gc_thread_allocated()
			assert pg2.hashes.len == 1000
			pb << (a1 - a0) / 1000
			pi << (i1 - i0) / 1000
			pn << (t1 - t0) / 1000
		}
		println('PAGE-COST-197 frames=${fr} 1000 records: ${jec_mid_u(pi)} instr / ${jec_mid_u(pn)} ns / ${jec_mid_u(pb)} B a record (B ${pb})')
		if fr {
			page_b = jec_mid_u(pb)
		}
	}
	// every entry is the classic one, byte for byte
	ents0 := jrn_run_page_entries(jj.tenant, '', 'u', 'g', cur, items, pg.hashes, pays, evs)
	assert ents0.len == evs.len
	mut prev := cur
	for i, e in ents0 {
		w := jrn_run_entry_with(items[i].seq, jj.tenant, '', 'u', 'g', items[i].ts, prev,
			pg.hashes[i], pays[i].addr, evs[i])
		assert render_canonical(e) == render_canonical(w), 'entry ${i + 1}'
		prev = pg.hashes[i]
	}
	// the cost: five calls, the middle one
	mut ins := []u64{}
	mut nss := []u64{}
	mut bys := []u64{}
	mut sink := 0
	for _ in 0 .. 5 {
		a0 := gc_thread_allocated()
		i0 := jec_instr()
		t0 := time.sys_mono_now()
		ents := jrn_run_page_entries(jj.tenant, '', 'u', 'g', cur, items, pg.hashes, pays, evs)
		t1 := time.sys_mono_now()
		i1 := jec_instr()
		a1 := gc_thread_allocated()
		assert ents.len == evs.len
		sink += ents.last().element().attrs.len
		ins << (i1 - i0) / u64(evs.len)
		nss << (t1 - t0) / u64(evs.len)
		bys << (a1 - a0) / u64(evs.len)
	}
	in_m := jec_mid_u(ins)
	ns_m := jec_mid_u(nss)
	by_m := jec_mid_u(bys)
	println('ENT-COST-197 1000 records node build: ${in_m} instr / ${ns_m} ns / ${by_m} B a record (middle of 5; instr ${ins} ns ${nss} B ${bys}; sink ${sink})')
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	if in_m > 0 {
		assert in_m <= jec_instr_max, 'the entries cost ${in_m} instructions a record (at most ${jec_instr_max})'
	}
	assert page_b <= jec_page_bytes_max, 'the page allocates ${page_b} B a record (at most ${jec_page_bytes_max})'
	assert by_m <= jec_bytes_max, 'the entries allocate ${by_m} B a record (at most ${jec_bytes_max})'
}

// the items half (PLAN REV 3 section 2): jrn_all_items, journal-append-all's items of a page,
// 1,000 records — every ts jrn_ts_for's, at most jec_items_bytes_max B a record (store main's
// loop, JrnAllItem of 96 B and a ts of its own, reads 117 in APPEND-PHASES-197)
const jec_items_bytes_max = 48

fn test_the_items_cost_197() {
	opts := cx.mk_element(cx.Element{
		name: 'map'
	})
	its0 := jrn_all_items(opts, 4000, 1000)
	assert its0.len == 1000
	for i, it in its0 {
		assert it.seq == 4001 + i
		assert it.ts == jrn_ts_for(opts, it.seq), 'item ${i}: ${it.ts}'
		assert unsafe { it.ts.str[20] } == 0
	}
	fixed := jrn_all_items(cx.mk_element(cx.Element{
		name:  'map'
		attrs: [cx.Attribute{
			name:  'clock'
			value: cx.sv_of('2026-01-02T03:04:05Z')
		}]
	}), 0, 3)
	assert fixed[2].ts == '2026-01-02T03:04:05Z' && fixed[2].seq == 3
	mut ins := []u64{}
	mut nss := []u64{}
	mut bys := []u64{}
	mut sink := 0
	for r in 0 .. 5 {
		a0 := gc_thread_allocated()
		i0 := jec_instr()
		t0 := time.sys_mono_now()
		its := jrn_all_items(opts, r * 1000, 1000)
		t1 := time.sys_mono_now()
		i1 := jec_instr()
		a1 := gc_thread_allocated()
		sink += its.last().ts.len
		ins << (i1 - i0) / 1000
		nss << (t1 - t0) / 1000
		bys << (a1 - a0) / 1000
	}
	in_m := jec_mid_u(ins)
	by_m := jec_mid_u(bys)
	println('ITEMS-COST-197 1000 records: ${in_m} instr / ${jec_mid_u(nss)} ns / ${by_m} B a record (middle of 5; B ${bys}; sink ${sink})')
	assert by_m <= jec_items_bytes_max, 'the items allocate ${by_m} B a record (at most ${jec_items_bytes_max})'
}
