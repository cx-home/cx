module code

import cx

// cx-stdlib/heap natives — gap-262 (cx-private#1818 §43, cx-home/cx-examples#200;
// RULED: GAPS-1). A persistent priority queue: Python's heapq, as a value.
//
// A heap is a map {heap: TREE, size: N, next: S}. TREE is a leftist heap —
// null, or a node map {key, serial, item, rank, left, right} whose key orders
// no later than its children's — so push, pop and pop-min copy only the one
// O(log n) right spine they walk and leave the operand heap untouched (the
// value is persistent, as every cx value is). `serial` is the push count at
// the item's push: two items with equal keys leave in push order (a stable
// queue, where heapq's tuple order would compare the items themselves).
// Keys order as `<`, [$sort] and $min order values (value_order); a pair with
// no order refuses CXER0100, never guessed. The key itself is computed by the
// CX wrapper in stdlib/heap.cx (the item, or what {key: FN} answers for it),
// so these natives take no env.

const heap_not_a_heap = 'is not a heap — a heap is the value heap:empty, heap:of, heap:push or heap:pop answers (a map {heap, size, next})'

fn heap_err(msg string) cx.Node {
	return mk_err('cx-err:CXER0100', msg)
}

fn heap_entry(k string, v cx.Node) cx.MapEntry {
	return cx.MapEntry{
		key_type:  cx.ScalarType.string_type
		key_value: cx.sv_of(k)
		value:     v
	}
}

fn heap_int_of(n cx.Node) ?i64 {
	u := meta_unwrap(n)
	if u.is_scalar_node() && u.scalar_kind() == cx.ScalarType.int_type {
		return u.scalar_value().int_value()
	}
	return none
}

fn heap_is_null(n cx.Node) bool {
	u := meta_unwrap(n)
	return u.is_scalar_node() && u.scalar_kind() == cx.ScalarType.null_type
}

struct HeapVal {
	tree cx.Node
	size i64
	next i64
}

fn heap_read(n cx.Node, verb string) !HeapVal {
	m := meta_unwrap(n)
	if m.is_map_node() {
		if t := m.map_get('heap') {
			if sz := m.map_get('size') {
				if nx := m.map_get('next') {
					s := heap_int_of(sz) or { return error('[\$heap:${verb}] the operand ${heap_not_a_heap}') }
					x := heap_int_of(nx) or { return error('[\$heap:${verb}] the operand ${heap_not_a_heap}') }
					tt := meta_unwrap(t)
					if heap_is_null(tt) || tt.is_map_node() {
						return HeapVal{
							tree: tt
							size: s
							next: x
						}
					}
				}
			}
		}
	}
	return error('[\$heap:${verb}] the operand ${heap_not_a_heap}')
}

fn heap_make(h HeapVal) cx.Node {
	return cx.mk_map([heap_entry('heap', h.tree), heap_entry('size', cx.mk_int(h.size)),
		heap_entry('next', cx.mk_int(h.next))])
}

fn heap_node(key cx.Node, serial i64, item cx.Node, rank i64, left cx.Node, right cx.Node) cx.Node {
	return cx.mk_map([heap_entry('key', key), heap_entry('serial', cx.mk_int(serial)),
		heap_entry('item', item), heap_entry('rank', cx.mk_int(rank)),
		heap_entry('left', left), heap_entry('right', right)])
}

fn heap_field(node cx.Node, k string) cx.Node {
	return node.map_get(k) or { cx.mk_null() }
}

fn heap_rank(t cx.Node) i64 {
	if heap_is_null(t) {
		return 0
	}
	return heap_int_of(heap_field(t, 'rank')) or { 0 }
}

// heap_before reports whether node a leaves before node b: the lesser key,
// the earlier push on equal keys.
fn heap_before(a cx.Node, b cx.Node, verb string) !bool {
	ka := minmax_atomize(heap_field(a, 'key'))
	kb := minmax_atomize(heap_field(b, 'key'))
	c := order_value_cmp(ka, kb) or {
		return error('[\$heap:${verb}] the keys ${order_kind_name(ka)} and ${order_kind_name(kb)} have no order between them — keys are numbers, or strings (code-point order), or arrays / sequences (member by member), never a mix')
	}
	if c != 0 {
		return c < 0
	}
	sa := heap_int_of(heap_field(a, 'serial')) or { 0 }
	sb := heap_int_of(heap_field(b, 'serial')) or { 0 }
	return sa < sb
}

// heap_merge — the leftist merge: the root with the lesser key keeps its left
// child and merges its right spine with the other tree, the higher-ranked
// child going left. Depth is bounded by the two right spines, O(log n).
fn heap_merge(a cx.Node, b cx.Node, verb string) !cx.Node {
	if heap_is_null(a) {
		return b
	}
	if heap_is_null(b) {
		return a
	}
	mut lo := a
	mut hi := b
	if heap_before(b, a, verb)! {
		lo = b
		hi = a
	}
	merged := heap_merge(heap_field(lo, 'right'), hi, verb)!
	mut left := heap_field(lo, 'left')
	mut right := merged
	if heap_rank(left) < heap_rank(right) {
		left, right = right, left
	}
	return heap_node(heap_field(lo, 'key'), heap_int_of(heap_field(lo, 'serial')) or { 0 },
		heap_field(lo, 'item'), heap_rank(right) + 1, left, right)
}

