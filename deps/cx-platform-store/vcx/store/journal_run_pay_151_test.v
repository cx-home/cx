// journal_run_pay_151_test.v — cx-platform-store#151 piece P11 jrn-payload-direct (ADDENDUM 6
// F1, design-store151d): a laned append's payload — its strict-canonical text and its content
// address — is written in one pass from the event node and hashed with the ARMv8 SHA-256 block,
// with no render-then-hash (cx.NodeHashScratch.hash_doc: the class walks, the emitter into a
// builder, a scalar SHA-256 in V). The bytes do not move: wherever jrn_run_payload answers, the
// text and the address are today's (g_jrn_run_exp bit 8 is the old path) and the address is the
// text lane's of the event's rendering (cx_text_hash) and jrn_run_payload_addr of the text — over
// the store's conformance corpus (every element of every document), every int / bool spelling P8
// probed, the #75 sync record shapes, attribute spellings that quote or fall back, nodes as
// parsed, as the daemon receives them (ast_bin) and as a program builds them. Gate: the payload
// of the 12,000-row's record <= 4 K instructions (ADDENDUM 6: ~17 K, 33 % of a file:// append).
module store

import code { render_canonical }
import cx
import os

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

// this thread's instructions (macOS; 0 elsewhere: no counter, the gate is not read there)
fn jpt_instr() u64 {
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

fn jpt_wire(n cx.Node) cx.Node {
	b := cx.emit_ast_bin(cx.Document{
		elements: [n]
	})
	d := cx.bin_to_doc(b) or { panic('ast_bin: ${err}') }
	return d.elements[0]
}

// jpt_old — today's jrn_run_payload (the direct writer off)
fn jpt_old(n cx.Node) ?(string, string) {
	saved := g_jrn_run_exp
	g_jrn_run_exp = saved | 8
	defer {
		g_jrn_run_exp = saved
	}
	return jrn_run_payload(n)
}

// jpt_check — jrn_run_payload(n) is today's, byte for byte, and its address is the text lane's;
// whether it answered
fn jpt_check(n cx.Node) bool {
	canon, addr := jrn_run_payload(n) or {
		_, _ := jpt_old(n) or { return false }
		assert false, 'the payload path refused what it took before: ${render_canonical(n)}'
		return false
	}
	ocanon, oaddr := jpt_old(n) or {
		assert false, 'the payload path took what it refused before: ${render_canonical(n)}'
		return false
	}
	src := render_canonical(n)
	assert canon == ocanon, 'canonical text moved for ${src}:\n${canon}\n-- was --\n${ocanon}'
	assert addr == oaddr, 'address moved for ${src}: ${addr} vs ${oaddr}'
	assert addr == jrn_run_payload_addr(canon), 'address is not the text\'s for ${src}'
	want := cx.cx_text_hash(src) or {
		assert false, 'the payload answered where the text lane refuses: ${src}'
		return true
	}
	assert addr == want, 'address is not the text lane\'s for ${src}: ${addr} vs ${want}'
	return true
}

fn jpt_walk(n cx.Node, mut out []cx.Node) {
	if !n.is_element() {
		return
	}
	out << n
	for it in n.element().items {
		jpt_walk(it, mut out)
	}
}

// jpt_pad — a message's 1 KB of text
const jpt_pad = 'x'.repeat(1024)

const jpt_shapes = [
	'[delta op=:create identity="r-1" [record [id "r-1"] [n 1]]]',
	'[delta op=:create identity="r-11999" [record [id "r-11999"] [n 11999]]]',
	'[record [id "r-1"] [n 1]]',
	'[record [id r-17] [name "amber basin"] [qty 42] [active true] [score -7]]',
	'[r [n 9223372036854775807]]',
	'[r [n -9223372036854775808]]',
	'[r [n 1] [m 2]]',
	'[r [n true]]',
	'[r [n false]]',
	"[ev i='0' pad=pp]",
	'[ev]',
	'[ev a=b]',
	'[ev [a]]',
	'[ev [a] [b c=d]]',
	'[ev x=1 y=-2 z=0]',
	"[ev s='1' t='-2' u='007' v='1.5' w='true' x='null' y='2024-01-01' z='12:30:00']",
	"[ev s='1h' t='0x1f' u='1e5' v=':a' w='@r' x='a b' y='' z='a=b']",
	'[ev op=:update k=:a-b]',
	'[ev name=alpha.beta path=a/b/c plus=a+b colon=a:b under=_x]',
	'[ev u=é v=naïve w=日本]',
	'[ev [t hello]]',
	'[ev [t "hello world"]]',
	"[ev [t '1']]",
	"[ev [t 'true']]",
	"[ev [t '-x']]",
	'[ev [t a=b]]',
	'[ev [t "x [y]"]]',
	'[ev [deep [deeper [deepest v=1 [leaf z]]]]]',
	'[ev a=1 [b 2] [c x]]',
	'[ev [t 1.5]]',
	'[ev [t 2024-01-01T00:00:00Z]]',
	'[ev d=1.50 f=2.5]',
	'[ev [t x] [u y]]',
	'[ev text [b x]]',
	'[ev [n 1 2]]',
	'[ev [n 0x1f]]',
	// cx-platform-store#213: attribute strings past a plain run, and instants
	"[ev a='cx.orders.*' b='x > y' c='a,b;c' d='(x)' e='{k}' f='50%' g='#t' h='\$v' i='~' j='a=b']",
	"[ev a='[x]' b='a]b' c='it' d='@ref' e=':atom' f=':a=1' g='-1' h='+5' i='-1.5' j='-x' k='*' l='?']",
	'[ev a="it\'s" b=\'say "x"\' c="a b" d=" a" e="a " f="a  b" g="a\\\\b"]',
	"[ev at='2026-12-16T19:37:47.575304Z']",
	"[ev at='2026-12-16T19:37:47Z' b='2026-12-16T19:37:47.5Z' c='2026-12-16T19:37:47.123456789Z']",
	"[ev at='2026-12-16T19:37:47.50Z']",
	"[ev at='2026-12-16T19:37:47.000Z']",
	"[ev at='2026-12-16T19:37:47+05:00']",
	"[ev at='2026-12-16T19:37:47.5']",
	"[ev at='2026-12-16t19:37:47z']",
	"[ev at='2026-12-16 19:37:47Z']",
	"[ev at='2026-02-30T19:37:47Z']",
	"[ev at='2026-12-16T24:00:00Z' b='2026-12-16T23:59:60Z']",
	"[ev at='0000-01-01T00:00:00Z' b='0001-01-01T00:00:00Z' c='9999-12-31T23:59:59.999Z']",
	"[ev at='12:30:00.5' b='12:30:00.50' c='2024-01-01' d='1h']",
	"[ev at='1 x' b='1*' c='2026*' d='0x1f*']",
	// cx-platform-store#218: atom items, alone and beside elements and runs
	"[do :cx.orders [order k='1' 'x y']]",
	'[do :orders [order a]]',
	"[do [order a] :cx.orders]",
	"[do [order a] :cx.orders [order b]]",
	"[do :cx.orders 'a b' [order a]]",
	"[do 'a b' :cx.orders]",
	'[do :a :b]',
	'[do :a.b-c_d.e1 [x 1]]',
	'[state :open]',
	'[state :cx.orders]',
	'[ev [state :open] [n 1]]',
	'[state :true]',
	'[do :true [x a]]',
	'[do :false [x a]]',
	'[do :null [x a]]',
	'[do :a. [x a]]',
	'[do :a..b [x a]]',
	'[do :1a [x a]]',
	'[do :é [x a]]',
	'[do :a/b [x a]]',
	'[do :a:b [x a]]',
	'[do :-a [x a]]',
	'[do :_a [x a]]',
	'[do :A.B [x a]]',
	// cx-platform-fabric#33 slice C: the bus event with an int attribute, int and bool items
	// beside child elements
	'[do :cx.orders [order k=17 ' + jpt_pad + ']]',
	'[do 7 [x a]]',
	'[do -7 [x a]]',
	'[do 0 [x a]]',
	'[do 9223372036854775807 [x a]]',
	'[do -9223372036854775808 [x a]]',
	'[do 9223372036854775808 [x a]]',
	'[do true [x a]]',
	'[do false [x a]]',
	'[do null [x a]]',
	'[do 1 2 [x a]]',
	'[do 1 true [x a]]',
	'[do true 1 [x a] [y b]]',
	'[do 1 :a [x a]]',
	'[do :a 1 [x a]]',
	"[do 'a b' 1 [x a]]",
	"[do 1 'a b' [x a]]",
	"[do '1' 1 [x a]]",
	"[do 1 '1' [x a]]",
	'[do 1 abc [x a]]',
	'[do abc 1 [x a]]',
	'[do [x a] 1]',
	'[do [x a] 1 2]',
	'[do [x a] true [y b]]',
	'[do 0x1f [x a]]',
	'[do 1_000 [x a]]',
	'[do 007 [x a]]',
	'[do +1 [x a]]',
	'[do -0 [x a]]',
	'[do 1.5 [x a]]',
	'[do 1 1.5 [x a]]',
	'[do 1h [x a]]',
	'[do 2024-01-01 1 [x a]]',
	'[do 1 2 3]',
	'[do 1 true]',
	'[do true false]',
	'[do 1, 2, 3]',
	'[do [x 1 [y 2]] 3]',
]

// every int / bool spelling P8 probed (store_node_lane_int_151_test.v)
const jpt_p8 = ['1', '-7', '+1', '-0', '0', '007', '0x1f', '0o17', '0b101', '1_000',
	'9223372036854775807', 'true', 'false', '1 2', '1 true', '1 [k v]', '[k v] 2']

// jpt_nodes — the corpus: every element of the store's conformance documents, the shapes, P8's
// spellings and built records
fn jpt_nodes() []cx.Node {
	mut nodes := []cx.Node{}
	dir := os.join_path(os.dir(@FILE), '..', '..', 'conformance', 'platform')
	mut docs := 0
	for f in os.ls(dir) or { panic(err) } {
		if !f.ends_with('.cxd') {
			continue
		}
		text := os.read_file(os.join_path(dir, f)) or { panic(err) }
		d := cx.parse(text) or { continue }
		docs++
		for e in d.elements {
			jpt_walk(e, mut nodes)
		}
	}
	assert docs >= 3, 'the store corpus did not parse (${docs} documents)'
	mut shapes := 0
	for src in jpt_shapes {
		// a source the reader refuses is no event (the writer never sees it)
		d := cx.parse(src) or { continue }
		nodes << d.elements[0]
		shapes++
	}
	assert shapes >= jpt_shapes.len - 3, 'the shape list did not parse (${shapes} of ${jpt_shapes.len})'
	for v in jpt_p8 {
		d := cx.parse('[r [id r-1] [n ${v}]]') or { continue }
		nodes << d.elements[0]
	}
	for it in [cx.mk_int(5), cx.mk_int(-1), cx.mk_int(0), cx.mk_bool(true), cx.mk_bool(false),
		cx.mk_string('r-1'), cx.mk_string('1'), cx.mk_text('r-1')] {
		nodes << cx.mk_element(cx.Element{
			name:  'r'
			attrs: [cx.Attribute{
				name:  'id'
				value: cx.sv_of('r-1')
			}]
			items: [cx.mk_element(cx.Element{
				name:  'id'
				items: [cx.mk_text('r-1')]
			}), cx.mk_element(cx.Element{
				name:  'n'
				items: [it]
			})]
		})
	}
	return nodes
}

fn test_a_payload_is_todays_bytes_and_address_over_the_corpus_and_the_spellings() {
	nodes := jpt_nodes()
	mut answered := 0
	mut total := 0
	for n in nodes {
		for m in [n, jpt_wire(n)] {
			total++
			if jpt_check(m) {
				answered++
			}
		}
	}
	println('P11 payloads checked: ${total} nodes (${nodes.len} x 2 forms), ${answered} answered, every one today\'s bytes and the text lane\'s address')
	assert answered > 100
}

// cx-platform-store#218: atom items whose name no CX text spells back as the same atom. A program
// cannot make most of them (cx.mk_atom refuses the name) and the wire refuses them, so they are
// checked as nodes only: the writer leaves them to the node path, the others it writes as that does
fn test_an_atom_item_is_written_only_where_its_text_reads_back_218() {
	for name in ['cx.orders', 'open', 'A.b-c_d', 'true', 'false', 'null', '', 'a b', 'a]b', 'a.',
		'.a', 'a..b', '1', '1a', '-a', '_a', 'a/b', 'a:b', 'é', 'a\nb'] {
		atom := cx.mk_scalar(.atom_type, cx.sv_of(name))
		order := cx.mk_element(cx.Element{
			name:  'order'
			items: [cx.mk_text('x y')]
		})
		for items in [[atom, order], [order, atom], [atom]] {
			n := cx.mk_element(cx.Element{
				name:  'do'
				items: items
			})
			mut w := jrn_pay_batch()
			wrote := if _, _ := w.pay(n) { true } else { false }
			assert wrote == (name in ['cx.orders', 'open', 'A.b-c_d']), 'atom `${name}` among ${items.len} items: written ${wrote}'
			if wrote {
				assert jpt_check(n), 'atom `${name}`: the payload path did not answer'
			}
		}
	}
}

// cx-platform-fabric#33 slice C: of 1,000 appends of a body of plain scalars ahead of a 1 KB
// child element, how many the one-pass writer refuses (g_jrn_pay_node: the payloads that took
// the node path). The bus event `[do :cx.orders [order k=<n> <1 KB>]]` is the connector's
fn test_the_writer_answers_a_body_of_plain_scalars_ahead_of_a_child_element_33() {
	mut refused := []string{}
	for lead in [':cx.orders', "'cx.orders'", '7', '-7', 'true', 'false', ":cx.orders 7 true 'a b'"] {
		mut evs := []cx.Node{cap: 1000}
		for i in 0 .. 1000 {
			d := cx.parse('[do ${lead} [order k=${i} ${jpt_pad}]]') or { panic(err) }
			evs << d.elements[0]
		}
		before := g_jrn_pay_node
		for ev in evs {
			_, _ := jrn_run_payload(ev) or { panic('no payload for lead ${lead}') }
		}
		n := g_jrn_pay_node - before
		println('C33 [do ${lead} [order k=<n> <1 KB>]]: the writer refused ${n} of ${evs.len} appends')
		if n != 0 {
			refused << lead
		}
		assert jpt_check(evs[17])
		assert jpt_check(jpt_wire(evs[17]))
	}
	assert refused.len == 0, 'the writer refused: ${refused}'
}

// cx-platform-fabric#33 slice C: a long body of ints beside a child element is written in one
// pass — ten times the ints cost about ten times the instructions (a look through the body at
// every int would cost a hundred times), with the child first, last and in the middle
fn test_a_long_body_of_ints_beside_a_child_element_is_one_pass_33() {
	child := cx.mk_element(cx.Element{
		name:  'x'
		items: [cx.mk_text('a')]
	})
	for at in [0, 50, 100] {
		mut cost := []u64{}
		for n in [5000, 50000] {
			k := n * at / 100
			mut items := []cx.Node{cap: n + 1}
			for i in 0 .. n {
				if i == k {
					items << child
				}
				items << if i % 2 == 0 { cx.mk_int(i % 10) } else { cx.mk_bool(true) }
			}
			if k == n {
				items << child
			}
			ev := cx.mk_element(cx.Element{
				name:  'do'
				items: items
			})
			mut w := jrn_pay_batch()
			mut best := u64(0)
			for pass in 0 .. 3 {
				w.pos = 0
				i0 := jpt_instr()
				assert w.el(ev, 0), 'the writer refused ${n} ints with a child at ${at} %'
				d := jpt_instr() - i0
				if pass == 0 || d < best {
					best = d
				}
			}
			cost << best
		}
		println('C33 ints beside a child at ${at} %: ${cost[0]} instructions for 5,000, ${cost[1]} for 50,000')
		assert cost[1] <= cost[0] * 15, 'child at ${at} %: ${cost[0]} instructions for 5,000 ints, ${cost[1]} for 50,000'
	}
	// 50,000 ints are past a laned payload's 64 KB: the answer is compared at 30,000 (60 KB)
	mut items := []cx.Node{cap: 30001}
	for i in 0 .. 30000 {
		items << cx.mk_int(i % 10)
	}
	items << child
	ev := cx.mk_element(cx.Element{
		name:  'do'
		items: items
	})
	before := g_jrn_pay_node
	assert jpt_check(ev), '30,000 ints ahead of a child took no payload'
	// jpt_check's second call is the node path's, asked for by the test
	assert g_jrn_pay_node - before == 1, 'the writer refused 30,000 ints ahead of a child'
}

// every payload the writer does not answer takes today's node path unchanged: jrn_run_payload's
// text and address are jrn_run_payload_node's, or both refuse (design-store151d JUDGED 19:36 (1))
fn test_a_payload_the_writer_refuses_is_the_node_paths() {
	mut wrote := 0
	mut fell := 0
	mut refused := 0
	for n in jpt_nodes() {
		for m in [n, jpt_wire(n)] {
			mut w := jrn_pay_batch()
			if _, _ := w.pay(m) {
				wrote++
				continue
			}
			t, a := jrn_run_payload(m) or {
				_, _ := jrn_run_payload_node(m) or {
					refused++
					continue
				}
				assert false, 'refused where the node path answers: ${render_canonical(m)}'
				continue
			}
			nt, na := jrn_run_payload_node(m) or {
				assert false, 'answered where the node path refuses: ${render_canonical(m)}'
				continue
			}
			assert t == nt, 'a fallback\'s text is not the node path\'s: ${render_canonical(m)}'
			assert a == na, 'a fallback\'s address is not the node path\'s: ${render_canonical(m)}'
			fell++
		}
	}
	println('P11 fallbacks: ${wrote} payloads written by the writer, ${fell} took the node path (text + address equal), ${refused} refused by both')
	assert wrote > 0 && fell > 0
}

// a seeded generated corpus inside the writer's class (and at its edges): records of plain-run,
// digit, atom and int attributes, child elements to depth 3, one text / quoted string / int / bool
// item — every one the writer answers is jrn_run_payload_node's text and address, byte for byte
struct JptGen {
mut:
	x u64 = 0x9e3779b97f4a7c15
}

fn (mut g JptGen) n(k int) int {
	g.x ^= g.x << 13
	g.x ^= g.x >> 7
	g.x ^= g.x << 17
	return int(g.x % u64(k))
}

const jpt_names = ['a', 'id', 'name', 'r', 'x_y', 'k9', 'Rec', 'op', 'n', 'v-1']
const jpt_runs = ['r-1', 'r-11999', 'amber', 'a.b', 'a:b', 'a/b', 'x+y', 'é', '日本', 'e5', 'inf', 'P1D',
	'T1', 'Zz', '_x', '.5', '1h', '1.5', '2024-01-01', '12:30:00', '0x1f', '1_000', '1e5', 'true', 'null',
	'abc123', 'r-0', 'q', 'A-Z', 'cx.orders.*', 'a b', 'a>b', 'x,y', '-1', '@r', ':a', 'a[b', '50%', '#t', '\$v',
	'2026-12-16T19:37:47.575304Z', '2026-12-16T19:37:47Z', '2026-12-16T19:37:47.50Z', '1*', '*']
const jpt_digits = ['0', '7', '007', '42', '9223372036854775807', '-3']

fn (mut g JptGen) value() string {
	return match g.n(5) {
		0 { "'" + jpt_digits[g.n(jpt_digits.len)] + "'" }
		1 { ':' + ['create', 'update', 'a-b', 'x1'][g.n(4)] }
		2 { jpt_digits[g.n(jpt_digits.len)] }
		else { '"' + jpt_runs[g.n(jpt_runs.len)] + '"' }
	}
}

fn (mut g JptGen) el(depth int) string {
	mut s := '[' + jpt_names[g.n(jpt_names.len)]
	na := g.n(4)
	for i in 0 .. na {
		s += ' ' + jpt_names[(g.n(jpt_names.len) + i) % jpt_names.len] + '${i}=' + g.value()
	}
	body := if depth >= 3 { g.n(3) } else { g.n(5) }
	match body {
		0 {}
		1 {
			s += ' ' + match g.n(4) {
				0 { jpt_runs[g.n(jpt_runs.len)] }
				1 { '"' + jpt_runs[g.n(jpt_runs.len)] + '"' }
				2 { jpt_digits[g.n(jpt_digits.len)] }
				else { ['true', 'false'][g.n(2)] }
			}
		}
		2 {
			s += ' ' + jpt_digits[g.n(jpt_digits.len)]
		}
		4 {
			// plain scalars beside a child element, in any order (cx-platform-fabric#33)
			k := 1 + g.n(3)
			at := g.n(k + 1)
			for i in 0 .. k + 1 {
				s += ' ' + if i == at {
					g.el(depth + 1)
				} else {
					match g.n(4) {
						0 { jpt_digits[g.n(jpt_digits.len)] }
						1 { ['true', 'false'][g.n(2)] }
						2 { ':' + ['cx.orders', 'open', 'a-b', 'x1'][g.n(4)] }
						else { '"' + jpt_runs[g.n(jpt_runs.len)] + '"' }
					}
				}
			}
		}
		else {
			for _ in 0 .. 1 + g.n(3) {
				s += ' ' + g.el(depth + 1)
			}
		}
	}
	return s + ']'
}

fn test_a_generated_corpus_in_the_writers_class_is_the_node_paths_bytes() {
	mut g := JptGen{}
	mut wrote := 0
	mut total := 0
	for _ in 0 .. 20000 {
		src := g.el(0)
		d := cx.parse(src) or { continue }
		for m in [d.elements[0], jpt_wire(d.elements[0])] {
			total++
			mut w := jrn_pay_batch()
			t, a := w.pay(m) or { continue }
			nt, na := jrn_run_payload_node(m) or {
				assert false, 'the writer answered where the node path refuses: ${src}'
				continue
			}
			assert t == nt, 'text differs for ${src}:\n${t}\n-- node path --\n${nt}'
			assert a == na, 'address differs for ${src}'
			wrote++
		}
	}
	println('P11 generated corpus: ${total} payloads, ${wrote} written by the writer, every one the node path\'s text + address')
	assert wrote * 3 >= total, 'the writer answered ${wrote} of ${total}'
}

// the writer's shortcut for a letter-led plain run (jrn_pay_autotypes) answers as
// cx_would_autotype does
fn test_a_letter_led_run_autotypes_as_the_core_says() {
	mut runs := ['r-1', 'r-11999', 'a', 'Z', 'e5', 'E5', 'e', 'inf', 'nan', 'NaN', 'Infinity', 'P1D',
		'PT1H', 'T12:00:00', 'h1', 'x1h', 'a:b', 'a/b', 'a+b', 'a.b', 'a_b', 'true', 'false', 'null',
		'True', 'NULL', 'tru', 'nulls', 'd2024-01-01', 'Z12', 'mo1', 'ms', 'b101', 'o17', 'x1f',
		'create', 'amber', 'r-0x1f', 'a1e5', 'é', '1', '007', '0x1f', '.5', '_1', '1h30m', '2024-01-01',
		'12:30:00', '1_000', '1e5', '1.5']
	for c in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ' {
		for tail in ['', '1', '1h', '12:00:00', '-1', '.5', 'e5', '1_0', 'x1f', ':a'] {
			runs << c.ascii_str() + tail
		}
	}
	for s in runs {
		if !jrn_pay_plain_run(s) {
			continue
		}
		assert jrn_pay_autotypes(s) == cx.cx_would_autotype(s), 'autotype differs for ${s}'
	}
}

