module code

// cx_canonical_node_lane_test.v — https://github.com/cx-home/cx-core-code/issues/376:
// [$cx:canonical $r] of a decoded six-field record cost 15-18 us against Python's
// json.dumps(sort_keys) at 2.4 us. The verb emitted the value as CX source,
// parsed that source and ran the strict-canonical passes over the parse: the
// re-parse and the passes were ~75 % of the call (pcore371-w1's profile). A
// plain element tree now takes cx-core-data's node lane (cx_node_hash_doc, the
// lane the store's put-doc already hashes by), which writes the same bytes from
// the nodes as they stand.
//   a — a six-field record (text items, and string scalar items as a program
//       builds them) costs cx:canonical and cx:hash no more than the node
//       lane's own allocation plus 512 bytes: no source emission, no parse,
//       no passes (before: the text lane, many KB a call)
//   b — over a corpus of built and parsed values, cx:canonical and cx:hash
//       answer exactly the text lane's bytes and address (the value's cx
//       emission, then cx_text_canonical / cx_text_hash), the values the node
//       lane declines included
import cx

const cnl_fields = [['id', 'rec-000001'], ['name', 'Account 1'],
	['email', 'user1@example.test'], ['amount', '3.701e1'],
	['updated_at', '2026-12-07T10:00:01Z'], ['region', 'us-west']]

