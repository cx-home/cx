module code

import cx
import os

// CX_PEL=0: no plans (every .wlit literal by eval_literal, as before) — the A/B arm
const pel_off = os.getenv('CX_PEL') == '0'
const pel_trace = os.getenv('CX_PEL_TRACE') == '1'

// CX_PEL_COMP=0: no plan for a [?element] literal (eval_computed_name_element, as
// before) — the A/B arm
const pel_comp_off = os.getenv('CX_PEL_COMP') == '0'

// CX_PEL_KIDS=0: plans without cut 2's tree nodes (pel_build over bound names)
const pel_kids_off = os.getenv('CX_PEL_KIDS') == '0'

// A plain element literal built by the tree's walker hole without the walker's
// head ladder (https://github.com/cx-home/cx-core-code/issues/455).
//
// The compiled tree hands an element literal whose items read the def's names —
// the record a page yields, `[row [id [$concat "o-" [$string $i]]] [at '…']]` — to
// a .wlit hole, and exec_wlit_x evaluated it with eval_literal: per element
// eval_cx_element_inner's head ladder (a computed name, a typed head, the
// operator / cast / meta-of / loop / logic heads), then
// eval_packed_child_construct's frame buffers and row layout, then
// eval_dc_body_items' per-item directive and bare-word tests. For 100,000 such
// rows that was 16.3 K instructions a row against Python's 2.4 K for the tuple.
//
// PElPlan is that literal decided once, when the tree is made: its name, and
// per item a constant (a bare text run, a scalar literal: its node, made once),
// a nested plain element (its own plan), or an expression the walker evaluates
// (eval_node, as eval_dc_body_items does). pel_build makes the element from it
// with eval_dc_body_items' content rules on each evaluated item (an empty
// sequence contributes nothing, a non-empty one refuses, an err propagates, an
// err inside an adopted collection propagates) and eval_packed_child_construct's
// body rule (classify_body_value) and packed layout. A literal any part of
// which the walker decides by more than this (attributes, slots, a path, a
// computed name or typed head, a head the ladder answers for, a directive, a
// comprehension, a spread, a bare word, a written sequence or `[err …]`) has no
// plan and is evaluated by eval_literal as before.

@[heap]
struct PElPlan {
	name string
mut:
	// per item: 0 a constant (vals[i]), 1 a nested plain element (subs[i]),
	// 2 an expression (items[i], eval_node)
	kinds []u8
	vals  []cx.Node
	subs  []&PElPlan
	items []cx.ProgramNode
	// every item a constant or a nested plan: the element and its nested
	// children's packed places in one block, as row_block_layout lays a row
	// (0: no block of its own)
	blk_bytes int
	offs      []int
	// per item of kind 2: its node's index in the hole's pkids (pel_kids), -1 none
	kidx []int
	// no expression item in it or its nested plans: the tree makes it with no
	// name bound and no scope (exec_pel)
	konst bool
	// the whole element in one block, laid out once (pel_flat_make); nil: none
	flat &PElFlat = unsafe { nil }
	// a [?element 'name' …] of constant names (pel_plan_comp;
	// https://github.com/cx-home/cx-core-code/issues/471): its body is its items as
	// evaluated (eval_computed_name_element joins and types none), and its
	// [?attr 'name' V]s are attrs — aexpr[i] false: attrs[i] whole, made once;
	// true: attrs[i] holds the name, V is avals[i]
	comp  bool
	attrs []cx.Attribute
	aexpr []bool
	avals []cx.ProgramNode
	// per attribute: its expression's index in pkids (as kidx), -1 none
	akidx []int
	// comp: the parts in written order — i an item, -1 - i an attribute
	steps []int
}

// PElFlat is a plan's element laid out once: the element and every nested
// element with their items in ONE block, as they stand in the heap. When each
// expression item is a scalar the element is that block copied, its inner
// addresses moved to the copy (rel) and the values put in their places
// (exec_pel_flat) — no items array, body rule or element made per level. Every
// evaluation answers a block of its own for the element and each nested level
// that holds an expression. A nested level with none (a constant subtree,
// konst) is laid out once in its own plan's block (pel_konst_shared) and every
// row's item names that one element: 96 B of 384 a record of the page row
// [row [id $i] [at '…']] (https://github.com/cx-home/cx-platform-connector/issues/61
// S11). No reader tells two rows' constant children apart by address: the
// readers that key an element by its address (the XML signature, SAML and
// xmlenc spans and paths) walk a tree they parsed from the document's text, never
// a program's element; an element is never changed in place (a block is given
// back whole: seq_spare_give / rec_spares_give). CX_PEL_SHARE=0 copies the
// subtree into each row as before.
@[heap]
struct PElFlat {
mut:
	tmpl  voidptr
	bytes int
	// byte offsets: the word at rel[i] holds the address of the block's byte
	// rel[i + 1]
	rel []int
	// per expression item, by its index in pkids: its Node's byte offset (an
	// attribute's: its Attribute's)
	holes []int
	// per hole: an attribute's value; none of them (hattr empty): no attribute
	// hole, and at most pel_flat_holes
	hattr []bool
	// the element's Node over tmpl
	root cx.Node
}