// the gate: the 12,000-row's record (zz_p9s_row_151_test.v's jrp_event) costs <= 4 K
// instructions a payload on the appending thread (min of 5 passes over 2,000 records) — read in
// a -prod arm64 build, as the box-p rows are; any arm64 build (the suite's debug one) holds the writer
// at a third of today's path or less in the same run
fn test_the_payload_of_a_row_record_is_at_most_4k_instructions() {
	mut evs := []cx.Node{cap: 2000}
	for i in 0 .. 2000 {
		evs << (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]') or {
			panic('parse')
		}).elements[0]
	}
	for ev in evs[..200] {
		_, _ := jrn_run_payload(ev) or { panic('the row record took no payload') }
	}
	mut best := u64(0)
	for pass in 0 .. 5 {
		i0 := jpt_instr()
		for ev in evs {
			_, _ := jrn_run_payload(ev) or { panic('p') }
		}
		d := jpt_instr() - i0
		if pass == 0 || d < best {
			best = d
		}
	}
	mut obest := u64(0)
	for pass in 0 .. 3 {
		i0 := jpt_instr()
		for ev in evs {
			_, _ := jpt_old(ev) or { panic('p') }
		}
		d := jpt_instr() - i0
		if pass == 0 || d < obest {
			obest = d
		}
	}
	// the parts: the batch writer as jrn_run_all_payloads holds it (the row's path), the writer's
	// text alone, and the node lane's class walk (jrn_run_exact) for scale
	mut bbest := u64(0)
	mut ebest := u64(0)
	mut xbest := u64(0)
	for pass in 0 .. 5 {
		mut w := jrn_pay_batch()
		i0 := jpt_instr()
		for ev in evs {
			_, _ := jrn_run_payload_w(mut w, ev) or { panic('p') }
		}
		i1 := jpt_instr()
		for ev in evs {
			w.pos = 0
			assert w.el(ev, 0)
		}
		i2 := jpt_instr()
		for ev in evs {
			assert jrn_run_exact(ev)
		}
		i3 := jpt_instr()
		if pass == 0 || i1 - i0 < bbest {
			bbest = i1 - i0
		}
		if pass == 0 || i2 - i1 < ebest {
			ebest = i2 - i1
		}
		if pass == 0 || i3 - i2 < xbest {
			xbest = i3 - i2
		}
	}
	println('P11 parts a row record: batch writer ${f64(bbest) / evs.len:.0}, its text alone ${f64(ebest) / evs.len:.0}, jrn_run_exact ${f64(xbest) / evs.len:.0}')
	per := f64(best) / evs.len
	oper := f64(obest) / evs.len
	println('P11 payload instructions a row record: ${per:.0} (today\'s path ${oper:.0})')
	if best == 0 {
		println('P11 no instruction counter on this box: the gate is not read here')
		return
	}
	// off arm64 the writer hashes with crypto.sha256 (no ARMv8 step): box-d3 x86 -prod 17,199
	// against today's 19,601, debug 114,924 against 100,226 — the bytes are the same, the gate is arm64's
	$if arm64 {
		assert per * 3.0 <= oper, 'payload ${per:.0} instructions a record, over a third of today\'s path ${oper:.0}'
	}
	$if prod && arm64 {
		bper := f64(bbest) / evs.len
		assert per <= 4000.0, 'payload ${per:.0} instructions a record (gate 4 K; today\'s path ${oper:.0})'
		assert bper <= 4000.0, 'the batch writer ${bper:.0} instructions a record (gate 4 K)'
	}
}
