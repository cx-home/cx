// journal_append_cost_55_test.v — https://github.com/cx-home/cx-platform-connector/issues/55
// piece P2 store-append (DESIGN-55 issuecomment-7579400252, design-connector88a): one journal
// append on mem:// renders the event once and hashes it once, and a mem:// entry keeps its bytes,
// not its node.
//   (1) COST: 2,000 appends (500 at the top size) on a mem:// journal of the fabric daemon's event shape (an element
//       with a string attribute and a text body, as the daemon parses it off the wire) at 16 B,
//       1 KB and 8 KB of body, a named stream, through `journal-append` (fabric_publish's call);
//       instructions an append by this thread's counter (macOS); QUAL-1 (pc55-p2b): 16 B, 1 KB,
//       8 KB and 65,000 B (the lane's 64 KB payload bound less the event's head), every slope
//       between them <= 25 instructions a byte. Gate (-prod, macOS): a 1 KB
//       append <= 60,000 instructions, and (8 KB - 16 B) / 8,176 <= 25 instructions a payload
//       byte (today ~0.7 M of the daemon's 2.36 M a 1 KB publish).
//   (2) KEPT: 2,000 audit records of the connector's kept row (module connector, action
//       :outbound, decision :announced, the outbound detail) appended as `audit:emit` appends
//       them (jrn_append_privileged, stream cx:audit) on mem://: live bytes after a full
//       collection, over the journal before them, <= 800 B a record (today ~2.45 KB: the frame
//       keeps the event node beside its canonical bytes).
//   (3) BYTES: every entry, payload address, payload text and chain hash is today's — the
//       payload text is cx_text_canonical(render_canonical(event)), its address that text's
//       sha2-256 address, the chain hash jrn_chain_hash's, the entry the classic append's
//       (g_jrn_run_lane off), for both shapes, the read answering the appended event.
module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

const jac_n = 2000
const jac_warm = 200
// the top QUAL-1 size: under the lane's 65,536 B payload bound with the event's head and LF
const jac_top = 65000

// this thread's instructions retired (macOS; 0 elsewhere: the gate is not read there)
fn jac_instr() u64 {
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

fn jac_live() i64 {
	gc_collect()
	gc_collect()
	return i64(gc_heap_usage().total_bytes)
}

fn jac_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

// the fabric row's event (design-connector88a cause55p.sh, arm raw: `[do 'order-events/publish-order'
// [?element 'order' [?attr 'k' [$string $k]] $payload]]`), its body `size` bytes, parsed from CX
// text as the daemon parses a request
fn jac_event(i int, size int) cx.Node {
	body := 'x'.repeat(size)
	return (cx.parse("[do 'order-events/publish-order' [order k='${i}' '${body}']]") or {
		panic('parse')
	}).elements[0]
}

// the event the connector publishes (connector.cx c--bus-event: the topic is an atom,
// https://github.com/cx-home/cx-platform-store/issues/218)
fn jac_topic(i int, size int) cx.Node {
	body := 'x'.repeat(size)
	return (cx.parse("[do :cx.orders [order k='${i}' '${body}']]") or { panic('parse') }).elements[0]
}

fn jac_string_topic(i int, size int) cx.Node {
	body := 'x'.repeat(size)
	return (cx.parse("[do 'cx.orders' [order k='${i}' '${body}']]") or { panic('parse') }).elements[0]
}

// a run the inline lane quotes through the core (spaces), beside elements on both sides
fn jac_spaced(i int) cx.Node {
	return (cx.parse("[do [head n=${i}] 'order events / publish ${i}' [order k='${i}' 'a b c']]") or {
		panic('parse')
	}).elements[0]
}

// jac_in_writer — the direct writer answers for the event (one render, one hash pass: no
// node lane, no render-then-canonical)
fn jac_in_writer(ev cx.Node) bool {
	mut w := JrnPayW{
		p:   unsafe { &u8(malloc_noscan(1024)) }
		cap: 1024
	}
	_, _ := w.pay(ev) or { return false }
	return true
}

// the connector's kept row (connector.cx c--audit-row: module connector, action :outbound,
// decision :announced, [detail [outbound …]])
fn jac_audit(i int) cx.Node {
	ms := i % 1000
	return (cx.parse("[audit module=connector action=:outbound actor='service:d-bus-connector' authority='binding:d-bus/tenant-17' subject='bus://order-events/publish-order' decision=:announced at='2026-12-10T04:${(i / 60) % 60:02}:${i % 60:02}.${ms:03}Z' [detail [outbound gateway=d-bus verb=publish attempts=1 tenant=tenant-17 [bus stream=order-events op=publish-order seq=${i}]]]]") or {
		panic('parse audit')
	}).elements[0]
}

fn jac_at(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:fabric')),
		cx.mk_entry('authority', cx.mk_string('binding:d-bus')),
		cx.mk_entry('stream', cx.mk_string(stream))])
}