// pel_flat_holes: the most expression items exec_pel_flat holds in its frame
const pel_flat_holes = 8

// pel_flat_aholes: the same for an element with an attribute hole, or with more
// holes than that (exec_pel_flat_a)
const pel_flat_aholes = 16

// pel_flat_max: the largest block laid out at once, in bytes
const pel_flat_max = 2048

// CX_PEL_FLAT=0: no laid-out blocks (exec_pel makes every level) — the A/B arm
const pel_flat_off = os.getenv('CX_PEL_FLAT') == '0'

// pel_share_off: CX_PEL_SHARE=0 lays a nested constant subtree into each row's
// block (the A arm of connector 61 S11's read)
const pel_share_off = os.getenv('CX_PEL_SHARE') == '0'

// pel_konst_shared: the element of P's nested constant level, laid out once in
// its own plan's block (P.flat) — the one every row's item names; none when the
// level has no block of its own (sharing off, a body not plain, too large)
fn pel_konst_shared(p &PElPlan) ?cx.Node {
	if pel_share_off || !p.konst || p.comp {
		return none
	}
	mut q := unsafe { p }
	if isnil(q.flat) {
		q.flat = pel_flat_make(q, 0)
	}
	if isnil(q.flat) {
		return none
	}
	return q.flat.root
}

// pel_node_word: the byte offset of a Node's payload word
fn pel_node_word() int {
	n := cx.Node{}
	return int(u64(voidptr(&n.u)) - u64(voidptr(&n)))
}

// pel_body_plain: P's body is its items as they stand whenever each expression
// item is a scalar — classify_body_value joins a body into prose only when it
// holds a bare text run and no nested element
fn pel_body_plain(p &PElPlan) bool {
	if p.comp || p.kinds.len < 2 {
		return true
	}
	mut text := false
	for i, kind in p.kinds {
		if kind == 1 {
			return true
		}
		if kind == 0 && !p.vals[i].is_scalar_node() {
			text = true
		}
	}
	return !text
}

// pel_flat_bytes answers the bytes of P's element and its nested ones laid out
// in one block, -1 when a level's body is not its items as they stand
fn pel_flat_bytes(p &PElPlan) int {
	if !pel_body_plain(p) {
		return -1
	}
	mut n := cx.element_packed_bytes(p.kinds.len) + p.attrs.len * int(sizeof(cx.Attribute))
	for i, kind in p.kinds {
		if kind == 1 {
			if _ := pel_konst_shared(p.subs[i]) {
				continue
			}
			m := pel_flat_bytes(p.subs[i])
			if m < 0 {
				return -1
			}
			n += m
		}
	}
	return n
}

// pel_flat_make lays P's element out (nil: a level classifies its body, too
// many expression items, or too large a block); pel_kids has numbered the
// expression items
fn pel_flat_make(p &PElPlan, nholes int) &PElFlat {
	if pel_flat_off || nholes > pel_flat_aholes {
		return unsafe { nil }
	}
	n := pel_flat_bytes(p)
	if n < 0 || n > pel_flat_max {
		return unsafe { nil }
	}
	mut f := &PElFlat{
		tmpl:  unsafe { vcalloc(n) }
		bytes: n
		holes: []int{len: nholes, init: -1}
		hattr: []bool{len: nholes}
	}
	_, root := pel_flat_lay(p, mut f, 0)
	f.root = root
	if f.holes.any(it < 0) {
		return unsafe { nil }
	}
	if nholes <= pel_flat_holes && !f.hattr.any(it) {
		f.hattr = []bool{}
	}
	return f
}

// pel_flat_lay lays P's element at byte OFF of F's block, its nested elements
// after it; answers the first byte past them and the element's Node
fn pel_flat_lay(p &PElPlan, mut f PElFlat, off int) (int, cx.Node) {
	nsz := int(sizeof(cx.Node))
	// the element, its attributes (comp), its items
	at_attrs := off + cx.element_packed_bytes(0)
	at_items := at_attrs + p.attrs.len * int(sizeof(cx.Attribute))
	mut next := at_items + p.kinds.len * nsz
	mut items := []cx.Node{cap: p.kinds.len}
	for i, kind in p.kinds {
		if kind == 0 {
			items << p.vals[i]
		} else if kind == 1 && !isnil(p.subs[i].flat) && p.subs[i].konst && !pel_share_off
			&& !p.subs[i].comp {
			// a constant subtree: the one element pel_flat_bytes laid out (S11)
			items << p.subs[i].flat.root
		} else if kind == 1 {
			f.rel << at_items + i * nsz + pel_node_word()
			f.rel << next
			n2, sub := pel_flat_lay(p.subs[i], mut f, next)
			next = n2
			items << sub
		} else {
			f.holes[p.kidx[i]] = at_items + i * nsz
			items << cx.mk_bool(false)
		}
	}
	if p.comp {
		return next, pel_flat_lay_comp(p, mut f, off, at_attrs, at_items, items)
	}
	nd := cx.mk_element_packed_at(f.tmpl, off, p.name, unsafe { crun_no_attrs }, items)
	el := nd.element()
	f.rel << int(u64(unsafe { voidptr(&el.items.data) }) - u64(f.tmpl))
	f.rel << at_items
	return next, nd
}

