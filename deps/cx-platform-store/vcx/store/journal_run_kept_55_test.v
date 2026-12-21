// journal_run_kept_55_test.v — https://github.com/cx-home/cx-platform-connector/issues/55 P10, the
// text-kept payload (design-connector55e re-plan 12, issuecomment-7874223802; re-plan 7's brief):
// a published event whose reader kept its received strict-canonical text (jrn_payload_keep) is
// hashed as it came — no walk of the node, no render — with the same text and the same address
// as the tree path.
//   (1) BYTES: over the publish shapes (the L1 harness's `[do :cx.orders [order k='…' x…]]` at
//       16 B, 1 KB, 8 KB and 60,000 B, a quoted topic, a spaced run, the audit row) and every
//       body length 1..200 (each tail-block split of SHA-256's padding), a kept answer's text and
//       address are jrn_run_payload_node's, byte for byte, and it walks no node.
//   (2) APPEND: 100 kept 1 KB publishes through `journal-append` (fabric_publish's call) make 0
//       writer walks and 0 node-lane payloads, and every seq's payload text, payload address and
//       receipt equal an unkept journal's of the same events.
//   (3) GUARD: a kept text that is not the event's canonical text is caught by the first-answer
//       check: the answer is the node lane's and the kept lane turns off.
//   (4) COST (macOS): a kept 1 KB payload costs at most half the direct writer's instructions
//       (the render is the half P10 takes out; re-plan 12: 1.8 -> <= 0.9 us a row).
module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

fn jrk_instr() u64 {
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

fn jrk_parse(t string) cx.Node {
	return (cx.parse(t) or { panic('parse ${t}') }).elements[0]
}

// the L1 harness's publish (box-p pc55p14/t5 b1*.cx: `[do :cx.orders [?element 'order' [?attr 'k'
// [$string $k]] $payload]]`), as the client renders it and the daemon's scan reads it
fn jrk_pub(k int, size int) cx.Node {
	return jrk_parse("[do :cx.orders [order k='${k}' ${'x'.repeat(size)}]]")
}

// the received text the keeper holds: the node lane's canonical text without its final LF
fn jrk_kept(ev cx.Node) (string, string, string) {
	t, a := jrn_run_payload_node(ev) or { panic('node lane refused ${render_canonical(ev)}') }
	assert t.ends_with('\n')
	return t[..t.len - 1], t, a
}

// jrk_reset — a clean kept lane whose next answer is not one the one-in-256 check reads
fn jrk_reset() {
	g_jrn_kept_off = false
	g_jrn_kept_seen = 1
}

fn jrk_corpus() []cx.Node {
	mut c := []cx.Node{}
	for size in [16, 1024, 8192, 60000] {
		c << jrk_pub(7, size)
	}
	c << jrk_parse("[do 'cx.orders' [order k='12' 'xyz']]")
	c << jrk_parse("[do [head n=3] 'order events / publish 3' [order k='3' 'a b c']]")
	c << jrk_parse("[audit module=connector action=:outbound actor='service:d-bus-connector' authority='binding:d-bus/tenant-17' subject='bus://order-events/publish-order' decision=:announced at='2026-12-10T04:01:02.345Z' [detail [outbound gateway=d-bus verb=publish attempts=1 tenant=tenant-17 [bus stream=order-events op=publish-order seq=9]]]]")
	c << jrk_parse('[ping]')
	for n in 1 .. 201 {
		c << jrk_parse("[order k='1' ${'y'.repeat(n)}]")
	}
	return c
}

fn test_a_kept_payload_is_the_tree_paths_text_and_address_55() {
	jrk_reset()
	for ev in jrk_corpus() {
		kept, want, addr := jrk_kept(ev)
		g_jrn_kept_seen = 1
		assert jrn_payload_keep(ev, kept), 'not kept: ${kept}'
		n0 := g_jrn_kept_n
		w0 := g_jrn_pay_walk
		d0 := g_jrn_pay_node
		t, a := jrn_run_payload(ev) or { panic('none for ${kept}') }
		jrn_payload_drop(ev)
		assert g_jrn_kept_n - n0 == 1, 'not answered from the kept text: ${kept}'
		assert g_jrn_pay_walk == w0 && g_jrn_pay_node == d0, 'walked the node: ${kept}'
		assert t == want, 'text: ${kept}'
		assert a == addr, 'address: ${kept}'
	}
	assert g_jrn_kept_live == 0
	assert !g_jrn_kept_off
}

fn jrk_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jrk_at() cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:fabric')),
		cx.mk_entry('authority', cx.mk_string('fabric:publish')),
		cx.mk_entry('stream', cx.mk_string('order-events'))])
}