fn jac_clock(i int) cx.Node {
	return cx.mk_map([cx.mk_entry('clock', cx.mk_string('2026-12-10T04:00:${(i % 60):02}.${(i % 1000):03}Z'))])
}

// jac_cost — instructions an append over jac_n appends of `size` bytes (after jac_warm)
fn jac_cost(tag string, size int, n int) f64 {
	j := jac_open('mem://jac55-${tag}-${size}')
	at := jac_at('order-events')
	for i in 0 .. jac_warm {
		r := journal_stdlib_builtin('journal-append', [j, jac_event(i, size), at]) or {
			panic('a')
		}
		assert !is_err_value(r), render_canonical(r)
	}
	// the events are built before the count: the cost read is the append's alone
	mut evs := []cx.Node{cap: n}
	for i in 0 .. n {
		evs << jac_event(jac_warm + i, size)
	}
	gc_collect()
	t0 := jac_instr()
	for i in 0 .. n {
		journal_stdlib_builtin('journal-append', [j, evs[i], at]) or { panic('a') }
	}
	t1 := jac_instr()
	_, last := jrn_run_span(jrn_handle_store(j), 'tenant-17', 'order-events')
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	// the split: the payload's canonical bytes and address alone (jrn_run_payload), and the
	// entry's chain hash alone (jrn_run_hash_entry), over the same events
	t2 := jac_instr()
	mut addr := ''
	for i in 0 .. n {
		_, addr = jrn_run_payload(evs[i]) or { '', '' }
	}
	t3 := jac_instr()
	for i in 0 .. n {
		jrn_run_hash_entry('sha2-256', i + 1, 'tenant-17', 'order-events', 'service:fabric',
			'binding:d-bus', '2026-12-10T04:00:00Z', addr, addr) or {}
	}
	t4 := jac_instr()
	println('P2 cost ${tag} ${size} B: ${f64(t1 - t0) / n:.0} instructions an append (laned frames to seq ${last}); split: payload ${f64(t3 - t2) / n:.0}, entry hash ${f64(t4 - t3) / n:.0}')
	return f64(t1 - t0) / n
}