// pel_flat_lay_comp lays the element of a [?element] plan at byte OFF of F's block,
// its attributes at AT_ATTRS and ITEMS at AT_ITEMS (either may be none: the shared
// empty array then)
fn pel_flat_lay_comp(p &PElPlan, mut f PElFlat, off int, at_attrs int, at_items int, items []cx.Node) cx.Node {
	asz := int(sizeof(cx.Attribute))
	mut nd := cx.mk_element(cx.Element{
		name:  p.name
		attrs: p.attrs
		items: items
	})
	b := unsafe { &u8(f.tmpl) }
	mut el := unsafe { &cx.Element(voidptr(b + off)) }
	unsafe {
		vmemcpy(voidptr(el), voidptr(nd.element()), int(sizeof(cx.Element)))
		if p.attrs.len > 0 {
			vmemcpy(voidptr(b + at_attrs), p.attrs.data, p.attrs.len * asz)
			pel_packed_header(voidptr(&el.attrs), voidptr(b + at_attrs), p.attrs.len)
			f.rel << int(u64(voidptr(&el.attrs.data)) - u64(f.tmpl))
			f.rel << at_attrs
		} else {
			el.attrs = crun_no_attrs
		}
		if items.len > 0 {
			vmemcpy(voidptr(b + at_items), items.data, items.len * int(sizeof(cx.Node)))
			pel_packed_header(voidptr(&el.items), voidptr(b + at_items), items.len)
			f.rel << int(u64(voidptr(&el.items.data)) - u64(f.tmpl))
			f.rel << at_items
		} else {
			el.items = crun_no_nodes
		}
		pel_word_put(voidptr(&nd.u), voidptr(el))
	}
	$if vgc_concurrent ? {
		vgc_wb_store_into(f.tmpl)
	}
	for i, x in p.aexpr {
		if x {
			f.holes[p.akidx[i]] = at_attrs + i * asz
			f.hattr[p.akidx[i]] = true
		}
	}
	return nd
}

// pel_packed_header makes H the full array of N elements at DATA inside an
// element's own block (cx.mk_element_packed_at's header: no push in place, no free)
fn pel_packed_header(hp voidptr, data voidptr, n int) {
	mut h := unsafe { &array(hp) }
	h.data = data
	h.offset = 0
	h.len = n
	h.cap = n
	h.flags.clear(.managed)
	h.flags.clear(.noslices)
	h.flags.clear(.noscan_data)
	h.flags.clear(.nogrow)
	h.flags.clear(.is_slice)
	h.flags.set(.nofree)
}

// pel_word_put / pel_node_put store into a block exec_pel_flat has just made (or
// its own frame): @[vgc_no_wb] leaves out the gate V writes at each store through
// a raw pointer, seven a row — exec_pel_flat makes one barrier on the block after
// them (kblk_put's rule, https://github.com/cx-home/v/issues/93)
@[inline; vgc_no_wb]
fn pel_word_put(at voidptr, w voidptr) {
	unsafe {
		mut p := &voidptr(at)
		p[0] = w
	}
}

@[inline; vgc_no_wb]
fn pel_node_put(at voidptr, v cx.Node) {
	unsafe {
		mut p := &cx.Node(at)
		p[0] = v
	}
}

@[inline; vgc_no_wb]
fn pel_attr_put(at voidptr, v &cx.Attribute) {
	unsafe {
		mut p := &cx.Attribute(at)
		p[0] = *v
	}
}

// cn_pel_flat: N is a planned element with its block laid out, made by
// exec_pel_flat with no walker in it
@[inline]
fn cn_pel_flat(n &CN) bool {
	return n.k == .wlit && !isnil(n.c.pel) && !isnil(n.c.pel.flat)
}

