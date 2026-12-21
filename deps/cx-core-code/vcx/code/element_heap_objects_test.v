module code

import cx

// element_heap_objects_test.v — https://github.com/cx-home/cx-platform-store/issues/29's
// lever on the interpreter side: a row shaped as fields,
// `[row id=… [customer …] [total …] [status …] [updated_at …]]`, holds more heap
// objects than the same values as attributes, and each one is marked by every
// collection while a store batch is in flight (the store seat's
// issuecomment-7082267616: about 12 more small objects a row). A child element with
// one item and no attributes is built from fewer heap blocks.
//
// The count is timing-independent: build ho_rows rows, walk every row, and count the
// DISTINCT heap blocks they reach (the element itself, its items buffer unless it lies
// inside the element's block, its attrs buffer, each string payload). A block every row shares (a literal's text, a shared
// empty buffer) counts once over all rows, so it rounds to zero a row.

const ho_rows = 2000

// bench/bulk/put_docs.cx's doc-of (cx-platform-store#26's bench), the fields shape.
const ho_prog_fields = '[?def doc-of impure (\$i)
  [row id=[\$string \$i] [customer [?str "c{[\$mod \$i 9973]}"]] [total [?str "{[\$mod [* \$i 37] 100000]}.{[\$mod \$i 100]}"]]
       [status [?if [= [\$mod \$i 3] 0] [then "paid"] [else "open"]]] [updated_at "2026-10-25T00:00:00Z"]]]
[?to-array [?for [in \$i [\$range 1 ${ho_rows}]] [yield [\$doc-of \$i]]]]'

// the same bench row as attributes.
const ho_prog_attrs = '[?def doc-of impure (\$i)
  [row id=[\$string \$i] customer=[?str "c{[\$mod \$i 9973]}"] total=[?str "{[\$mod [* \$i 37] 100000]}.{[\$mod \$i 100]}"]
       status=[?if [= [\$mod \$i 3] 0] [then "paid"] [else "open"]] updated_at="2026-10-25T00:00:00Z"]]
[?to-array [?for [in \$i [\$range 1 ${ho_rows}]] [yield [\$doc-of \$i]]]]'

// a fields row of literals from a plain (pure) def.
const ho_prog_pure = '[?def doc-of (\$i)
  [row id=[\$string \$i] [customer "c-1"] [total "0.01"] [status "paid"] [updated_at "2026-10-25T00:00:00Z"]]]
[?to-array [?for [in \$i [\$range 1 ${ho_rows}]] [yield [\$doc-of \$i]]]]'

fn ho_eval(src string) cx.Node {
	mut env := new_env()
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	return eval(p.body, mut env) or { panic('eval failed: ${err}') }
}

fn ho_note(mut seen map[voidptr]bool, p voidptr) {
	if p != unsafe { nil } {
		seen[p] = true
	}
}

fn ho_walk(n cx.Node, mut seen map[voidptr]bool) {
	if n.is_element() {
		el := n.element()
		ho_note(mut seen, voidptr(el))
		// an items buffer laid out inside the element's own block is not a block of its own
		if u64(el.items.data) - u64(voidptr(el)) >= u64(sizeof(cx.Element) + 8 * sizeof(cx.Node)) {
			ho_note(mut seen, el.items.data)
		}
		ho_note(mut seen, el.attrs.data)
		for a in el.attrs {
			ho_note(mut seen, voidptr(a.value.string_value().str))
		}
		for it in el.items {
			ho_walk(it, mut seen)
		}
		return
	}
	if n.is_scalar_node() {
		ho_note(mut seen, voidptr(n.scalar_value().string_value().str))
	}
}

// ho_per_row answers the distinct heap blocks the rows reach, a row, times 10 (rounded down).
fn ho_per_row(src string) int {
	r := ho_eval(src)
	assert r.is_array_node(), 'got ${r.nkind}'
	rows := r.array_node().items
	assert rows.len == ho_rows
	mut seen := map[voidptr]bool{}
	for row in rows {
		assert row.is_element() && row.element().name == 'row'
		ho_walk(row, mut seen)
	}
	return seen.len * 10 / rows.len
}

fn test_a_fields_row_reaches_few_heap_blocks() {
	fields := ho_per_row(ho_prog_fields)
	attrs := ho_per_row(ho_prog_attrs)
	pure := ho_per_row(ho_prog_pure)
	eprintln('element_heap_objects: heap blocks a row x10 — fields ${fields}, attrs ${attrs}, pure-def fields ${pure}')
	// a one-item, attribute-free child is ONE heap block (its text is the same string
	// the attribute row carries): four children add at most four blocks; on core main
	// 2200e591 they added twelve (18 vs 6 a row)
	assert fields <= attrs + 40, 'the fields row reaches ${fields}/10 heap blocks, the attrs row ${attrs}/10'
	assert pure <= 70, 'the pure-def fields row reaches ${pure}/10 heap blocks'
}