fn jrn_handle_store(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

fn test_one_append_renders_and_hashes_once_55() {
	c16 := jac_cost('fab', 16, jac_n)
	c1k := jac_cost('fab', 1024, jac_n)
	c8k := jac_cost('fab', 8192, jac_n)
	// QUAL-1's top size: 64 KB of body less the event's own head (the lane's bound is 65,536 B
	// of payload text, jrn_run_payload_max: a 64 KB body is not a laned payload at all)
	c64k := jac_cost('fab', jac_top, 500)
	per := (c8k - c16) / f64(8192 - 16)
	per1 := (c1k - c16) / f64(1024 - 16)
	per8 := (c8k - c1k) / f64(8192 - 1024)
	per64 := (c64k - c8k) / f64(jac_top - 8192)
	println('P2 COST 1 KB append ${c1k:.0} instructions (bar 60000); per payload byte ${per:.1} (bar 25); 16 B ${c16:.0}, 8 KB ${c8k:.0}, ${jac_top} B ${c64k:.0}; slope a byte 16 B-1 KB ${per1:.1}, 1-8 KB ${per8:.1}, 8-${jac_top / 1024} KB ${per64:.1} (QUAL-1: each <= 25)')
	// one render, one hash pass: the row's event is the direct writer's at every size
	for size in [16, 1024, 8192, jac_top] {
		assert jac_in_writer(jac_topic(1, size)), 'the event of a connector publish at ${size} B is not the direct writer\'s (cx-platform-store#218)'
		assert jac_in_writer(jac_event(1, size)), 'the row event at ${size} B is not the direct writer\'s (it renders, then the canonical pass parses and renders it again)'
	}
	if jac_instr() == 0 {
		println('P2 cost: no instruction counter on this machine — the gate is not read')
		return
	}
	$if prod {
		assert c1k <= 60000.0, 'a 1 KB append ${c1k:.0} instructions (bar 60,000)'
		assert per <= 25.0, '${per:.1} instructions a payload byte (bar 25)'
		// QUAL-1: flat — no size class pays more a byte than the bar
		for k, v in [per1, per8, per64] {
			assert v <= 25.0, 'slope ${k}: ${v:.1} instructions a payload byte (bar 25, every size)'
		}
	}
}

// cx-platform-store#218: an append of the event a connector publishes (its topic an atom) costs
// what the same event with a string there costs: at most 1.15x, whole appends, 1 KB
fn test_an_atom_topic_costs_an_append_what_a_string_costs_218() {
	n := 1000
	mut cost := []f64{}
	for k, mk in [jac_string_topic, jac_topic] {
		j := jac_open('mem://jac218-${k}')
		at := jac_at('order-events')
		mut evs := []cx.Node{cap: n + jac_warm}
		for i in 0 .. n + jac_warm {
			evs << mk(i, 1024)
		}
		for i in 0 .. jac_warm {
			journal_stdlib_builtin('journal-append', [j, evs[i], at]) or { panic('a') }
		}
		gc_collect()
		t0 := jac_instr()
		for i in jac_warm .. jac_warm + n {
			journal_stdlib_builtin('journal-append', [j, evs[i], at]) or { panic('a') }
		}
		cost << f64(jac_instr() - t0) / n
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	}
	if cost[0] == 0.0 {
		println('218: no instruction counter on this machine — the gate is not read')
		return
	}
	println('218 TOPIC 1 KB append: string ${cost[0]:.0} instructions, atom ${cost[1]:.0} (${cost[1] / cost[0]:.2}x, bar 1.15x)')
	assert cost[1] <= 1.15 * cost[0], 'an atom topic: ${cost[1]:.0} instructions an append against ${cost[0]:.0} for a string'
}

fn jac_kept(n int) f64 {
	j := jac_open('mem://jac55-kept-${n}')
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:d-bus-connector')),
		cx.mk_entry('authority', cx.mk_string('binding:d-bus/tenant-17')),
		cx.mk_entry('stream', cx.mk_string('cx:audit'))])
	for i in 0 .. jac_warm {
		jrn_append_privileged([j, jac_audit(i), at]) or { panic('a') }
	}
	l0 := jac_live()
	for i in 0 .. n {
		r := jrn_append_privileged([j, jac_audit(jac_warm + i), at]) or { panic('a') }
		if i == 0 {
			assert !is_err_value(r), render_canonical(r)
		}
	}
	l1 := jac_live()
	sid := jrn_handle_store(j)
	p, _ := jrn_run_payload_at(sid, 'tenant-17', 'cx:audit', jac_warm + 1) or {
		panic('no laned frame')
	}
	r, fi := jrn_run_find(sid, 'tenant-17', 'cx:audit', jac_warm + 1) or { panic('no run') }
	kept_node := !isnil(r.frames[fi].node)
	per := f64(l1 - l0) / n
	// the frame's own share: its struct and the strings it holds that no earlier frame of its
	// run holds (a shared actor / authority counts once)
	mut own := 0
	mut nf := 0
	for k in 1 .. n {
		if rr, ki := jrn_run_find(sid, 'tenant-17', 'cx:audit', jac_warm + 1 + k) {
			f := rr.frames[ki]
			own += int(sizeof(JrnRunFrame)) + f.payload.len + 1 + f.hash.len + 1 + f.ts.len + 1
			if ki == 0 || rr.frames[ki - 1].actor.str != f.actor.str {
				own += f.actor.len + 1
			}
			if ki == 0 || rr.frames[ki - 1].authority.str != f.authority.str {
				own += f.authority.len + 1
			}
			nf++
		}
	}
	println('P2 KEPT ${n} mem:// audit record ${per:.0} B live a record (bar 800; its canonical payload ${p.len} B; node kept ${kept_node}; the frame struct ${sizeof(JrnRunFrame)} B, its own bytes ${own / (if nf > 0 { nf } else { 1 })} B a frame unrounded)')
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	assert !kept_node, 'the mem:// frame of an audit record keeps the event node beside its bytes'
	return per
}