// exec_pel_flat makes P's element from its laid-out block; an expression item
// that is no scalar hands the values read so far to exec_pel (none is read
// twice)
@[direct_array_access; noinline]
fn (mut r CRun) exec_pel_flat(p &PElPlan, kids []&CN, mut env MatchEnv) (cx.Node, CCtl) {
	f := p.flat
	if f.hattr.len > 0 {
		return r.exec_pel_flat_a(p, kids, mut env)
	}
	mut vals := [pel_flat_holes]cx.Node{}
	for i in 0 .. kids.len {
		v, vc := r.exec(kids[i], mut env)
		if vc != .val {
			return v, if vc == .tail {
				CCtl.bail
			} else {
				vc
			}
		}
		vals[i] = v
		if !v.is_scalar_node() {
			sv, sc := r.exec_pel(p, kids, frame_nodes(unsafe { &vals[0] }, i + 1), mut env,
				unsafe { nil }, 0)
			if sc == .val && sv.has_err() {
				// an err inside an adopted element: the walker's (exec_wlit_x)
				return cx.Node{}, CCtl.bail
			}
			return sv, sc
		}
	}
	blk := unsafe { vcalloc(f.bytes) }
	mut nd := f.root
	unsafe {
		vmemcpy(blk, f.tmpl, f.bytes)
		b := &u8(blk)
		rel := &int(f.rel.data)
		for i := 0; i < f.rel.len; i += 2 {
			pel_word_put(voidptr(b + rel[i]), voidptr(b + rel[i + 1]))
		}
		for i in 0 .. kids.len {
			pel_node_put(voidptr(b + f.holes[i]), vals[i])
		}
		pel_word_put(voidptr(&nd.u), voidptr(blk))
	}
	$if vgc_concurrent ? {
		// the one barrier of every store above: the values stay in this frame
		// (vals) until it has run, so a stop before it finds them there
		vgc_wb_store_into(blk)
	}
	return nd, CCtl.val
}

// exec_pel_flat_a is exec_pel_flat for an element with an attribute hole, or with
// more than pel_flat_holes of them: a scalar attribute value is written as
// construction_attr_value types it. The attributes made are kept in this frame
// until the barrier, as the values are
@[direct_array_access; noinline]
fn (mut r CRun) exec_pel_flat_a(p &PElPlan, kids []&CN, mut env MatchEnv) (cx.Node, CCtl) {
	f := p.flat
	mut vals := [pel_flat_aholes]cx.Node{}
	mut attrs := [pel_flat_aholes]cx.Attribute{}
	for i in 0 .. kids.len {
		v, vc := r.exec(kids[i], mut env)
		if vc != .val {
			return v, if vc == .tail {
				CCtl.bail
			} else {
				vc
			}
		}
		vals[i] = v
		if !v.is_scalar_node() {
			sv, sc := r.exec_pel(p, kids, frame_nodes(unsafe { &vals[0] }, i + 1), mut env,
				unsafe { nil }, 0)
			if sc == .val && sv.has_err() {
				return cx.Node{}, CCtl.bail
			}
			return sv, sc
		}
		if f.hattr[i] {
			t := unsafe { &cx.Attribute(voidptr(&u8(f.tmpl) + f.holes[i])) }
			av, dt := node_to_attr_value(v)
			attrs[i] = cx.new_attribute(t.name, av, cx.AttributeMeta{ data_type: dt })
		}
	}
	blk := unsafe { vcalloc(f.bytes) }
	mut nd := f.root
	unsafe {
		vmemcpy(blk, f.tmpl, f.bytes)
		b := &u8(blk)
		rel := &int(f.rel.data)
		for i := 0; i < f.rel.len; i += 2 {
			pel_word_put(voidptr(b + rel[i]), voidptr(b + rel[i + 1]))
		}
		for i in 0 .. kids.len {
			if f.hattr[i] {
				pel_attr_put(voidptr(b + f.holes[i]), &attrs[i])
			} else {
				pel_node_put(voidptr(b + f.holes[i]), vals[i])
			}
		}
		pel_word_put(voidptr(&nd.u), voidptr(blk))
	}
	$if vgc_concurrent ? {
		vgc_wb_store_into(blk)
	}
	return nd, CCtl.val
}

// pel_head_plain: NAME is a head eval_cx_element_inner constructs with no arm
// of its own before eval_element_construct, and eval_element_construct takes
// to eval_packed_child_construct (row_block_layout's test, plus `err`, whose
// construction eval_cx_element marks)
fn pel_head_plain(name string) bool {
	return name != '' && name != 'err' && name != cx.program_spread_name
		&& !is_operator_construct_head(name) && name !in row_block_special_heads
}

// pel_scalar_lit: IT is a scalar literal — a value read once, when the plan is made
fn pel_scalar_lit(it cx.ProgramNode) ?cx.Node {
	if it is cx.ProgramLiteral {
		if it.path().len == 0 && it.kind in [.int_lit, .float_lit, .bool_lit, .string_lit, .bigint_lit,
			.decimal_lit, .atom_lit] {
			mut tmp := MatchEnv{}
			return eval_literal(&it, mut tmp) or { return none }
		}
	}
	return none
}

// pel_const_name: the name a computed name expression NE is, when it is a
// constant the coercion rule takes as it stands (computed_name_plain)
fn pel_const_name(ne cx.ProgramNode) ?string {
	return computed_name_plain(pel_scalar_lit(ne)?)
}