fn jrk_clock(i int) cx.Node {
	return cx.mk_map([cx.mk_entry('clock', cx.mk_string('2026-12-19T16:00:${(i % 60):02}.${(i % 1000):03}Z'))])
}

fn test_kept_publishes_append_with_no_walk_and_todays_bytes_55() {
	jrk_reset()
	jk := jrk_open('mem://jrk55-kept')
	jp := jrk_open('mem://jrk55-plain')
	at := jrk_at()
	n := 100
	mut kevs := []cx.Node{cap: n}
	mut texts := []string{cap: n}
	for i in 0 .. n {
		ev := jrk_pub(i, 1024)
		kevs << ev
		kept, _, _ := jrk_kept(ev)
		texts << kept
	}
	w0 := g_jrn_pay_walk
	d0 := g_jrn_pay_node
	n0 := g_jrn_kept_n
	mut rk := []string{cap: n}
	for i in 0 .. n {
		assert jrn_payload_keep(kevs[i], texts[i])
		r := journal_stdlib_builtin('journal-append', [jk, kevs[i], at, jrk_clock(i)]) or {
			panic('append')
		}
		jrn_payload_drop(kevs[i])
		assert !is_err_value(r), render_canonical(r)
		rk << render_canonical(r)
	}
	walks := g_jrn_pay_walk - w0
	nodes := g_jrn_pay_node - d0
	kept_n := g_jrn_kept_n - n0
	println('kept 55: ${n} kept appends: writer walks ${walks}, node-lane payloads ${nodes}, kept answers ${kept_n}')
	assert walks == 0, 'the writer walked ${walks} kept events'
	assert nodes == 0, '${nodes} kept events took the node lane'
	assert kept_n >= u64(n)
	assert g_jrn_kept_live == 0
	k, _, kok := jrn_get_open(jk)
	p, _, pok := jrn_get_open(jp)
	assert kok && pok
	for i in 0 .. n {
		r := journal_stdlib_builtin('journal-append', [jp, jrk_pub(i, 1024), at, jrk_clock(i)]) or {
			panic('append')
		}
		assert render_canonical(r) == rk[i], 'seq ${i + 1}: the receipts differ'
		kt, ka := jrn_run_payload_at(k.store_id, k.tenant, 'order-events', i + 1) or {
			panic('kept payload ${i + 1}')
		}
		pt, pa := jrn_run_payload_at(p.store_id, p.tenant, 'order-events', i + 1) or {
			panic('plain payload ${i + 1}')
		}
		assert kt == pt, 'seq ${i + 1}: payload bytes'
		assert ka == pa, 'seq ${i + 1}: payload address'
	}
}

fn test_a_kept_text_that_is_not_canonical_is_caught_55() {
	g_jrn_kept_off = false
	g_jrn_kept_seen = 0 // the next answer is a first answer: checked
	ev := jrk_pub(5, 1024)
	_, want, addr := jrk_kept(ev)
	// a spelling the parser reads as the same event but the canonical text does not write
	assert jrn_payload_keep(ev, "[do :cx.orders [order k=\"5\" ${'x'.repeat(1024)}]]")
	t, a := jrn_run_payload(ev) or { panic('none') }
	jrn_payload_drop(ev)
	assert t == want && a == addr, 'a wrong kept text answered'
	assert g_jrn_kept_off, 'the kept lane stayed on after a wrong answer'
	assert !jrn_payload_keep(ev, want[..want.len - 1]), 'kept with the lane off'
	g_jrn_kept_off = false
}

