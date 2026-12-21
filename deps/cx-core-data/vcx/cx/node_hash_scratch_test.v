// node_hash_scratch_test.v — cx-platform-store#99 (slice 1, the address lane):
// cx.NodeHashScratch, the node lane of the Tier-1 address with its working
// memory held by its owner and reused from document to document. Its address
// and canonical bytes are cx_node_hash_doc's, byte for byte, wherever that
// answers (and it answers none where that does), over the conformance corpus
// and over built records; and a put-docs batch of 10,000 records of w26.cx's
// shape costs it at most 300 bytes of collected memory a document (the text
// and the address themselves) and at most 3 allocations per 100 documents
// (the shared pointer-free blocks the answers are carved from), read by
// gc_thread_allocated around the batch.
module cx

import os
import crypto.sha256

// helpers as node_hash_doc_test.v has them (a test file compiles alone)
fn nhs_walk(n Node, mut out []Node) {
	if n.kind() == .element {
		out << n
		for it in n.element().items {
			nhs_walk(it, mut out)
		}
	}
}

fn nhs_strings(n Node, mut out []string) {
	if n.kind() == .element {
		e := n.element()
		for a in e.attrs {
			if a.value.is_string() {
				out << a.value.string_value()
			}
		}
		for it in e.items {
			if it.kind() == .text_node {
				out << it.text_node().value
			}
			nhs_strings(it, mut out)
		}
	}
}

fn nhs_corpus() []Node {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut els := []Node{}
	for f in files {
		src := os.read_file(f) or { continue }
		d := parse(src) or { continue }
		for top in d.elements {
			nhs_walk(top, mut els)
		}
		mut strs := []string{}
		for top in d.elements {
			nhs_strings(top, mut strs)
		}
		for s in strs {
			if !s.contains('[') {
				continue
			}
			sd := parse(s) or { continue }
			for top in sd.elements {
				nhs_walk(top, mut els)
			}
		}
	}
	return els
}

fn nhs_row(fields bool) Node {
	vals := [['customer', 'c-1042'], ['total', '18.50'], ['status', 'paid'],
		['updated_at', '2026-10-10T08:00:00Z']]
	mut attrs := [Attribute{
		name:  'id'
		value: sv_of('o-1')
	}]
	mut items := []Node{}
	for kv in vals {
		if fields {
			items << mk_element(Element{
				name:  kv[0]
				items: [mk_text(kv[1])]
			})
		} else {
			attrs << Attribute{
				name:  kv[0]
				value: sv_of(kv[1])
			}
		}
	}
	return mk_element(Element{
		name:  'row'
		attrs: attrs
		items: items
	})
}

fn nhs_wide_row(k int) Node {
	vals := ['c-1042', '18.50', 'paid', '2026-10-10T08:00:00Z']
	mut items := []Node{}
	for i in 0 .. k {
		items << mk_element(Element{
			name:  'f${i}'
			items: [mk_text(vals[i % vals.len])]
		})
	}
	return mk_element(Element{
		name:  'row'
		attrs: [Attribute{
			name:  'id'
			value: sv_of('o-1')
		}]
		items: items
	})
}

// nhs_w26 is record i of w26.cx's put-docs batch, built as the program builds
// it: [row id=<i> [customer customer-<i%100000>] [total <i*7%100000>.<i%100>]
// [status <statuses[i%4]>] [updated_at 2026-10-<i%28+1>T12:<i%60>:00Z]]
fn nhs_w26(i int) Node {
	return nhs_w26_as(i, true)
}

// nhs_w26_as: `scalar` — each field's value a string scalar, as `[?str …]`
// builds it (what put-docs is handed); else a text node, as a parse reads it
fn nhs_w26_as(i int, scalar bool) Node {
	statuses := ['new', 'paid', 'shipped', 'closed']
	fields := [['customer', 'customer-${i % 100000}'],
		['total', '${(i * 7) % 100000}.${i % 100}'], ['status', statuses[i % 4]],
		['updated_at', '2026-10-${i % 28 + 1}T12:${i % 60}:00Z']]
	mut items := []Node{cap: fields.len}
	for kv in fields {
		items << mk_element(Element{
			name:  kv[0]
			items: [if scalar { mk_string(kv[1]) } else { mk_text(kv[1]) }]
		})
	}
	return mk_element(Element{
		name:  'row'
		attrs: [Attribute{
			name:  'id'
			value: sv_of('${i}')
		}]
		items: items
	})
}