// pel_plan_comp answers the plan of `[?element 'name' [?attr 'n' V] … item …]`
// whose names are all constants (https://github.com/cx-home/cx-core-code/issues/471:
// a ten-attribute record cost 32,000 instructions, each name and constant value a
// node evaluated, checked and converted on every build), or none when the walker
// decides a part by more: a name read at run time or one the coercion changes or
// refuses, an attribute written twice (E214), a [?splice], a comprehension, a
// written sequence or [err …], slots, written attributes
fn pel_plan_comp(l &cx.ProgramLiteral, ne cx.ProgramNode, depth int) ?&PElPlan {
	if pel_comp_off || l.items().len > 64 {
		return none
	}
	name := pel_const_name(ne)?
	if name in ['err', 'break', 'continue'] {
		return none
	}
	mut p := &PElPlan{
		name:  name
		comp:  true
		konst: true
		steps: []int{cap: l.items().len}
	}
	for it in l.items() {
		k := elem_item_kind(it)
		if k == 'attr' {
			d := it as cx.ProgramDirective
			an := pel_const_name(d.slots()[0].value)?
			if p.attrs.any(it.name == an) {
				return none
			}
			ve := d.slots()[1].value
			p.steps << -1 - p.attrs.len
			if v := pel_scalar_lit(ve) {
				av, dt := construction_attr_value(an, ve, v) or { return none }
				p.attrs << cx.new_attribute(an, av, cx.AttributeMeta{ data_type: dt })
				p.aexpr << false
			} else {
				p.attrs << cx.new_attribute(an, cx.sv_of(''), cx.AttributeMeta{})
				p.aexpr << true
				p.konst = false
			}
			p.avals << ve
			continue
		}
		if k !in ['text', 'val'] {
			return none
		}
		p.steps << p.items.len
		p.items << it
		mut sub := unsafe { &PElPlan(nil) }
		mut val := cx.Node{}
		mut kind := u8(2)
		if k == 'text' {
			kind = 0
			val = cx.mk_text_node(cx.TextNode{ value: (it as cx.ProgramLiteral).str_val() })
		} else if v := pel_scalar_lit(it) {
			kind = 0
			val = v
		} else if it is cx.ProgramLiteral {
			if it.kind == .cx_element {
				if sp := pel_plan(&it, depth + 1) {
					kind = 1
					sub = sp
				}
			}
		}
		if kind == 2 || (kind == 1 && !sub.konst) {
			p.konst = false
		}
		p.kinds << kind
		p.vals << val
		p.subs << sub
	}
	return p
}

// pel_comp_make is the element of a [?element] plan from what its parts answered
fn pel_comp_make(p &PElPlan, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  p.name
		attrs: attrs
		items: items
	})
}

// pel_comp_buffers: the arrays a [?element] plan's element is made in, sized for it
@[inline]
fn pel_comp_buffers(p &PElPlan) ([]cx.Attribute, []cx.Node) {
	attrs := if p.attrs.len == 0 {
		unsafe { crun_no_attrs }
	} else {
		[]cx.Attribute{cap: p.attrs.len}
	}
	items := if p.kinds.len == 0 { unsafe { crun_no_nodes } } else { []cx.Node{cap: p.kinds.len} }
	return attrs, items
}

// pel_build_comp makes a [?element] plan's element as eval_computed_name_element
// does, each expression by the walker, in written order
fn pel_build_comp(p &PElPlan, mut env MatchEnv) !cx.Node {
	mut attrs, mut items := pel_comp_buffers(p)
	mut seq_n := 0
	mut seq_head := ''
	for st in p.steps {
		if st < 0 {
			i := -1 - st
			if !p.aexpr[i] {
				attrs << p.attrs[i]
				continue
			}
			v := eval_node(p.avals[i], mut env)!
			if is_err_node(v) {
				return v
			}
			an := p.attrs[i].name
			av, dt := construction_attr_value(an, p.avals[i], v)!
			attrs << cx.new_attribute(an, av, cx.AttributeMeta{ data_type: dt })
			continue
		}
		if p.kinds[st] == 0 {
			items << p.vals[st]
			continue
		}
		val := if p.kinds[st] == 1 {
			pel_build(p.subs[st], mut env, unsafe { nil }, 0)!
		} else {
			eval_node(p.items[st], mut env)!
		}
		if is_content_sequence_value(val) {
			n_members := content_sequence_len(val)
			if n_members == 0 {
				continue
			}
			if seq_n == 0 {
				seq_n = n_members
				seq_head = content_seq_first_member(val)
			}
			items << val
			continue
		}
		if is_err_node(val) {
			return val
		}
		if e := content_adopted_err(p.items[st], val) {
			return e
		}
		items << val
	}
	if seq_n > 0 {
		return content_seq_refusal(p.name, seq_n, seq_head)
	}
	return pel_comp_make(p, attrs, items)
}

