// node_hash_doc_test.v — cx-core-data#74: cx_node_hash_doc, the node lane of
// the Tier-1 address. Wherever it answers, its address and bytes are the text
// lane's over the node's lossless emission — cx_text_hash(emit_cx(doc)) and
// cx_text_canonical(emit_cx(doc)) — and the node is left as it was. Checked
// over every element of the conformance corpus (each case file's own tree, and
// every string in it that reads as CX), and over built records.
module cx

import math
import os
import strings
import crypto.sha256

fn nhd_walk(n Node, mut out []Node) {
	if n.kind() == .element {
		out << n
		for it in n.element().items {
			nhd_walk(it, mut out)
		}
	}
}

fn nhd_strings(n Node, mut out []string) {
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
			nhd_strings(it, mut out)
		}
	}
}

// nhd_check — the identity for one node; returns whether the node lane answered
fn nhd_check(n Node) bool {
	doc := Document{
		elements: [n]
	}
	before := emit_cx(doc)
	addr, canon := cx_node_hash_doc(n) or { return false }
	assert emit_cx(doc) == before, 'the node lane changed its node:\n${before}\nvs\n${emit_cx(doc)}'
	want := cx_text_hash(before) or {
		assert false, 'the node lane answered where the text lane refuses: ${before}'
		return true
	}
	assert addr == want, 'address differs for ${before}: ${addr} vs ${want}'
	assert canon == (cx_text_canonical(before) or { panic(err) }), 'bytes differ for ${before}'
	return true
}

// nhd_corpus — every element of the conformance corpus: each case file's own
// tree, and every string in it that reads as CX
fn nhd_corpus() []Node {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut els := []Node{}
	for f in files {
		src := os.read_file(f) or { continue }
		d := parse(src) or { continue }
		for top in d.elements {
			nhd_walk(top, mut els)
		}
		mut strs := []string{}
		for top in d.elements {
			nhd_strings(top, mut strs)
		}
		for s in strs {
			if !s.contains('[') {
				continue
			}
			sd := parse(s) or { continue }
			for top in sd.elements {
				nhd_walk(top, mut els)
			}
		}
	}
	return els
}

fn test_the_node_lane_is_the_text_lane_over_the_corpus() {
	mut nodes := 0
	mut answered := 0
	for n in nhd_corpus() {
		nodes++
		if nhd_check(n) {
			answered++
		}
	}
	assert nodes > 1000, 'the corpus walk found ${nodes} elements'
	assert answered > 100, 'the node lane answered ${answered} of ${nodes}'
}

fn test_built_records_and_what_the_node_lane_refuses() {
	// a journal payload and entry as the store builds them: string and int
	// attributes, a canonical UTC datetime
	mut answered := []string{}
	for src in ["[like w='1' i='5' body='reaction-payload-5']",
		"[entry seq=1 tenant=acme actor=ops authority=d-77 ts='1970-01-01T00:00:01Z' prev-hash='genesis:' payload='sha2-256:1c28']",
		"[like w='1' [p 'x' 3] [q]]", '[a [b [c 1 2.5 true]]]',
		"[doc at='2026-10-10T08:00:00Z' note='it''s']", '[doc x::int=3 n=4 b=true]'] {
		d := parse(src) or { panic(err) }
		assert nhd_check(d.elements[0]), 'the node lane refused ${src}'
		answered << src
	}
	assert answered.len == 6
	// a pass would write the node's own parts: refused, the caller takes the text lane
	for src in ["[like at='2026-10-10T08:00:00+02:00']", "[like at='2026-10-10T08:00:00.500Z']",
		"[like at='08:00:00.500']", '[doc [base #b] [use r=@b]]', "[doc xmlns:h='urn:h' [h:p 'x']]",
		'[doc [m {b: 2 a: 1}]]', '[doc [base &b x=1] [use *b y=2]]', '[doc [n::int 3]]',
		'[doc [n::int 3]]'] {
		d := parse(src) or { panic(err) }
		if _, _ := cx_node_hash_doc(d.elements[0]) {
			assert false, 'the node lane answered ${src}'
		}
	}
}

