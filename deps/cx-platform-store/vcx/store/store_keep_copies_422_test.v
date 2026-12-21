module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// cx-core-code#422 S6 (https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7693185938; the
// S4 audit https://github.com/cx-home/cx-platform-store/issues/174#issuecomment-7693103256): once
// cx_text_hash_doc answers cx.parse_view's tree (S3), its string values are VIEWS of the text it read —
// no terminator, and one kept value keeps that whole text alive. The store keeps strings of that tree in
// two places: the declared range indexes keep attribute and child values for their life (a put's tree
// reaches them through store_follow_fresh), and the wire get-alias-doc hands its tree to the program.
// Neither may keep a string whose bytes lie inside the text the tree was read from. Each test below
// counts such strings by address (`.str` in [text.str, text.str + text.len)) and wants 0.
//
// Which keeps hold a view as written: a value stored in a struct field (an unpacked numeral's RangeEntry)
// or as a map VALUE (intern's `interned[v] = v`, which txt_non's entries then share). The appends to a
// string array (the packed text order's ptexts, a numeral's spelling in pspells) and a map's KEY copy the
// string already: V's `<<` of a string variable writes string_clone (vlib/v/gen/c/infix.v), and map_set
// clones a string key. The tests read those keeps too, so a change of either stays seen.
//
// On a data whose cx_text_hash_doc answers cx.parse's copying tree, every count reads 0 with or without
// the copies; the red reads on a data whose cx_text_hash_doc answers the view tree (S3).

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

struct S6Src {
	lo u64
	hi u64
}

fn s6_src(text string) S6Src {
	return S6Src{
		lo: u64(voidptr(text.str))
		hi: u64(voidptr(text.str)) + u64(text.len)
	}
}

fn (r S6Src) inside(s string) bool {
	if s.len == 0 {
		return false
	}
	a := u64(voidptr(s.str))
	return a >= r.lo && a < r.hi
}

fn (r S6Src) count(ss []string) int {
	mut n := 0
	for s in ss {
		if r.inside(s) {
			n++
		}
	}
	return n
}

// sv: a scalar value's string payload, when it carries one (not a bigint's limbs, a decimal's fixed
// point, parts or octets: string_value() renders those)
fn (r S6Src) sv(v cx.ScalarValue) int {
	if v.vkind == .string_kind && !v.big && !v.dec && !v.parts && !v.oct {
		return if r.inside(v.string_value()) { 1 } else { 0 }
	}
	return 0
}

// node counts the strings of the tree `n` inside the source: names, attribute names and values, text
// and string scalar items, at every depth
fn (r S6Src) node(n cx.Node) int {
	mut c := 0
	if n.is_element() {
		e := n.element()
		if r.inside(e.name) {
			c++
		}
		for a in e.attrs {
			if r.inside(a.name) {
				c++
			}
			c += r.sv(a.value)
		}
		for it in e.items {
			c += r.node(it)
		}
		return c
	}
	if n.is_text_node() {
		if r.inside(n.text_node().value) {
			c++
		}
	} else if n.is_scalar_node() {
		c += r.sv(n.scalar_value())
	}
	return c
}

// S6Keep is what one range index keeps, by site, inside the source
struct S6Keep {
mut:
	num      int // RangeEntry{val: v} of an unpacked numeral (add_doc_node)
	pspells  int // a packed numeral's spelling (pack_add)
	ptexts   int // a packed text (txt_add), and its tids key
	txt_non  int // an unpacked text's entry (txt_add -> intern)
	interned int // the intern table's keys and values (intern)
}

fn (k S6Keep) total() int {
	return k.num + k.pspells + k.ptexts + k.txt_non + k.interned
}

fn (r S6Src) keep(ix &RangeIndex) S6Keep {
	mut k := S6Keep{}
	k.num = r.count(ix.num.map(it.val))
	k.pspells = r.count(ix.pspells)
	k.ptexts = r.count(ix.ptexts)
	for t, _ in ix.tids {
		if r.inside(t) {
			k.ptexts++
		}
	}
	k.txt_non = r.count(ix.txt_non.map(it.val))
	for t, v in ix.interned {
		if r.inside(t) {
			k.interned++
		}
		if r.inside(v) {
			k.interned++
		}
	}
	return k
}