// nhs_same: the scratch answers exactly what cx_node_hash_doc answers
fn nhs_same(mut s NodeHashScratch, n Node) bool {
	mut want_ok := false
	mut want_addr := ''
	mut want_canon := ''
	if a, c := cx_node_hash_doc(n) {
		want_ok = true
		want_addr = a
		want_canon = c
	}
	src := emit_cx(Document{ elements: [n] })
	if got_addr, got_canon := s.hash_doc(n) {
		assert want_ok, 'the scratch answered where cx_node_hash_doc refuses: ${src}'
		assert got_addr == want_addr, 'address differs for ${src}: ${got_addr} vs ${want_addr}'
		assert got_canon == want_canon, 'bytes differ:\n${got_canon}\nvs\n${want_canon}'
		return true
	}
	assert !want_ok, 'the scratch refused where cx_node_hash_doc answers: ${src}'
	return false
}

fn test_the_scratch_is_the_node_lane_over_the_corpus() {
	mut s := new_node_hash_scratch()
	mut nodes := 0
	mut answered := 0
	for n in nhs_corpus() {
		nodes++
		if nhs_same(mut s, n) {
			answered++
		}
	}
	assert nodes > 1000, 'the corpus walk found ${nodes} elements'
	assert answered > 100, 'the scratch answered ${answered} of ${nodes}'
}

fn test_the_scratch_is_the_node_lane_over_built_records() {
	mut s := new_node_hash_scratch()
	for fields in [true, false] {
		assert nhs_same(mut s, nhs_row(fields))
	}
	for k in [1, 4, 16, 600] {
		// 600 fields: a canonical text over one block (8 KiB), answered alone
		assert nhs_same(mut s, nhs_wide_row(k))
	}
	for i in [0, 1, 7, 59, 99, 1234, 99999, 123456] {
		assert nhs_same(mut s, nhs_w26_as(i, true))
		assert nhs_same(mut s, nhs_w26_as(i, false))
	}
	// quoting, escapes and the time check: every lane of the emitter's text
	// and attribute writers the records reach
	for src in ["[like w='1' i='5' body='reaction-payload-5']",
		"[entry seq=1 tenant=acme actor=ops ts='1970-01-01T00:00:01Z' prev-hash='genesis:']",
		"[doc at='2026-10-10T08:00:00Z' note='it''s' q='say \"hi\"' e='']",
		"[doc [t 'a b'] [u 'x]y'] [v '[x'] [w ' lead'] [x 'tab\there'] [y 'nl\nhere']]",
		"[doc [t '1'] [u 'true'] [v 'null'] [w '2026-10-10'] [x '12:00:00'] [y '-'] [z '#c']]",
		"[doc a='08:00:00' b='2026-10-10T08:00:00.000Z' c='2026-10-10T08:00:00+00:00']",
		"[place id='p-1' name='Cafe' lat=1.000 lon=-0.50 kind=cafe]",
		"[doc u='café' v=' ' w='a​b']", '[a [b [c 1 2.5 true]]]',
		"[doc [p 'x' 3] [q]]", '[doc x::int=3 n=4 b=true]'] {
		d := parse(src) or { panic('${src}: ${err}') }
		nhs_same(mut s, d.elements[0])
	}
	// an answer outlives the next call: the blocks are never written twice
	a1, c1 := s.hash_doc(nhs_w26(1)) or { panic('refused') }
	for i in 2 .. 500 {
		s.hash_doc(nhs_w26(i)) or { panic('refused') }
	}
	a2, c2 := cx_node_hash_doc(nhs_w26(1)) or { panic('refused') }
	assert a1 == a2 && c1 == c2
}