// (2) at 2,000, 16,000 and 128,000 records (QUAL-1): <= 800 B a record at each, and flat
fn test_a_mem_audit_record_keeps_its_bytes_not_its_node_55() {
	mut pers := []f64{}
	for n in [jac_n, 16000, 128000] {
		pers << jac_kept(n)
	}
	println('P2 KEPT FLAT ${pers[0]:.0} / ${pers[1]:.0} / ${pers[2]:.0} B a record at 2,000 / 16,000 / 128,000 records (bar 800 each)')
	$if vgc ? {
		for k, per in pers {
			assert per <= 800.0, 'a mem:// audit record keeps ${per:.0} B at size ${k} (bar 800)'
		}
		// flat: the largest within a tenth of the smallest (and 32 B of rounding)
		mut lo := pers[0]
		mut hi := pers[0]
		for per in pers {
			lo = if per < lo { per } else { lo }
			hi = if per > hi { per } else { hi }
		}
		assert hi <= lo * 1.10 + 32.0, 'kept bytes a record are not flat: ${pers}'
	} $else {
		eprintln('journal_append_cost_55_test: no vgc collector in this build — live bytes are not graded')
	}
}

// (3) the bytes: lane vs classic vs the reference definitions
fn jac_bytes(shape string, mk fn (int) cx.Node, stream string, priv bool) {
	g_jrn_run_lane = false
	jc := jac_open('mem://jac55-c-${shape}')
	g_jrn_run_lane = true
	jl := jac_open('mem://jac55-l-${shape}')
	defer {
		g_jrn_run_lane = true
	}
	mut c, _, _ := jrn_get_open(jc)
	mut l, _, _ := jrn_get_open(jl)
	// an actor of the arm's own: the mem:// entry writer kept for its key starts on this arm's
	// clock ts, so the ts whose fraction ends in zero (i = 10, 20, 30) meet it
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:${shape}')),
		cx.mk_entry('authority', cx.mk_string('binding:d-bus')),
		cx.mk_entry('stream', cx.mk_string(stream))])
	mut prev := ''
	for i in 0 .. 40 {
		ev := mk(i)
		g_jrn_run_lane = false
		// the classic twin appends as the lane arm does, the lane off (cx:audit takes no
		// hand-authored row: a privileged arm's twin appends privileged too)
		rc := if priv {
			jrn_append_privileged([jc, mk(i), at, jac_clock(i)]) or { panic('c ${shape}') }
		} else {
			journal_stdlib_builtin('journal-append', [jc, mk(i), at, jac_clock(i)]) or {
				panic('c ${shape}')
			}
		}
		g_jrn_run_lane = true
		rl := if priv {
			jrn_append_privileged([jl, ev, at, jac_clock(i)]) or { panic('l') }
		} else {
			journal_stdlib_builtin('journal-append', [jl, ev, at, jac_clock(i)]) or {
				panic('l')
			}
		}
		assert !is_err_value(rl), '${shape} ${i}: ${render_canonical(rl)}'
		assert !is_err_value(rc), '${shape} ${i} classic: ${render_canonical(rc)}'
		assert render_canonical(rl) == render_canonical(rc), '${shape} ${i}: the receipts differ'
		seq := i + 1
		want := jrn_store_entry_text(c.store_id, c.tenant, stream, seq) or {
			panic('classic ${shape} ${seq}')
		}
		got := jrn_run_entry_at(l.store_id, l.tenant, stream, seq) or {
			panic('${shape}: no frame ${seq}')
		}
		assert render_canonical(got) == want, '${shape} seq ${seq}:\n  lane    ${render_canonical(got)}\n  classic ${want}'
		ref := cx.cx_text_canonical(render_canonical(mk(i))) or { panic('canon') }
		p, pa := jrn_run_payload_at(l.store_id, l.tenant, stream, seq) or { panic('payload') }
		assert p == ref, '${shape} seq ${seq}: payload bytes'
		assert pa == jrn_run_payload_addr(ref), '${shape} seq ${seq}: payload address'
		e := jrn_parse_entry(want) or { panic('p') }
		assert jrn_entry_attr(e, 'payload') == pa
		h := jrn_chain_hash(l.hash_algo, seq, l.tenant, stream, jrn_entry_attr(e, 'actor'),
			jrn_entry_attr(e, 'authority'), jrn_entry_attr(e, 'ts'), if prev == '' {
			jrn_entry_attr(e, 'prev-hash')
		} else {
			prev
		}, pa) or { panic('chain') }
		assert jrn_entry_attr(e, 'hash') == h, '${shape} seq ${seq}: chain hash'
		prev = h
	}
	// the read answers the event as appended (a mem:// frame without its node reads the same)
	g_jrn_run_lane = true
	rd := journal_stdlib_builtin('journal-since', [jl, cx.mk_int(1), cx.mk_string(stream)]) or {
		panic('since')
	}
	g_jrn_run_lane = false
	rdc := journal_stdlib_builtin('journal-since', [jc, cx.mk_int(1), cx.mk_string(stream)]) or {
		panic('since c')
	}
	assert render_canonical(rd) == render_canonical(rdc), '${shape}: the reads differ'
}