// a record built in memory, as the journal builds its entry preimage: an int
// attribute carries no data type there (a parse of `seq=1` does)
fn test_a_built_record() {
	n := mk_element(Element{
		name:  'entry-canonical'
		attrs: [Attribute{
			name:  'seq'
			value: sv_of(i64(1))
		}, Attribute{
			name:  'tenant'
			value: sv_of('acme')
		}, Attribute{
			name:  'ts'
			value: sv_of('1970-01-01T00:00:01Z')
		}, Attribute{
			name:  'payload'
			value: sv_of('sha2-256:1c28')
		}]
	})
	assert nhd_check(n), 'the node lane refused a built record'
}

fn test_a_canonical_datetime_is_not_rewritten() {
	// cx-core-data#74: the datetime pass writes only a moved spelling — a
	// canonical one keeps its text (and its address); a moved one still moves
	src := "[e ts='1970-01-01T00:00:01Z']"
	got := cx_text_canonical(src) or { panic(err) }
	assert got.contains('1970-01-01T00:00:01Z'), got
	for moved in ["[e ts='2026-10-10T08:00:00+02:00']", "[e ts='2026-10-10T08:00:00.500Z']"] {
		c := cx_text_canonical(moved) or { panic(err) }
		assert !c.contains(moved.all_after("ts='").all_before("'")), 'not rewritten: ${c}'
	}
}

// cx-core-data#81: where canonical_emit_direct admits a node, the strict-
// canonical pipeline (canonical.md §2: strip, namespaces, ids, collections,
// datetimes, annotations, then emission) writes nothing, so its bytes are the
// node's own emission. Checked against the pipeline itself over the corpus.
fn test_the_direct_emission_is_the_pipeline_over_the_corpus() {
	mut direct := 0
	for n in nhd_corpus() {
		if !canonical_pass_inert(n) || !canonical_emit_direct(n) {
			continue
		}
		doc := Document{
			elements: [n]
		}
		want := cx_canonical_doc_text(doc) or { continue }
		assert emit_cx(doc).trim_right('\n') == want, 'the direct emission differs for ${emit_cx(doc)}'
		direct++
	}
	assert direct > 100, 'the direct emission was taken for ${direct} corpus elements'
}