fn s6_ix(ms &MemStore, spec string) &RangeIndex {
	set := unsafe { ms.range_ix }
	for ix in set.ixs {
		if ix.spec == spec {
			return ix
		}
	}
	panic('no range index ${spec}')
}

// A put-doc of a document outside the node lane (a datetime attribute) takes cx_text_hash_doc over its
// canonical text (store_put_prep_doc), and the write's range-index follow reads that tree
// (store_follow_fresh). The test runs the put through store_stdlib_builtin_with with the prep it made
// itself (the path put-doc takes: prep, then the op under the store's lock), so the canonical text the
// tree was read from is in hand. Three specs reach the text keeps: `@name` and `/status` the packed text
// order (ptexts, tids), `@tag` the unpacked text order (txt_non + intern; unpacked by hand after the
// first put, as the 65,537th distinct text unpacks it).
fn test_a_put_docs_range_index_keeps_no_string_of_the_put_text() {
	caps_set_all()
	h := store_open_impl('mem://keep-copies-422', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	specs := ['//doc/@name', '//doc/@tag', '//doc/status']
	if r := store_range_apply(h, specs.join(' ')) {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	ms := store_for_guard(h) or { panic('no store') }
	mut held := []PutPrep{}
	n := 12
	for i in 0 .. n {
		text := '[doc at=2026-10-25T00:00:00.000Z name="name-${i}" tag="tag-${i}" [status "state-${i}"]]'
		d := (cx.parse(text) or { panic('${text}: ${err}') }).elements[0]
		_, lane_hash, _ := store_node_lane(d)
		assert lane_hash == '', '${text}: in the node lane (the put would not read cx_text_hash_doc)'
		args := [h, d]
		prep := store_put_prep(ms, 'store-put-doc', args)
		assert prep.ok && prep.parsed && prep.canonical != '', '${text}: the put prep read no tree'
		held << prep
		r := store_stdlib_builtin_with('store-put-doc', args, prep) or { panic('put-doc: ${err}') }
		assert !is_err_value(r), render_canonical(r)
		if i == 0 {
			// the unpacked text order, as the 65,537th distinct text leaves it
			mut tix := s6_ix(ms, '//doc/@tag')
			tix.txt_unpack()
		}
	}
	mut bad := []string{}
	for spec in specs {
		ix := s6_ix(ms, spec)
		assert ix.built_len == n, '${spec}: the write follow folded ${ix.built_len} of ${n} documents'
		mut k := S6Keep{}
		for p in held {
			got := s6_src(p.canonical).keep(ix)
			k.num += got.num
			k.pspells += got.pspells
			k.ptexts += got.ptexts
			k.txt_non += got.txt_non
			k.interned += got.interned
		}
		println('S6 put ${spec}: kept strings inside the put texts: ptexts+tids ${k.ptexts} txt_non ${k.txt_non} interned ${k.interned} num ${k.num} pspells ${k.pspells} (tpacked ${ix.tpacked}; ptexts ${ix.ptexts.len} txt_non ${ix.txt_non.len} interned ${ix.interned.len})')
		if k.total() > 0 {
			bad << '${spec} ${k.total()} (ptexts+tids ${k.ptexts} txt_non ${k.txt_non} interned ${k.interned})'
		}
	}
	// every keep was reached: a 0 above is a copy, not a site the puts missed
	assert s6_ix(ms, '//doc/@name').ptexts.len == n && s6_ix(ms, '//doc/status').ptexts.len == n
	assert s6_ix(ms, '//doc/@tag').txt_non.len == n && s6_ix(ms, '//doc/@tag').interned.len == n
	assert bad.len == 0, 'the range indexes keep strings inside a put text: ${bad.join('; ')}'
}

// The numeral keeps — an unpacked numeral's entry (add_doc_node's RangeEntry) and a packed numeral's
// spelling (pack_add's pspells). The data reader copies a numeral token (an int, a decimal, a bigint is
// built from the token's bytes, not a view), so no put tree hands these keeps a view today; the test
// hands them one: a cx.parse_view tree whose string attribute values (views of its text) are ascribed
// decimal, as a typed attribute reads, given to add_doc_node directly. `@w` holds a numeral past i64
// (the index unpacks and keeps the strings), `@v` spellings its key does not render (`7.0`).
fn test_the_numeral_keeps_hold_their_own_copies() {
	caps_set_all()
	h := store_open_impl('mem://keep-copies-422-num', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/@w //doc/@v') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	ms := store_for_guard(h) or { panic('no store') }
	mut wix := s6_ix(ms, '//doc/@w')
	mut vix := s6_ix(ms, '//doc/@v')
	texts := [
		'[doc w="123456789012345678901234.5" v="1.5"]',
		'[doc w="223456789012345678901234.5" v="2.25"]',
		'[doc w="323456789012345678901234.5" v="7.0"]',
		'[doc w="423456789012345678901234.5" v="9.10"]',
	]
	mut wk := S6Keep{}
	mut vk := S6Keep{}
	mut views := 0
	mut docs := []cx.Document{}
	for i, text in texts {
		d := cx.parse_view(text) or { panic('${text}: ${err}') }
		docs << d
		src := s6_src(text)
		mut e := d.elements[0].element()
		for j in 0 .. e.attrs.len {
			if src.inside(e.attrs[j].value.string_value()) {
				views++
			}
			e.attrs[j].has_dtype = true
			e.attrs[j].dtype = .decimal_type
		}
		wix.add_doc_node(i, d.elements[0])
		vix.add_doc_node(i, d.elements[0])
	}
	for text in texts {
		src := s6_src(text)
		w := src.keep(wix)
		v := src.keep(vix)
		wk.num += w.num
		vk.pspells += v.pspells
		vk.num += v.num
	}
	println('S6 numerals: ${views} view values given; @w num ${wix.num.len} kept, ${wk.num} inside the texts; @v pspells ${vix.pspells.len} kept, ${vk.pspells} inside the texts (num ${vk.num})')
	assert views == 2 * texts.len, 'the parse_view tree gave ${views} views (the test hands the keeps no view)'
	assert !wix.packed && wix.num.len == texts.len, '@w: packed ${wix.packed}, ${wix.num.len} numerals kept'
	assert vix.packed && vix.pspells.len > 1, '@v: packed ${vix.packed}, ${vix.pspells.len} spellings kept'
	assert wk.num == 0, '@w keeps ${wk.num} numerals inside the texts'
	assert vk.pspells + vk.num == 0, '@v keeps ${vk.pspells} spellings inside the texts'
	assert docs.len == texts.len // the sources stay alive while the counts read them
}

// The wire get-alias-doc's text step (gad_wire_doc: the reply's text and the address the daemon read;
// store_get_alias_doc_onehash_test.v calls it the same way) answers the document to the program, which
// may keep it as long as it likes and hand its values to C by pointer: no string of the answer may lie
// inside the reply text. The tombstone it answers verbatim too.
fn test_a_wire_get_alias_doc_answers_a_tree_that_owns_its_strings() {
	texts := [
		'[doc id="d1" name="alpha beta" [status "held"] [note "a b c"] [tags [t one] [t two]]]',
		'[row id=r7 at=2026-10-25T00:00:00.000Z [customer c1] [total "37.01"] [status open]]',
	]
	for text in texts {
		hash := cx.cx_text_hash(text) or { panic('hash: ${err}') }
		r := gad_wire_doc(hash, text)
		assert !is_err_value(r), render_canonical(r)
		assert render_canonical(r) == render_canonical((cx.parse(text) or { panic('p') }).elements[0])
		got := s6_src(text).node(r)
		println('S6 get-alias-doc: ${got} strings of the answer inside the reply text (${text.len} B)')
		assert got == 0, 'the answered tree keeps ${got} strings inside the reply text'
	}
	other := cx.cx_text_hash('[doc id=d3 [n 3]]') or { panic('hash') }
	tomb := '[erased hash="${other}" reason="lawful shred"]'
	t := gad_wire_doc(other, tomb)
	assert !is_err_value(t) && t.is_element() && t.element().name == 'erased', render_canonical(t)
	tg := s6_src(tomb).node(t)
	println('S6 get-alias-doc tombstone: ${tg} strings inside the reply text')
	assert tg == 0, 'the answered tombstone keeps ${tg} strings inside the reply text'
}