// exec_pel_comp is pel_build_comp on the tree (exec_pel's rules): each expression
// the value of its node, every answer that is no element the walker's turn
fn (mut r CRun) exec_pel_comp(p &PElPlan, kids []&CN, pre []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	mut attrs, mut items := pel_comp_buffers(p)
	for st in p.steps {
		ai := -1 - st
		if st < 0 && !p.aexpr[ai] {
			attrs << p.attrs[ai]
			continue
		}
		if st >= 0 && p.kinds[st] == 0 {
			items << p.vals[st]
			continue
		}
		ki := if st < 0 {
			p.akidx[ai]
		} else if p.kinds[st] == 2 {
			p.kidx[st]
		} else {
			-1
		}
		val, vc := if st >= 0 && p.kinds[st] == 1 {
			r.exec_pel(p.subs[st], kids, pre, mut env, unsafe { nil }, 0)
		} else if ki < pre.len {
			pre[ki], CCtl.val
		} else {
			r.exec(kids[ki], mut env)
		}
		if vc != .val {
			return val, if vc == .tail {
				CCtl.bail
			} else {
				vc
			}
		}
		if st < 0 {
			if is_err_node(val) {
				return cx.Node{}, CCtl.bail
			}
			an := p.attrs[ai].name
			av, dt := construction_attr_value(an, p.avals[ai], val) or { return cx.Node{}, CCtl.bail }
			attrs << cx.new_attribute(an, av, cx.AttributeMeta{ data_type: dt })
			continue
		}
		if !val.is_scalar_node() {
			if is_content_sequence_value(val) {
				if content_sequence_len(val) == 0 {
					continue
				}
				return cx.Node{}, CCtl.bail
			}
			if is_err_node(val) {
				return cx.Node{}, CCtl.bail
			}
			if _ := content_adopted_err(p.items[st], val) {
				return cx.Node{}, CCtl.bail
			}
		}
		items << val
	}
	return pel_comp_make(p, attrs, items), CCtl.val
}

// pel_plan answers L's plan, or none when the walker decides any part of it by
// more than a plain construction (see above)
fn pel_plan(l &cx.ProgramLiteral, depth int) ?&PElPlan {
	if pel_off || depth > 16 || l.kind != .cx_element || l.path().len != 0 || l.slots().len != 0
		|| l.attrs().len != 0 || l.data_type() != '' {
		return none
	}
	if ne := l.name_expr() {
		return pel_plan_comp(l, ne, depth)
	}
	if l.items().len == 0 || l.items().len > cx.element_packed_max || !pel_head_plain(l.name()) {
		return none
	}
	if pel_trace {
		eprintln('pel_plan ${l.name()} items=${l.items().len} depth=${depth}')
	}
	mut p := &PElPlan{
		name:  l.name()
		kinds: []u8{cap: l.items().len}
		vals:  []cx.Node{len: l.items().len}
		subs:  []&PElPlan{len: l.items().len, init: unsafe { nil }}
		items: l.items()
	}
	for i, it in l.items() {
		k := elem_item_kind(it)
		if k == 'text' {
			p.kinds << 0
			p.vals[i] = cx.mk_text_node(cx.TextNode{ value: (it as cx.ProgramLiteral).str_val() })
			continue
		}
		if k != 'val' {
			return none
		}
		if it is cx.ProgramLiteral {
			if it.path().len == 0 {
				match it.kind {
					.int_lit, .float_lit, .bool_lit, .string_lit, .bigint_lit, .decimal_lit,
					.atom_lit {
						mut tmp := MatchEnv{}
						p.kinds << 0
						p.vals[i] = eval_literal(&it, mut tmp) or { return none }
						continue
					}
					.cx_element {
						if sub := pel_plan(&it, depth + 1) {
							p.kinds << 1
							p.subs[i] = sub
							continue
						}
					}
					else {}
				}
			}
		}
		p.kinds << 2
	}
	p.konst = true
	for i, kind in p.kinds {
		if kind == 2 || (kind == 1 && !p.subs[i].konst) {
			p.konst = false
		}
	}
	// one block for the element and its nested children, as row_block_layout
	// lays a row: only when no item is an expression (its body then has exactly
	// the written items, unless a child's body classifies otherwise)
	if p.kinds.all(it == 1) && !p.subs.any(it.comp) {
		mut n := cx.element_packed_bytes(l.items().len)
		mut offs := []int{len: l.items().len}
		for i in 0 .. l.items().len {
			offs[i] = n
			n += cx.element_packed_bytes(p.subs[i].items.len)
		}
		p.blk_bytes = n
		p.offs = offs
	}
	return p
}