fn test_a_kept_1kb_payload_costs_half_the_writers_55() {
	jrk_reset()
	n := 2000
	mut evs := []cx.Node{cap: n}
	mut texts := []string{cap: n}
	for i in 0 .. n {
		ev := jrk_pub(i, 1024)
		evs << ev
		kept, _, _ := jrk_kept(ev)
		texts << kept
	}
	// the writer (nothing kept)
	t0 := jrk_instr()
	for i in 0 .. n {
		_, _ := jrn_run_payload(evs[i]) or { panic('w') }
	}
	t1 := jrk_instr()
	// kept (the keep and the drop are the keeper's, outside the count)
	mut kc := u64(0)
	for i in 0 .. n {
		jrn_payload_keep(evs[i], texts[i])
		k0 := jrk_instr()
		_, _ := jrn_run_payload(evs[i]) or { panic('k') }
		kc += jrk_instr() - k0
		jrn_payload_drop(evs[i])
	}
	if t1 == 0 {
		return
	}
	wi := f64(t1 - t0) / n
	ki := f64(kc) / n
	println('kept 55: 1 KB payload ${ki:.0} instructions kept vs ${wi:.0} written (${ki / wi:.3})')
	assert ki * 2 <= wi, 'a kept 1 KB payload ${ki:.0} instructions, the writer ${wi:.0}'
}

// (5) 4 MB (re-plan 7's part): a kept publish over the run lane's bound takes the classic append;
// its put prep is the kept text's (no node lane, no render), and its entry and the event read
// back are an unkept journal's, byte for byte
fn test_a_kept_4mb_publish_appends_with_no_node_lane_and_todays_bytes_55() {
	jrk_reset()
	jk := jrk_open('mem://jrk55-4m-kept')
	jp := jrk_open('mem://jrk55-4m-plain')
	at := jrk_at()
	size := 4 * 1024 * 1024
	ev := jrk_pub(1, size)
	canon := cx.cx_text_canonical(render_canonical(ev)) or { panic('canonical') }
	assert canon.ends_with('\n')
	l0 := g_store_node_lane_n
	x0 := g_store_prep_text_n
	k0 := g_jrn_kept_prep_n
	assert jrn_payload_keep(ev, canon[..canon.len - 1])
	rk := journal_stdlib_builtin('journal-append', [jk, ev, at, jrk_clock(1)]) or { panic('append') }
	jrn_payload_drop(ev)
	lanes := g_store_node_lane_n - l0
	texts := g_store_prep_text_n - x0
	kept := g_jrn_kept_prep_n - k0
	println('kept 55: a 4 MB kept append: node-lane preps ${lanes}, rendered preps ${texts}, kept preps ${kept}')
	assert !is_err_value(rk), render_canonical(rk)
	assert lanes == 0 && texts == 0, 'the 4 MB kept event was walked or rendered'
	assert kept >= 1
	assert !g_jrn_kept_off
	rp := journal_stdlib_builtin('journal-append', [jp, jrk_pub(1, size), at, jrk_clock(1)]) or {
		panic('append')
	}
	assert render_canonical(rk) == render_canonical(rp), 'the receipts differ'
	k, _, _ := jrn_get_open(jk)
	p, _, _ := jrn_get_open(jp)
	ke := jrn_store_entry_text(k.store_id, k.tenant, 'order-events', 1) or { panic('kept entry') }
	pe := jrn_store_entry_text(p.store_id, p.tenant, 'order-events', 1) or { panic('plain entry') }
	assert ke == pe, 'the entries differ'
	// https://github.com/cx-home/cx-platform-fabric/issues/36 L1: the kept append keeps the
	// serialized byte count the node lane's append keeps (fabric's bytes= reads it, no write)
	addr := jrn_kept_addr(canon[..canon.len - 1])
	kb := jrn_payload_bytes(k.store_id, addr)
	pb := jrn_payload_bytes(p.store_id, addr)
	println('kept 55: a 4 MB kept append keeps ${kb} bytes, the plain append ${pb}')
	assert pb == i64(canon.len), 'the plain append kept ${pb}, its text is ${canon.len}'
	assert kb == pb, 'the kept append kept ${kb} bytes, the plain append ${pb}'
	sk :=journal_stdlib_builtin('journal-since', [jk, cx.mk_int(1), cx.mk_string('order-events')]) or {
		panic('since')
	}
	sp := journal_stdlib_builtin('journal-since', [jp, cx.mk_int(1), cx.mk_string('order-events')]) or {
		panic('since')
	}
	assert render_canonical(sk) == render_canonical(sp), 'the events read back differ'
}