fn cnl_record(scalars bool) cx.Node {
	mut items := []cx.Node{cap: cnl_fields.len}
	for f in cnl_fields {
		v := if scalars { cx.mk_string(f[1]) } else { cx.mk_text(f[1]) }
		items << cx.mk_element(cx.Element{
			name:  f[0]
			items: [v]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'record'
		items: items
	})
}

// cnl_text_lane — the text lane's canonical bytes and address of a value: its
// cx emission, read back and canonicalized (the verbs' path before #376)
fn cnl_text_lane(v cx.Node) ?(string, string) {
	src := cx_mod_value_doc_source(v) or { return none }
	canon := cx.cx_text_canonical(src) or { return none }
	addr := cx.cx_text_hash(src) or { return none }
	return canon, addr
}

fn cnl_str(n cx.Node) string {
	assert n.is_scalar_node() && n.scalar_value().is_string(), 'not a string answer: ${render_canonical(n)}'
	return n.scalar_value().string_value()
}

fn cnl_bytes_per_call(v cx.Node, hash bool) u64 {
	calls := 400
	before := gc_total_allocated()
	for _ in 0 .. calls {
		if hash {
			cx_mod_hash([v])
		} else {
			cx_mod_canonical([v])
		}
	}
	return (gc_total_allocated() - before) / u64(calls)
}

fn cnl_node_lane_floor(v cx.Node) u64 {
	calls := 400
	before := gc_total_allocated()
	for _ in 0 .. calls {
		cx.cx_node_hash_doc(v) or { panic('the node lane refused the record') }
	}
	return (gc_total_allocated() - before) / u64(calls)
}

fn test_a_a_record_costs_the_node_lane_not_a_reparse() {
	for scalars in [false, true] {
		rec := cnl_record(scalars)
		floor := cnl_node_lane_floor(rec)
		canon := cnl_bytes_per_call(rec, false)
		hash := cnl_bytes_per_call(rec, true)
		println('cnl a (scalars=${scalars}): node lane ${floor} B a call; cx:canonical ${canon} B, cx:hash ${hash} B')
		assert canon <= floor + 512, 'a: cx:canonical of a six-field record allocated ${canon} bytes a call over a node-lane floor of ${floor} (the value was emitted and parsed again)'
		assert hash <= floor + 512, 'a: cx:hash of a six-field record allocated ${hash} bytes a call over a node-lane floor of ${floor}'
	}
}

fn cnl_corpus() []cx.Node {
	mut out := []cx.Node{}
	out << cnl_record(false)
	out << cnl_record(true)
	// one-item elements whose text or string the emitter must quote, or that
	// read as another type, or that the passes would respell
	for s in ['3.701e1', '123', '-0', 'true', 'false', 'null', 'a b', "it's", 'x"y', 'é ü 日本',
		'2026-12-07T10:00:01Z', '2026-12-07T12:00:01+02:00', '2026-12-07T10:00:01.500Z',
		'10:00:01', '2026-12-07', ':atom', 'a=b', '[x]', '(1, 2)', '$v', 'tab\tin', 'line\nbreak',
		' lead', 'trail ', '', '0x1F', '1_000', 'nan', 'inf', '-inf', '1e400', '#c', '---'] {
		out << cx.mk_element(cx.Element{
			name:  'f'
			items: [cx.mk_text(s)]
		})
		out << cx.mk_element(cx.Element{
			name:  'f'
			items: [cx.mk_string(s)]
		})
		out << cx.mk_element(cx.Element{
			name:  'f'
			attrs: [cx.Attribute{
				name:  'a'
				value: cx.sv_of(s)
			}]
		})
	}
	// mixed content, two items, empty elements, other scalars, nesting
	out << cx.mk_element(cx.Element{
		name:  'p'
		items: [cx.mk_text('a'), cx.mk_text('b')]
	})
	out << cx.mk_element(cx.Element{
		name:  'p'
		items: [cx.mk_string('a'), cx.mk_element(cx.Element{ name: 'q' })]
	})
	out << cx.mk_element(cx.Element{
		name: 'empty'
	})
	out << cx.mk_element(cx.Element{
		name:  'n'
		items: [cx.mk_int(7)]
	})
	out << cx.mk_element(cx.Element{
		name:  'n'
		items: [cx.mk_bool(true)]
	})
	out << cx.mk_element(cx.Element{
		name:  'outer'
		items: [cnl_record(false), cnl_record(true)]
	})
	out << cx.mk_element(cx.Element{
		name:  'ns:x'
		items: [cx.mk_text('v')]
	})
	// values a program reads back from source, attributes typed as the
	// reader types them
	for src in ["[place id='p-1' name='Cafe' lat=1.000 lon=-0.50 kind=cafe]", '[doc n=1 f=2.5 b=true]',
		"[delta op=:create identity='r-1' [record [id 'r-1'] [name 'Account x']]]",
		"[ev at='2026-10-10T08:00:00+02:00' [t '2026-10-10T08:00:00Z']]", '[x [y [z deep]]]',
		'[r id=a1 [ref &a1]]', '[m [?x]]', '[doc z=-0.0 w=0.000 v=-12.250]'] {
		d := cx.parse(src) or { continue }
		for e in d.elements {
			out << e
		}
	}
	// non-elements: the text lane's alone
	out << cx.mk_string('just a string')
	out << cx.mk_int(42)
	out << cx.mk_text('a text')
	return out
}

fn test_b_canonical_and_hash_answer_the_text_lane_bytes() {
	mut node_lane := 0
	for v in cnl_corpus() {
		want_canon, want_addr := cnl_text_lane(v) or {
			// the text lane refuses: the verbs must refuse too
			c := cx_mod_canonical([v])
			assert is_err_node(c), 'b: cx:canonical answered where the text lane refuses: ${render_canonical(v)}'
			continue
		}
		if _, _ := cx.cx_node_hash_doc(v) {
			node_lane++
		}
		got_canon := cnl_str(cx_mod_canonical([v]))
		got_addr := cnl_str(cx_mod_hash([v]))
		assert got_canon == want_canon, 'b: canonical bytes differ for ${render_canonical(v)}:\n${got_canon}\nvs the text lane\n${want_canon}'
		assert got_addr == want_addr, 'b: address differs for ${render_canonical(v)}'
	}
	println('cnl b: the node lane answers ${node_lane} of the corpus values')
}

// https://github.com/cx-home/cx-private/issues/2169 — the admission test, cx:hash / cx:canonical
// side: every value kind a record carries takes the node lane (cx_mod_node_lane: the render-exact
// gate, then cx-core-data's cx_node_hash_doc) with the text lane's bytes and address, or is listed
// with why its emission does not read back as the same tree. A refused kind renders, parses and
// runs the passes on every hash of every record that carries it.
const cnl_admitted = [
	"[r id='r-1' name='Account 1']", '[r n=1 f=1.5]', '[r b=true]', '[r z=null]', '[r d=1.50d]',
	'[r a=:create]', '[r d=2026-12-08]', '[r t=2026-12-08T10:00:00Z]', '[r t=10:00:00]',
	'[r h=0x3a7b]', '[r n=123456789012345678901234567890]', '[r d=90s]', '[r p=2mo]',
	'[r 1]', '[r 1.5]', '[r true]', '[r null]', '[r 2026-12-08]', '[r 2026-12-08T10:00:00Z]',
	'[r :ok]', '[r 1.50d]', "[r [id 'r-1'] [qty 3] [ok true]]",
	"[delta op=:create identity='r-1' at=2026-12-08T10:00:00Z [record [id 'r-1'] [qty 3]]]",
]

const cnl_listed = {
	'[r x::string=a]':                  'an ascription in metadata (the annotation pass judges it)'
	"[r at='2026-10-10T08:00:00+02:00']": 'an offset datetime: the datetime pass rewrites it'
	'[r (1, 2, 3)]':                    'a collection literal: its own pass'
	'[r {a: 1}]':                       'a collection literal: its own pass'
	'[r id=a1 [ref &a1]]':              'an anchor'
	'[r 1 2]':                          'two scalars: the reader joins adjacent scalars differently'
}

fn test_c_every_record_kind_takes_the_node_lane_or_is_listed() {
	mut refused := []string{}
	for src in cnl_admitted {
		d := cx.parse(src) or { panic('${src}: ${err}') }
		v := d.elements[0]
		addr, canon := cx_mod_node_lane(v) or {
			refused << src
			continue
		}
		want_canon, want_addr := cnl_text_lane(v) or { panic('the text lane refused ${src}') }
		assert canon.trim_right('\n') == want_canon.trim_right('\n'), 'c: bytes differ for ${src}: ${canon} vs ${want_canon}'
		assert addr == want_addr, 'c: address differs for ${src}'
	}
	for src, why in cnl_listed {
		d := cx.parse(src) or { continue }
		if _, _ := cx_mod_node_lane(d.elements[0]) {
			assert false, 'c: the node lane answered a listed kind ${src} (${why}) — take it off the list'
		}
	}
	println('cx:hash node lane admission: ${cnl_admitted.len - refused.len} of ${cnl_admitted.len} record kinds admitted; ${cnl_listed.len} listed')
	assert refused.len == 0, 'c: the node lane refused ${refused.len} kind(s) neither admitted nor listed: ${refused}'
}

// https://github.com/cx-home/cx-private/issues/2169 (TRAIN 471's test-profile-gate, cx-194 / cx-196): a
// bytes value is not a kind the reader types from its image — `0x41ff` alone reads back as the int
// 16895 — so its canonical form carries the `::bytes` ascription the text lane writes
// (`[x::bytes 0x41ff]`). The node lane wrote `[x 0x41ff]` for a lone bytes child: another value,
// another address. A bytes value, as a child or an attribute, takes the text lane.
fn test_d_a_bytes_value_takes_the_text_lane() {
	child := cx.mk_element(cx.Element{
		name:  'x'
		items: [bytes_node([u8(0x41), 0xff])]
	})
	attr := cx.mk_element(cx.Element{
		name:  'x'
		attrs: [cx.Attribute{
			name:      'h'
			value:     bytes_node([u8(0x41), 0xff]).scalar_value()
			has_dtype: true
			dtype:     .bytes_type
		}]
	})
	for v in [child, attr] {
		want_canon, want_addr := cnl_text_lane(v) or { panic('the text lane refused a bytes value') }
		if addr, canon := cx_mod_node_lane(v) {
			assert canon.trim_right('\n') == want_canon.trim_right('\n'), 'd: the node lane wrote ${canon} for a bytes value; the text lane writes ${want_canon}'
			assert addr == want_addr, 'd: the node lane answered another address for a bytes value'
		}
	}
	want_child, _ := cnl_text_lane(child) or { panic('text lane') }
	assert want_child.trim_right('\n') == '[x::bytes 0x41ff]', 'd: the text lane of a bytes child is ${want_child}'
}