// https://github.com/cx-home/cx-platform-store/issues/29 (BAR-29-COLUMNS (b)): building a
// one-item, attribute-free child `[k "v"]` allocates ONE block — the packed element
// (cx.mk_element_packed: the Element and its items in one block). The items are gathered
// on the evaluator's stack; a heap items buffer that mk_element_packed copies and drops
// is a second allocation every child, four a fields row.
const ho_alloc_rows = 4000

fn ho_alloc_per_row(src string) u64 {
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	mut env := new_env()
	// one warm-up evaluation, so the measured one meets grown tables only
	_ := eval(p.body, mut env) or { panic('eval failed: ${err}') }
	mut env2 := new_env()
	a0 := gc_total_allocated()
	r := eval(p.body, mut env2) or { panic('eval failed: ${err}') }
	grown := gc_total_allocated() - a0
	assert r.is_array_node()
	assert r.array_node().items.len == ho_alloc_rows
	return grown / u64(ho_alloc_rows)
}

fn test_a_one_item_child_allocates_one_block() {
	one_item := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [k "v"]]]]')
	two_items := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [k "v" "w"]]]]')
	no_item := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [k]]]]')
	// an item-free element is the Element alone; the packed element of one and of two
	// items is that block plus one and two Nodes — each rounded up to the allocator's
	// 16-byte grain
	esz := (u64(sizeof(cx.Element)) + 7) & ~u64(7)
	e_blk := (esz + 15) & ~u64(15)
	one_blk := (esz + u64(sizeof(cx.Node)) + 15) & ~u64(15)
	two_blk := (esz + 2 * u64(sizeof(cx.Node)) + 15) & ~u64(15)
	eprintln('element_heap_objects: bytes a row — [k] ${no_item}, [k "v"] ${one_item} (want <= ${no_item + one_blk - e_blk}), [k "v" "w"] ${two_items} (want <= ${no_item + two_blk - e_blk})')
	// compared as sums: the counts are unsigned, and [k "v"] can read a few bytes under [k]
	assert one_item <= no_item + one_blk - e_blk, 'building [k "v"] allocated ${one_item} B a row, [k] ${no_item} B; its packed block is ${one_blk - e_blk} B larger'
	assert two_items <= no_item + two_blk - e_blk, 'building [k "v" "w"] allocated ${two_items} B a row, [k] ${no_item} B; its packed block is ${two_blk - e_blk} B larger'
}

// The row itself — attributes AND a few children, `[r a="x" [k "v"]]` — is built the
// same way: its items go into its own packed block, with no heap items buffer beside it.
// Against `[r a="x"]` it adds the one child's block and one Node in its own block.
fn test_a_row_with_attributes_allocates_no_items_buffer() {
	with_child := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [r a="x" [k "v"]]]]]')
	attr_only := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [r a="x"]]]]')
	esz := (u64(sizeof(cx.Element)) + 7) & ~u64(7)
	e_blk := (esz + 15) & ~u64(15)
	one_blk := (esz + u64(sizeof(cx.Node)) + 15) & ~u64(15)
	want := one_blk + (one_blk - e_blk)
	eprintln('element_heap_objects: bytes [r a="x" [k "v"]] over [r a="x"] ${with_child - attr_only} (want <= ${want})')
	assert with_child - attr_only <= want, 'the row with one child allocated ${with_child - attr_only} B over the row without; want <= ${want}'
}

// https://github.com/cx-home/cx-platform-store/issues/29 (BAR-29-COLUMNS (b)): a fields
// row `[row id=… [customer …] [total …] [status …] [updated_at …]]` is ONE heap block —
// the row's Element, its items, and each child's Element and items laid out in it — where
// the attributes row is one; five blocks a row (the row's and each child's) were the
// allocations and the marking the fields shape paid over the attrs shape. So each child
// element lies inside its row's block: after the row's Element and its items, within the
// four children's packed blocks.
fn test_a_fields_row_holds_its_children_in_its_own_block() {
	for src in [ho_prog_fields] {
		r := ho_eval(src)
		rows := r.array_node().items
		assert rows.len == ho_rows
		esz := (u64(sizeof(cx.Element)) + 7) & ~u64(7)
		span := esz + 4 * u64(sizeof(cx.Node)) + 4 * (esz + u64(sizeof(cx.Node)))
		mut outside := 0
		for row in rows {
			el := row.element()
			assert el.items.len == 4
			for it in el.items {
				off := u64(voidptr(it.element())) - u64(voidptr(el))
				if off < esz || off >= span {
					outside++
				}
			}
		}
		eprintln('element_heap_objects: children outside their row block ${outside} of ${4 * rows.len}')
		assert outside == 0, '${outside} of ${4 * rows.len} field children are blocks of their own'
	}
}