// cx-platform-store#99: the bar of slice 1. The batch is built first (its
// records are the caller's, not the lane's), then 10,000 calls are read by
// this thread's allocation counter.
fn test_a_w26_batch_costs_the_scratch_its_text_and_address() {
	n := 10000
	mut batch := []Node{cap: n}
	for i in 0 .. n {
		batch << nhs_w26(i + 1)
	}
	mut s := new_node_hash_scratch()
	// warm: the builder grows to a record's size once
	s.hash_doc(batch[0]) or { panic('refused') }
	blocks0 := s.blocks
	mut text := 0
	before := gc_thread_allocated()
	for d in batch {
		addr, canon := s.hash_doc(d) or { panic('refused') }
		text += addr.len + canon.len
	}
	per := f64(gc_thread_allocated() - before) / f64(n)
	allocs := f64(s.blocks - blocks0) / f64(n)
	// today's lane over the same batch, for the table
	b0 := gc_thread_allocated()
	for d in batch {
		cx_node_hash_doc(d) or { panic('refused') }
	}
	today := f64(gc_thread_allocated() - b0) / f64(n)
	println('nhs99: ${n} w26 records: ${per:.1f} B a document (text + address ${f64(text) / f64(n):.1f} B), ${allocs:.4f} blocks a document; cx_node_hash_doc ${today:.1f} B a document')
	assert per <= 300.0, 'the scratch allocated ${per:.1f} B a document (bar 300)'
	assert allocs <= 0.03, 'the scratch took ${allocs:.4f} blocks a document (bar 0.03)'
}

// design-store99a 09:35 ET (1): NhSha256 is a second SHA-256 beside
// crypto.sha256 — its digest is sum256's for every length 0..300 (the padding
// edges 55 / 56 / 63 / 64 / 119 / 120 inside) and for one 100,000-byte text,
// written whole and in uneven pieces.
fn nhs_sha_hex(mut d NhSha256) string {
	mut out := []u8{cap: 32}
	for w in 0 .. 8 {
		x := d.h[w]
		out << u8(x >> 24)
		out << u8(x >> 16)
		out << u8(x >> 8)
		out << u8(x)
	}
	return out.hex()
}

fn test_the_in_place_sha256_is_crypto_sha256() {
	mut big := []u8{len: 100000}
	for i in 0 .. big.len {
		big[i] = u8((i * 131 + (i >> 7)) & 0xff)
	}
	mut d := NhSha256{}
	for n in 0 .. 301 {
		want := sha256.sum256(big[..n]).hex()
		d.reset()
		if n > 0 {
			d.write(unsafe { &big[0] }, n)
		}
		d.finish()
		assert nhs_sha_hex(mut d) == want, 'length ${n}: the in-place digest differs'
	}
	want := sha256.sum256(big).hex()
	d.reset()
	d.write(unsafe { &big[0] }, big.len)
	d.finish()
	assert nhs_sha_hex(mut d) == want, '100,000 bytes written whole'
	d.reset()
	mut i := 0
	mut k := 1
	for i < big.len {
		m := if i + k > big.len { big.len - i } else { k }
		d.write(unsafe { &big[i] }, m)
		i += m
		k = (k * 7 + 3) % 157 + 1
	}
	d.finish()
	assert nhs_sha_hex(mut d) == want, '100,000 bytes written in uneven pieces'
}

// design-store99a 09:27 / 09:35 ET (2): an answer is carved out of a shared
// pointer-free block and points into its middle; the answers alone keep their
// block live — the scratch dropped, two collections, the freed memory taken
// again — and still read what cx_node_hash_doc answers.
fn nhs_answers_of_a_dropped_scratch(n int) []string {
	mut s := new_node_hash_scratch()
	mut out := []string{cap: 2 * n}
	for i in 0 .. n {
		a, c := s.hash_doc(nhs_w26(i + 1)) or { panic('refused') }
		out << a
		out << c
	}
	return out
}

fn test_the_answers_alone_keep_their_block_through_collections() {
	n := 300
	held := nhs_answers_of_a_dropped_scratch(n)
	for _ in 0 .. 2 {
		gc_collect()
		// take the freed memory again, written over
		mut junk := [][]u8{}
		for j in 0 .. 2000 {
			junk << []u8{len: 8192, init: u8(j)}
		}
		assert junk.len == 2000
	}
	for i in 0 .. n {
		a, c := cx_node_hash_doc(nhs_w26(i + 1)) or { panic('refused') }
		assert held[2 * i] == a, 'record ${i + 1}: the address changed after the collections'
		assert held[2 * i + 1] == c, 'record ${i + 1}: the bytes changed after the collections'
	}
}
