module store

// journal_run_pay_cost_197_test.v — https://github.com/cx-home/cx-platform-store/issues/197 S1
// (design-store197a's DESIGN-197 section 5 and its plan rev 1, section 6): the payload's own
// work. One page of 1,000 events of the row's shape (journal_run_seal_bg_rows_186_test.v's node
// build: `[delta op=:create identity=acct-k [record [id acct-k] [amount n]]]`, built as nodes,
// records 1 to 1,000) is put through jrn_run_all_payloads, the call journal-append-all makes for
// a page, on a mem:// journal with the run lane on. Asserted, on this thread (neither depends on
// load):
//   - its instructions a record (thread_selfcounts) at most jpc_instr_max: the payload's
//     text and address in one pass, the hash and the address unchanged — names and plain runs
//     checked and copied eight bytes a step, the hex digits and the padding a word at a time, the
//     lane's per-batch tests once a page (box-p, -prod: store main bd319d7e reads 4,056; S1 3,163);
//   - its bytes a record at most jpc_bytes_max: the text, the address and one JrnRunPay a
//     record, carved from blocks of 8 KB, and nothing else growing with the page (store main
//     196, S1 195: the writer's buffer on the frame; the floor of what is kept is ~195 on these
//     records — the text, `sha2-256:` and 64 hex digits, their two NULs and the 32-byte
//     JrnRunPay — so the bytes stay or fall, they are not this slice's lever);
//   - the answers equal, byte for byte, to the node lane's (jrn_run_payload_node) for every
//     record of the page: the bytes and the addresses do not move.
// Printed (a read, not asserted): PAY-COST-197 <instructions> instr / <ns> ns / <bytes> B a
// record, the middle of five calls.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import time

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

const jpc_instr_max = 3300

const jpc_bytes_max = 196

fn jpc_instr() u64 {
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

fn jpc_text(k int) string {
	return '[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]'
}

// jpc_node — record k as nodes (the row's node build): the parsed template's attributes with the
// identity replaced, the body built by hand; text_id: the id as a text item, not a string scalar
fn jpc_node(tp cx.Node, k int, text_id bool) cx.Node {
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

fn jpc_mid_u(xs []u64) u64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_the_payload_page_cost_197() {
	caps_set_all()
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('mem://jpc197'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j), 'open: ${render_canonical(j)}'
	mut jj, _, _ := jrn_get_open(j)
	msh := store_lookup(jj.store_id) or { panic('store') }
	// the node build, checked against the parse of the same text (as the row's s197_mode)
	tp := (cx.parse(jpc_text(1)) or { panic('parse') }).elements[0]
	want1 := render_canonical(tp)
	text_id := render_canonical(jpc_node(tp, 1, false)) != want1
	assert render_canonical(jpc_node(tp, 1, text_id)) == want1, 'node build of record 1'
	mut evs := []cx.Node{cap: 1000}
	for k in 1 .. 1001 {
		evs << jpc_node(tp, k, text_id)
	}
	// the answers are the node lane's, every record
	pays0 := jrn_run_all_payloads(mut jj, msh, '', evs)
	assert pays0.len == evs.len, 'the lane did not take the page (${pays0.len} of ${evs.len})'
	for i, ev in evs {
		ot, oa := jrn_run_payload_node(ev) or { panic('node lane refused record ${i + 1}') }
		assert pays0[i].canon == ot, 'record ${i + 1}: text ${pays0[i].canon} against ${ot}'
		assert pays0[i].addr == oa, 'record ${i + 1}: address ${pays0[i].addr} against ${oa}'
	}
	// the cost: five calls, the middle one
	mut ins := []u64{}
	mut nss := []u64{}
	mut bys := []u64{}
	mut sink := 0
	for _ in 0 .. 5 {
		a0 := gc_thread_allocated()
		i0 := jpc_instr()
		t0 := time.sys_mono_now()
		pays := jrn_run_all_payloads(mut jj, msh, '', evs)
		t1 := time.sys_mono_now()
		i1 := jpc_instr()
		a1 := gc_thread_allocated()
		assert pays.len == evs.len
		sink += pays.last().canon.len
		ins << (i1 - i0) / u64(evs.len)
		nss << (t1 - t0) / u64(evs.len)
		bys << (a1 - a0) / u64(evs.len)
	}
	in_m := jpc_mid_u(ins)
	ns_m := jpc_mid_u(nss)
	by_m := jpc_mid_u(bys)
	println('PAY-COST-197 1000 records node build: ${in_m} instr / ${ns_m} ns / ${by_m} B a record (middle of 5; instr ${ins} ns ${nss} B ${bys}; sink ${sink})')
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	// the instruction bound is -prod's (a -O0 build reads ~11,000)
	$if prod {
		if in_m > 0 {
			assert in_m <= jpc_instr_max, 'the payload page costs ${in_m} instructions a record (at most ${jpc_instr_max})'
		}
	}
	assert by_m <= jpc_bytes_max, 'the payload page allocates ${by_m} B a record (at most ${jpc_bytes_max})'
}