// pel_build makes P's element as eval_packed_child_construct makes the literal
// (blk / off: the place a parent's block holds for it, nil for none)
fn pel_build(p &PElPlan, mut env MatchEnv, in_blk voidptr, in_off int) !cx.Node {
	if p.comp {
		return pel_build_comp(p, mut env)
	}
	mut buf := [cx.element_packed_max]cx.Node{}
	mut items := unsafe { crun_no_nodes }
	unsafe {
		mut h := &array(&items)
		h.data = voidptr(&buf[0])
		h.offset = 0
		h.len = 0
		h.cap = cx.element_packed_max
		h.flags.clear(.managed)
		h.flags.clear(.noslices)
		h.flags.clear(.nofree)
		h.flags.clear(.nogrow)
		h.flags.clear(.is_slice)
		h.flags.clear(.noscan_data)
	}
	mut blk := unsafe { nil }
	if p.blk_bytes > 0 && in_blk == unsafe { nil } {
		blk = unsafe { vcalloc(p.blk_bytes) }
	}
	mut seq_n := 0
	mut seq_head := ''
	for i, kind in p.kinds {
		if kind == 0 {
			items << p.vals[i]
			continue
		}
		it := p.items[i]
		val := if kind == 1 {
			pel_build(p.subs[i], mut env, blk, if blk == unsafe { nil } { 0 } else { p.offs[i] })!
		} else {
			eval_node(it, mut env)!
		}
		// eval_dc_body_items' rules on an evaluated item (R-A1, #853, cx-core-code#36)
		if is_content_sequence_value(val) {
			n_members := content_sequence_len(val)
			if n_members == 0 {
				continue
			}
			if seq_n == 0 {
				seq_n = n_members
				seq_head = content_seq_first_member(val)
			}
			items << val
			continue
		}
		if is_err_node(val) {
			return val
		}
		if e := content_adopted_err(it, val) {
			return e
		}
		items << val
	}
	if seq_n > 0 {
		return content_seq_refusal(p.name, seq_n, seq_head)
	}
	body, body_dt := classify_body_value(items)
	on_frame := body.len > 0 && body.data == unsafe { voidptr(&buf[0]) }
	if body.len == 0 {
		return cx.mk_element_packed(p.name, crun_no_attrs, crun_no_nodes)
	}
	if dt := body_dt {
		kept := if on_frame { body.clone() } else { body }
		return cx.mk_element(cx.new_element(p.name, cx.ElementMeta{ data_type: dt }, crun_no_attrs,
			kept))
	}
	if blk != unsafe { nil } && body.len == p.kinds.len {
		return cx.mk_element_packed_at(blk, 0, p.name, crun_no_attrs, body)
	}
	if in_blk != unsafe { nil } && body.len <= p.kinds.len {
		return cx.mk_element_packed_at(in_blk, in_off, p.name, crun_no_attrs, body)
	}
	return cx.mk_element_packed(p.name, crun_no_attrs, body)
}

// pel_kids compiles P's expression items (kind 2), nested plans' too, in
// written order into KIDS (CNCold.pkids): the hole then makes the element on the
// tree (exec_pel) — each expression a node of the tree, no name bound for the
// walker. false when an item is outside the subset (the caller puts the
// compile back; the hole binds its names and builds by pel_build, as cut 1)
fn (mut c CCtx) pel_kids(mut p PElPlan, mut kids []&CN) bool {
	p.kidx = []int{len: p.kinds.len, init: -1}
	p.akidx = []int{len: p.attrs.len, init: -1}
	n := if p.comp { p.steps.len } else { p.kinds.len }
	for j in 0 .. n {
		i := if p.comp { p.steps[j] } else { j }
		if i < 0 {
			if p.aexpr[-1 - i] {
				k := c.pel_kid(p.avals[-1 - i]) or { return false }
				p.akidx[-1 - i] = kids.len
				kids << k
			}
			continue
		}
		if p.kinds[i] == 1 {
			mut sub := p.subs[i]
			if !c.pel_kids(mut sub, mut kids) {
				return false
			}
		} else if p.kinds[i] == 2 {
			k := c.pel_kid(p.items[i]) or { return false }
			p.kidx[i] = kids.len
			kids << k
		}
	}
	return true
}

// pel_adopt gives a [?element] plan P the nodes elem_arm made for the same literal
// (N, an elem_ node: its name, then each item's nodes in written order): P's
// expressions are appended to KIDS in written order, nested [?element]s' too. false
// when a nested element's parts are not nodes of the tree (a plain literal's hole on
// an impure tree): the element is then made by exec_elem's own steps
fn pel_adopt(mut p PElPlan, n &CN, mut kids []&CN) bool {
	if n.k != .elem_ {
		return false
	}
	p.kidx = []int{len: p.kinds.len, init: -1}
	p.akidx = []int{len: p.attrs.len, init: -1}
	mut k := 1
	for st in p.steps {
		if st < 0 {
			// an [?attr]'s name and value
			if p.aexpr[-1 - st] {
				p.akidx[-1 - st] = kids.len
				kids << n.kids[k + 1]
			}
			k += 2
			continue
		}
		it := p.items[st]
		if it is cx.ProgramLiteral && it.kind == .string_lit && it.bare_run() {
			// a bare run has no node
			continue
		}
		if p.kinds[st] == 1 {
			mut sub := p.subs[st]
			if !sub.konst && (!sub.comp || !pel_adopt(mut sub, n.kids[k], mut kids)) {
				return false
			}
		} else if p.kinds[st] == 2 {
			p.kidx[st] = kids.len
			kids << n.kids[k]
		}
		k++
	}
	return k == n.kids.len
}

// pel_kid compiles an expression of a planned element. It is a value of the
// element, never a loop's control: a [break] / [continue] in it is the walker's
// (cut 1)
fn (mut c CCtx) pel_kid(n cx.ProgramNode) ?&CN {
	il := c.in_loop
	c.in_loop = false
	k := c.node(n)
	c.in_loop = il
	if !c.ok || isnil(k) {
		return none
	}
	return k
}