fn test_entries_are_todays_bytes_55() {
	jac_bytes('fab16', fn (i int) cx.Node {
		return jac_event(i, 16)
	}, 'order-events', false)
	jac_bytes('fab1k', fn (i int) cx.Node {
		return jac_event(i, 1024)
	}, 'order-events', false)
	jac_bytes('spaced', jac_spaced, 'order-events', false)
	jac_bytes('audit', jac_audit, 'connector-audit', false)
	// audit:emit's own append (privileged): its mem:// frame keeps no node, its read parses
	// the bytes and answers what the classic read answers
	jac_bytes('auditp', jac_audit, 'cx:audit', true)
}

// (4) the cached hash's entry (jrn_run_entry_of) is jrn_build_entry's, built in one list: a laned
// privileged append with the cached hash allocates no more than without it (pc55-p2b x86
// probe: 3,817 B against 3,380 B with jrn_build_entry; perf/budget.cxd audit.cx:emit OVER on x86)
fn jac_alloc(tag string, exp int) f64 {
	was := g_jrn_run_exp
	g_jrn_run_exp = was | exp
	j := jac_open('mem://jac55-alloc-${tag}')
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:audit')),
		cx.mk_entry('authority', cx.mk_string('audit:emit')),
		cx.mk_entry('stream', cx.mk_string('cx:audit'))])
	recs := []cx.Node{len: 1050, init: jac_audit(index + 1)}
	for i in 0 .. 50 {
		jrn_append_privileged([j, recs[i], at]) or { panic('a') }
	}
	a0 := gc_thread_allocated()
	for i in 50 .. 1050 {
		jrn_append_privileged([j, recs[i], at]) or { panic('a') }
	}
	a1 := gc_thread_allocated()
	g_jrn_run_exp = was
	sid := jrn_handle_store(j)
	_, _ := jrn_run_payload_at(sid, 'tenant-17', 'cx:audit', 60) or { panic('no laned frame') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return f64(a1 - a0) / 1000.0
}

fn test_the_cached_hash_entry_allocates_no_more_55() {
	ad := 'sha256:' + 'a'.repeat(64)
	ph := 'sha256:' + 'b'.repeat(64)
	for stream in ['', 'cx:audit'] {
		a := render_canonical(jrn_run_entry_of(7, 'tenant-17', stream, 'service:audit', 'audit:emit',
			'2026-09-08T00:00:01Z', ph, ad, ad))
		b := render_canonical(jrn_build_entry(7, 'tenant-17', stream, 'service:audit',
			'audit:emit', '2026-09-08T00:00:01Z', ph, ad, ad))
		assert a == b
	}
	g_jrn_run_lane = os.getenv('CX_JRN_RUN') != '0'
	if !g_jrn_run_lane {
		return
	}
	cached := jac_alloc('c', 0)
	plain := jac_alloc('p', 4)
	println('P2 ALLOC a laned privileged append: ${cached:.0} B with the cached hash, ${plain:.0} B without it')
	assert cached <= plain + 64, 'the cached hash path allocates ${cached:.0} B an append against ${plain:.0} B without it'
}

fn testsuite_end() {
	g_jrn_run_lane = os.getenv('CX_JRN_RUN') != '0'
}

// CX_P2_LOOP=<n> (CX_P2_LOOP_KIND=fab|aud: one half): a profiling loop (a box samples this process): n appends of the row's 1 KB
// event on one mem:// stream, then n audit records appended as audit:emit appends them
fn test_profile_loop_55() {
	n := os.getenv('CX_P2_LOOP').int()
	if n <= 0 {
		return
	}
	kind := os.getenv('CX_P2_LOOP_KIND')
	j := jac_open('mem://jac55-loop')
	at := jac_at('order-events')
	nf := if kind == 'aud' { 0 } else { n }
	na := if kind == 'fab' { 0 } else { n }
	for i in 0 .. nf {
		journal_stdlib_builtin('journal-append', [j, jac_event(i, 1024), at]) or { panic('a') }
	}
	ata := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:d-bus-connector')),
		cx.mk_entry('authority', cx.mk_string('binding:d-bus/tenant-17')),
		cx.mk_entry('stream', cx.mk_string('cx:audit'))])
	for i in 0 .. na {
		jrn_append_privileged([j, jac_audit(i), ata]) or { panic('a') }
	}
	println('P2 LOOP ${n} done')
}