// nhd_row — a loaded order as a program builds it: the values as child
// elements holding text (cx-platform-store#26's put shape), or as attributes
fn nhd_row(fields bool) Node {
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

fn test_a_child_element_row_and_an_attribute_row_take_the_direct_emission() {
	for fields in [true, false] {
		n := nhd_row(fields)
		assert canonical_emit_direct(n), 'not direct: ${emit_cx(Document{ elements: [n] })}'
		assert nhd_check(n), 'the node lane refused ${emit_cx(Document{ elements: [n] })}'
	}
}

// what the passes would write is left to them: a moved date-time item is
// respelled (the text lane's bytes), a non-finite float has no address
fn test_what_the_direct_emission_leaves_to_the_passes() {
	moved := mk_element(Element{
		name:  'e'
		items: [mk_scalar(.datetime_type, sv_string('2026-10-10T08:00:00+02:00'))]
	})
	assert !canonical_emit_direct(moved)
	if _, canon := cx_node_hash_doc(moved) {
		assert canon.contains('2026-10-10T06:00:00Z'), canon
	}
	inf := mk_element(Element{
		name:  'e'
		items: [mk_scalar(.float_type, sv_of(math.inf(1)))]
	})
	assert !canonical_emit_direct(inf)
	if _, _ := cx_node_hash_doc(inf) {
		assert false, 'the node lane answered a non-finite float'
	}
	mut typed := Element{
		name:  'n'
		items: [mk_text('3')]
	}
	typed.set_data_type('int')
	assert !canonical_emit_direct(mk_element(typed))
}

// canonicalize_namespaces skips an element with nothing to rename (cx-core-data#81),
// and the passes after it still write only the canonical copy, never the
// caller's node
fn test_canonical_bytes_leave_the_callers_attributes_as_they_were() {
	n := mk_element(Element{
		name:  'e'
		attrs: [Attribute{
			name:  'ts'
			value: sv_of('2026-10-10T08:00:00+02:00')
		}]
		items: [mk_element(Element{
			name:  'f'
			attrs: [Attribute{
				name:  'at'
				value: sv_of('2026-10-10T08:00:00.500Z')
			}]
		})]
	})
	before := emit_cx(Document{ elements: [n] })
	c := cx_node_canonical(n) or { panic(err) }
	assert c.contains('2026-10-10T06:00:00Z') && c.contains('2026-10-10T08:00:00.5Z'), c
	assert emit_cx(Document{ elements: [n] }) == before
}

// nhd_wide_row — a record of `k` child elements without metadata, each
// holding one text item (the four values of nhd_row in turn: two of them
// quote, two stay bare)
fn nhd_wide_row(k int) Node {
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

// nhd_allocated_per_call answers the bytes one cx_node_hash_doc call over `n`
// allocates, from the lifetime allocation count (monotone: a free or a
// collection inside the window does not lower it), and the canonical bytes
fn nhd_allocated_per_call(n Node) (u64, int) {
	_, canon := cx_node_hash_doc(n) or { panic('refused') }
	calls := 400
	before := gc_total_allocated()
	for _ in 0 .. calls {
		cx_node_hash_doc(n) or { panic('refused') }
	}
	return (gc_total_allocated() - before) / u64(calls), canon.len
}

// cx-core-data#82: the writer's cost for an element without metadata is its
// bytes. An element asks no metadata accessor (each one's `none` was an
// allocation), is read in place rather than copied to the heap per call (the
// element is a heap struct: a by-value parameter was a copy), makes no list
// for its body or its text item, and quotes its text in place. So k more
// child elements cost a call no more than the bytes they add to the canonical
// text times the builder's growth and the answer's copy, and never a fixed
// allocation per element. The bound: a builder that doubles from L to 2L
// bytes allocates between 2L and 4L in all, so its growth from L to 2L
// allocates at most 6L more; the answer's copy adds L: 7x, and 8x leaves the
// rounding of the allocator's size classes. Before the fix, four elements
// without metadata allocated 6917 bytes a call for 71 bytes of text (97x).
fn test_an_element_without_metadata_costs_the_writer_only_its_bytes() {
	for k in [4, 16] {
		small, small_len := nhd_allocated_per_call(nhd_wide_row(k))
		large, large_len := nhd_allocated_per_call(nhd_wide_row(2 * k))
		added := u64(large_len - small_len)
		println('nhd: ${k} -> ${2 * k} elements: ${small} -> ${large} bytes a call, canonical ${small_len} -> ${large_len}')
		assert large <= small + 8 * added, '${k} more elements allocated ${large - small} bytes a call for ${added} bytes of text'
	}
}

// cx-core-data#94: a decimal attribute is written by no strict-canonical pass — the
// reader normalizes its image at parse (normalize_decimal_token: no `+`, no
// underscores, the scale and a zero's sign kept) and the emitter alone decides
// bare or glued (cx_attr_scalar; canonical.md §2.5) — so the node lane answers
// for it, with the text lane's address and bytes; so it does for a float. A
// store write of the reference place (`lat=1.000 lon=-0.50`) took the text lane:
// rendered and parsed again (cx-platform-store#59, ~11 % of a write). A built
// decimal whose image is NOT canonical (`+1.50`) is still the text lane's: its
// rendering re-parses to another image.
fn test_a_decimal_or_float_attribute_takes_the_node_lane() {
	for src in ["[place id='p-1' name='Cafe' lat=1.000 lon=-0.50 kind=cafe]", '[doc f=2.5]',
		'[doc z=-0.0 w=0.000 v=-12.250]', '[doc n::decimal=2 m::decimal=-0]', '[doc r=1.5e0 s=-2.0e-3]',
		"[place lat=51.5072 lon=-0.1276 [name 'London'] [pop 8.9e6]]"] {
		d := parse(src) or { panic(err) }
		assert nhd_check(d.elements[0]), 'the node lane refused ${src}'
	}
	for img in ['+1.50', '1_000.5', '01.5', '.5'] {
		n := mk_element(Element{
			name:  'place'
			attrs: [Attribute{
				name:      'lat'
				value:     sv_of(img)
				has_dtype: true
				dtype:     .decimal_type
			}]
		})
		if _, _ := cx_node_hash_doc(n) {
			assert false, 'the node lane answered a built decimal whose image `${img}` is not canonical'
		}
	}
}

// cx-core-data#101: an atom attribute in its canonical spelling (`op=:create`)
// is written by no pass, so it takes the node lane with the text lane's address
// and bytes; before, every typed string was refused and a journal append of a
// [delta op=:create …] rendered, parsed and hashed its text (17 % of the append).
// A built atom whose name would not re-read as that atom (not an [L40] name, or
// a reserved word) is still the text lane's.
fn test_an_atom_attribute_takes_the_node_lane() {
	for src in ["[ev [delta op=:create identity='r-1' [record [id 'r-1'] [name 'Account x'] [email 'u@example.test']]]]",
		'[doc a=:x b=:y_z-1 c=:order.placed]', "[delta op=:update n=3 at='2026-10-10T08:00:00Z']"] {
		d := parse(src) or { panic(err) }
		assert nhd_check(d.elements[0]), 'the node lane refused ${src}'
	}
	for img in ['a b', '1x', 'x.', 'true', 'null'] {
		n := mk_element(Element{
			name:  'delta'
			attrs: [Attribute{
				name:      'op'
				value:     sv_of(img)
				has_dtype: true
				dtype:     .atom_type
			}]
		})
		if _, _ := cx_node_hash_doc(n) {
			assert false, 'the node lane answered a built atom `${img}` that does not re-read as itself'
		}
	}
}

// nhd_floor_per_call answers the bytes the node lane cannot do without for a
// canonical text `canon`: a 256-byte builder that holds it, the answer's copy
// out of the builder, and sha256.sum256 over the bytes in place.
fn nhd_floor_per_call(canon string) u64 {
	calls := 400
	before := gc_total_allocated()
	for _ in 0 .. calls {
		mut b := strings.new_builder(256)
		b.write_string(canon)
		s := b.str()
		_ := sha256.sum256(unsafe { s.str.vbytes(s.len) })
	}
	return (gc_total_allocated() - before) / u64(calls)
}

// cx-platform-store#26 (lever 5): put-docs' prep calls the node lane once a
// put, on up to 16 workers, and its allocations were most of the prep's samples
// in the 1M put-docs profile (the collector's slow path inside them): a call
// made a one-node list and a Document for the node, the digest's hex string,
// and the tagged address by interpolation, besides the bytes it answers. A
// call over a record of child elements without metadata (put-docs' row shape:
// w26.cx's orders) now allocates the floor (the builder, the canonical copy,
// the digest) and the address as one string: at most 96 bytes over the floor
// (the 74-byte address in the allocator's size class). Before: 1,477 bytes a
// call for a 106-byte record over a floor of 737 (740 over). A record of
// attributes (nhd_row(false)) still writes 410 bytes over its floor in the
// attribute writer: not this bound's.
fn test_a_record_costs_the_node_lane_its_bytes_and_one_address() {
	for n in [nhd_row(true), nhd_wide_row(4), nhd_wide_row(16)] {
		per, _ := nhd_allocated_per_call(n)
		_, canon := cx_node_hash_doc(n) or { panic('refused') }
		floor := nhd_floor_per_call(canon)
		println('nhd26: canonical ${canon.len} B: ${per} bytes a call, floor ${floor}')
		assert per <= floor + 96, 'a call over a ${canon.len}-byte record allocated ${per} bytes, ${per - floor} over the floor ${floor}'
	}
}

// https://github.com/cx-home/cx-private/issues/2169 — the admission test: every value kind takes
// the node lane, or is on the list below with the reason a canonical pass writes it. A kind the
// node lane refuses sends every put, append and cx:hash / cx:canonical of a record that carries it
// through render, parse and the passes (cx-core-data#94, #101, cx-core-code#376 each found one
// such kind after a benchmark). Every kind the table admits must answer the text lane's address
// and bytes (nhd_check); every listed kind must be refused, so a change to either side is seen.
const nla_admitted = [
	// attributes, as the reader types them
	'[r n=1]', '[r f=1.5]', '[r b=true]', '[r z=null]', "[r s='x']", '[r d=1.50d]', '[r a=:ok]',
	'[r h=0x3a7b]', "[r t='2026-12-08T10:00:00Z']", '[r n=123456789012345678901234567890]',
	'[r d=2026-12-08]', '[r t=2026-12-08T10:00:00Z]', '[r t=10:00:00]', '[r d=90s]', '[r p=2mo]',
	// attributes with an ascription
	'[r x::int=3]', '[r x::float=1.5]', '[r x::bool=true]', '[r x::decimal=1.50]',
	'[r x::bigint=12345678901234567890123]', '[r x::date=2026-12-08]',
	'[r x::datetime=2026-12-08T10:00:00Z]', '[r x::time=10:00:00]', '[r x::bytes=0x3a7b]',
	'[r x::duration=9s]', '[r x::period=2mo]',
	// children
	'[r 1]', '[r 1.5]', '[r true]', '[r null]', "[r 'text']", '[r hello]', '[r 2026-12-08]',
	'[r 2026-12-08T10:00:00Z]', '[r 10:00:00]', '[r 0x3a7b]', '[r :ok]', '[r 90s]', '[r 1.50d]',
	"[r [a 1] [b 'x']]", '[r x::int 3]', '[r id=#a]',
]

// kind -> why a canonical pass writes it (the text lane's, by design)
const nla_refused = {
	"[r at='2026-10-10T08:00:00+02:00']": 'canonicalize_datetimes rewrites an offset to UTC-Z'
	"[r at='2026-10-10T08:00:00.500Z']":  'canonicalize_datetimes strips trailing fractional zeros'
	'[r t=2026-12-08T10:00:00.500Z]':     'canonicalize_datetimes strips trailing fractional zeros'
	'[r (1, 2, 3)]':                      'canonicalize_collection_literals rewrites a collection literal'
	'[r {a: 1}]':                         'canonicalize_collection_literals rewrites a collection literal'
	'[r [n::int 3]]':                     'an element data type is an annotation the annotation pass judges'
	"[r x::string='a']":                  'an ascription carried in metadata: the annotation pass strips a redundant one'
	'[doc [base #b] [use r=@b]]':         'a reference: canonicalize_ids'
	"[doc xmlns:h='urn:h' [h:p 'x']]":    'a namespace: canonicalize_namespaces'
	'[doc [base &b x=1] [use *b y=2]]':   'an anchor and a merge: resolve_anchors_doc'
}

fn test_every_value_kind_takes_the_node_lane_or_is_listed() {
	mut refused := []string{}
	for src in nla_admitted {
		d := parse(src) or { panic('${src}: ${err}') }
		if !nhd_check(d.elements[0]) {
			refused << src
		}
	}
	for src, why in nla_refused {
		d := parse(src) or { panic('${src}: ${err}') }
		if _, _ := cx_node_hash_doc(d.elements[0]) {
			assert false, 'the node lane answered a listed kind ${src} (listed: ${why}) — take it off the list'
		}
	}
	println('node lane admission: ${nla_admitted.len - refused.len} of ${nla_admitted.len} kinds admitted; ${nla_refused.len} listed')
	assert refused.len == 0, 'the node lane refused ${refused.len} kind(s) neither admitted nor listed: ${refused}'
}