// cx-core-code#399: a computed-name element sizes its buffers for its body's [?attr]
// holes — each adds an attribute and no item — and takes the shared empties for what it
// does not fill, as the literal construction does: the attributes regrew past a capacity
// of the literal ones alone, and the empty item buffer and two empty offender lists were
// allocations every build. Against the literal `[r a="x" b="y" c="z"]` it pays the
// computed name and its holes' names and values (~110 B a hole), no buffer growth (1,551 B against 683 before).
fn test_a_computed_element_with_attr_holes_allocates_near_the_literal_one() {
	computed := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [?element "r" [?attr "a" "x"] [?attr "b" "y"] [?attr "c" "z"]]]]]')
	literal := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [r a="x" b="y" c="z"]]]]')
	eprintln('element_heap_objects: bytes a row — [?element "r" + 3 [?attr]] ${computed}, [r a b c] ${literal}')
	assert computed <= literal + 384, 'the computed element allocated ${computed} B a row, the literal one ${literal} B (want <= ${literal + 384})'
}

// cx-core-code#399 (P4 body-splice, DESIGN-399): a computed-name element whose body
// splices a sequence ([?splice $s], or a [?for] yielding several) grew its item buffer
// by doubling from the body's form count — 1, 2, 4, 8, 16 Nodes for a 16-member splice,
// every outgrown buffer garbage — the 2.4 KB row of a served publish's element builds.
// The splice knows its member count, so the buffer is sized once for it and the forms
// after it: over the one-member splice the 16-member splice pays at most its 15 more
// Nodes (a doubling buffer paid ~31). The base row is the same shape — a hole that reads
// $s — since https://github.com/cx-home/cx-core-code/issues/413 P3 compiles the row's
// [?for]: a constant hole (`[?element "r" 1]`) is 14 B a row cheaper than a name-reading
// one, which red this row by 14 B with both rows cheaper than before (669 -> 611,
// 277 -> 205). 16 B of slack: the per-row figure is a mean and read 392 / 393 run to run.
fn test_a_computed_element_splicing_a_sequence_sizes_its_items_once() {
	if compiled_off_skip(@FN) {
		return
	}
	spliced := ho_alloc_per_row('[?let [= \$s [?to-sequence [\$range 1 16]]] [?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [?element "r" [?splice \$s]]]]]]')
	one := ho_alloc_per_row('[?let [= \$s [?to-sequence [\$range 1 1]]] [?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [?element "r" [?splice \$s]]]]]]')
	want := u64(15 * sizeof(cx.Node) + 48)
	eprintln('element_heap_objects: bytes a row — [?element "r" [?splice 16 members]] ${spliced}, [?splice 1 member] ${one} (want over it <= ${want})')
	assert spliced <= one + want, 'the spliced element allocated ${spliced} B a row, the one-member one ${one} B (want <= ${one + want})'
	// and no later change gives the bytes back: 611 B a row on core main 5c3d3eb02
	// (669 before the https://github.com/cx-home/cx-core-code/issues/413 P3 tree coverage)
	assert spliced <= 611, 'the spliced element allocated ${spliced} B a row; want <= 611 (the read on 5c3d3eb02)'
}

// cx-core-code#399 P4: the reconstruction idiom `[?element "r" [?splice [$attrs $e]]]`
// grafts attribute nodes into the attributes, which doubled from the literal ones
// (none here) — 1, 2, 4, 8, 16 Attributes for a 12-attribute element; sized once now.
fn test_a_computed_element_splicing_attribute_nodes_sizes_its_attributes_once() {
	src := '[?let [= \$e [s a0="0" a1="1" a2="2" a3="3" a4="4" a5="5" a6="6" a7="7" a8="8" a9="9" a10="10" a11="11"]] [= \$as [\$attrs \$e]] [?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [?element "r" [?splice \$as]]]]]]'
	spliced := ho_alloc_per_row(src)
	one := ho_alloc_per_row('[?to-array [?for [in \$i [\$range 1 ${ho_alloc_rows}]] [yield [?element "r" [?attr "a" "x"]]]]]')
	// each grafted attribute is built by new_attribute (112 B on cx-core-data main before
	// cx-core-data#103) and lands in the one attributes buffer
	want := u64(11 * sizeof(cx.Attribute) + 11 * 120)
	eprintln('element_heap_objects: bytes a row — [?element "r" [?splice 12 attribute nodes]] ${spliced}, [?element "r" [?attr]] ${one} (want over it <= ${want})')
	assert spliced <= one + want, 'the attribute-spliced element allocated ${spliced} B a row, the one-attribute one ${one} B (want <= ${one + want})'
}