fn heap_push_one(h HeapVal, item cx.Node, key cx.Node, verb string) !HeapVal {
	leaf := heap_node(key, h.next, item, 1, cx.mk_null(), cx.mk_null())
	return HeapVal{
		tree: heap_merge(h.tree, leaf, verb)!
		size: h.size + 1
		next: h.next + 1
	}
}

fn heap_pop_one(h HeapVal, verb string) !HeapVal {
	if heap_is_null(h.tree) {
		return error('[\$heap:${verb}] the heap is empty — nothing to pop (heap:peek answers absence for an empty heap; test heap:size first)')
	}
	return HeapVal{
		tree: heap_merge(heap_field(h.tree, 'left'), heap_field(h.tree, 'right'), verb)!
		size: h.size - 1
		next: h.next
	}
}

// heap_items_of — a sequence, an array or an iterator gives its items; any
// other value is one item.
fn heap_items_of(n cx.Node) []cx.Node {
	u := meta_unwrap(n)
	if items := arr_native_items(u) {
		return items
	}
	if u.is_sequence_node() || u.is_iterator_node() {
		return iterate(u)
	}
	if u.is_element() && (u.element_head().name == '' || u.element_head().name == seq_marker_name) {
		return u.element().items
	}
	return [n]
}

fn heap_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('heap-') {
		return none
	}
	for a in args {
		if is_err_value(a) {
			return a
		}
	}
	match name {
		'heap-empty' {
			if args.len != 0 {
				return heap_err('[\$heap:empty] takes no arguments, got ${args.len}')
			}
			return heap_make(HeapVal{ tree: cx.mk_null(), size: 0, next: 0 })
		}
		'heap-opts-key' {
			// ($opts, $verb) → the key callable, or false when none is given.
			if args.len != 2 {
				return heap_err('heap-opts-key: expected OPTS and VERB, got ${args.len}')
			}
			verb := order_string_of(args[1]) or { 'heap' }
			if e := opts_refuse_unknown('[\$heap:${verb}]', 'cx-err:CXER0100', args[0], ['key']) {
				return e
			}
			o := meta_unwrap(args[0])
			if o.is_map_node() {
				if k := o.map_get('key') {
					if !is_fn_value(k) {
						return heap_err('[\$heap:${verb}] key: must be a function (a callable such as \$abs or [?fn (\$x) …])')
					}
					return k
				}
			}
			return cx.mk_bool(false)
		}
		'heap-push' {
			// ($h, $item, $key, $key-fn) — the key fn rides along only so its
			// refusal (an unknown options key) propagates above.
			if args.len != 4 {
				return heap_err('[\$heap:push] wrong arity — expected HEAP, ITEM and an optional {key: FN}')
			}
			h := heap_read(args[0], 'push') or { return heap_err(err.msg()) }
			r := heap_push_one(h, args[1], args[2], 'push') or { return heap_err(err.msg()) }
			return heap_make(r)
		}
		'heap-of' {
			// ($items, $keys, $key-fn) — $keys false: each item is its own key.
			if args.len != 3 {
				return heap_err('[\$heap:of] wrong arity — expected ITEMS and an optional {key: FN}')
			}
			items := heap_items_of(args[0])
			plain := meta_unwrap(args[1]).is_scalar_node()
				&& meta_unwrap(args[1]).scalar_kind() == cx.ScalarType.bool_type
			keys := if plain { items } else { heap_items_of(args[1]) }
			if keys.len != items.len {
				return heap_err('[\$heap:of] the key answered ${keys.len} values for ${items.len} items — a key answers one value per item, never a sequence')
			}
			mut h := HeapVal{ tree: cx.mk_null(), size: 0, next: 0 }
			for i, it in items {
				if is_err_value(it) {
					return it
				}
				if is_err_value(keys[i]) {
					return keys[i]
				}
				h = heap_push_one(h, it, keys[i], 'of') or { return heap_err(err.msg()) }
			}
			return heap_make(h)
		}
		'heap-peek' {
			h := heap_read(args[0] or { cx.mk_null() }, 'peek') or { return heap_err(err.msg()) }
			if heap_is_null(h.tree) {
				return cx.mk_element(cx.Element{ name: seq_marker_name })
			}
			return heap_field(h.tree, 'item')
		}
		'heap-pop' {
			h := heap_read(args[0] or { cx.mk_null() }, 'pop') or { return heap_err(err.msg()) }
			r := heap_pop_one(h, 'pop') or { return heap_err(err.msg()) }
			return heap_make(r)
		}
		'heap-pop-min' {
			h := heap_read(args[0] or { cx.mk_null() }, 'pop-min') or { return heap_err(err.msg()) }
			r := heap_pop_one(h, 'pop-min') or { return heap_err(err.msg()) }
			return cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: [heap_field(h.tree, 'item'), heap_make(r)]
			})
		}
		'heap-size' {
			h := heap_read(args[0] or { cx.mk_null() }, 'size') or { return heap_err(err.msg()) }
			return cx.mk_int(h.size)
		}
		'heap-members' {
			mut h := heap_read(args[0] or { cx.mk_null() }, 'members') or { return heap_err(err.msg()) }
			mut out := []cx.Node{cap: int(h.size)}
			for !heap_is_null(h.tree) {
				out << heap_field(h.tree, 'item')
				h = heap_pop_one(h, 'members') or { return heap_err(err.msg()) }
			}
			return cx.mk_element(cx.Element{ name: seq_marker_name, items: out })
		}
		else {
			return none
		}
	}
}