// wlit_planned: the hole of N, a literal pel_plan plans, with its expression items
// as nodes of the tree (a pure tree only; a part outside the subset puts the
// compile back as it was) and its block laid out; none when N is no hole
fn (mut c CCtx) wlit_planned(n cx.ProgramLiteral) ?&CN {
	wl := c.wlit_holes(n)?
	if c.impure || pel_kids_off || isnil(wl.c.pel) {
		return wl
	}
	mut pl := wl.c.pel
	if pl.konst {
		pl.flat = pel_flat_make(pl, 0)
		return wl
	}
	refs0 := c.refs.clone()
	frees0 := c.frees.clone()
	nslots0 := c.nslots
	why0 := c.why
	mut kids := []&CN{}
	if c.pel_kids(mut pl, mut kids) && c.ok && kids.len > 0 {
		mut wc := unsafe { wl.c }
		wc.pkids = kids
		pl.flat = pel_flat_make(pl, kids.len)
	} else {
		c.ok = true
		c.why = why0
		c.refs = refs0.clone()
		c.frees = frees0.clone()
		c.nslots = nslots0
	}
	return wl
}

// exec_pel makes P's element on the tree as pel_build makes it, each expression
// item the value of its node (pkids); a control other than a value (a bail, a
// throw) is the hole's answer. PRE: the values of the first pre.len nodes, read
// already (exec_pel_flat)
fn (mut r CRun) exec_pel(p &PElPlan, kids []&CN, pre []cx.Node, mut env MatchEnv, in_blk voidptr, in_off int) (cx.Node, CCtl) {
	if p.comp {
		return r.exec_pel_comp(p, kids, pre, mut env)
	}
	mut buf := [cx.element_packed_max]cx.Node{}
	mut items := unsafe { crun_no_nodes }
	unsafe {
		mut h := &array(&items)
		h.data = voidptr(&buf[0])
		h.offset = 0
		h.len = 0
		h.cap = cx.element_packed_max
		h.flags.clear(.managed)
		h.flags.clear(.noslices)
		h.flags.clear(.nofree)
		h.flags.clear(.nogrow)
		h.flags.clear(.is_slice)
		h.flags.clear(.noscan_data)
	}
	mut blk := unsafe { nil }
	if p.blk_bytes > 0 && in_blk == unsafe { nil } {
		blk = unsafe { vcalloc(p.blk_bytes) }
	}
	for i, kind in p.kinds {
		if kind == 0 {
			items << p.vals[i]
			continue
		}
		val, vc := if kind == 1 {
			r.exec_pel(p.subs[i], kids, pre, mut env, blk, if blk == unsafe { nil } {
				0
			} else {
				p.offs[i]
			})
		} else if p.kidx[i] < pre.len {
			pre[p.kidx[i]], CCtl.val
		} else {
			r.exec(kids[p.kidx[i]], mut env)
		}
		if vc != .val {
			return val, if vc == .tail {
				CCtl.bail
			} else {
				vc
			}
		}
		if val.is_scalar_node() {
			// a scalar is no sequence, no err and adopts no collection
			items << val
			continue
		}
		// eval_dc_body_items' rules: an empty sequence contributes nothing; a
		// non-empty one, an err, an err inside an adopted collection are the
		// walker's answers (a refusal, a propagation) — the walker's turn
		if is_content_sequence_value(val) {
			if content_sequence_len(val) == 0 {
				continue
			}
			return cx.Node{}, CCtl.bail
		}
		if is_err_node(val) {
			return cx.Node{}, CCtl.bail
		}
		if _ := content_adopted_err(p.items[i], val) {
			return cx.Node{}, CCtl.bail
		}
		items << val
	}
	body, body_dt := classify_body_value(items)
	on_frame := body.len > 0 && body.data == unsafe { voidptr(&buf[0]) }
	if body.len == 0 {
		return cx.mk_element_packed(p.name, crun_no_attrs, crun_no_nodes), CCtl.val
	}
	if dt := body_dt {
		kept := if on_frame { body.clone() } else { body }
		return cx.mk_element(cx.new_element(p.name, cx.ElementMeta{ data_type: dt }, crun_no_attrs,
			kept)), CCtl.val
	}
	if blk != unsafe { nil } && body.len == p.kinds.len {
		return cx.mk_element_packed_at(blk, 0, p.name, crun_no_attrs, body), CCtl.val
	}
	if in_blk != unsafe { nil } && body.len <= p.kinds.len {
		return cx.mk_element_packed_at(in_blk, in_off, p.name, crun_no_attrs, body), CCtl.val
	}
	return cx.mk_element_packed(p.name, crun_no_attrs, body), CCtl.val
}

// pel_const_plan: a constant element literal's plan with its block laid out, nil for none
fn pel_const_plan(l &cx.ProgramLiteral) &PElPlan {
	mut p := pel_plan(l, 0) or { return unsafe { nil } }
	if p.konst {
		p.flat = pel_flat_make(p, 0)
	}
	return p
}
