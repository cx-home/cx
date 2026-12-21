module cx

import sync.stdatomic as _

// pvec.v — the persistent vector an updated array is held as (cxdm.md §2.5a;
// RULED: 1241-a, cx-core-data#44, cx-private#1836 (a)).
//
// An array value is immutable, so `[$array:put $a $i $v]` answers a NEW array
// and leaves `$a` as it was. Copying the item list per put made a fold that
// updates an array one position per step O(n²) (20,000 puts into a 20,000-item
// array: 9.6 GB of slot copies). A persistent vector shares structure instead:
//
//   a 32-way radix tree of LEAVES (32 items each) under internal nodes, plus a
//   TAIL buffer holding the last 1..32 items outside the tree (Clojure's
//   PersistentVector, Bagwell 2000). `get` walks log32 n nodes; `set` copies
//   the path to one leaf (log32 n nodes of at most 32 slots) and shares every
//   other node; `push` writes the tail and moves a full tail into the tree once
//   per 32 pushes.
//
// RRB (Bagwell & Rompf 2011) relaxes the tree for O(log n) concatenation and
// slicing: a node whose subtrees are not all full carries `sizes`, the
// cumulative item counts of its children, and an index descends by searching
// them. Slice 1 builds only regular (strict) trees — `sizes` is empty on every
// node it makes — and every walk below already honours `sizes`, so the relaxed
// operations (slice 2) add constructors, not a second representation.
//
// The vector is never mutated after construction; a node or tail slice may be
// shared by any number of vectors.

pub const pvec_bits = 5
pub const pvec_width = 32
const pvec_mask = 31

// pvec_threshold — an array of fewer items stays a flat item list (an update
// copies at most 31 slots, and the value carries no extra structure: RULED
// 1241-a's hard precondition).
pub const pvec_threshold = 32

@[heap]
pub struct PVNode {
pub mut:
	kids  []&PVNode // internal node: its children, left-packed
	vals  []Node    // leaf: its items (at most 32)
	sizes []int     // RRB: cumulative child sizes when relaxed; empty when strict
	// edit — the transient token that owns this node (slice 3): an owned node
	// may be written in place by an update under the same token; nil (every
	// persistent node) is owned by nobody.
	edit voidptr
}

@[heap]
pub struct PVec {
pub:
	cnt   int
	shift int // pvec_bits * the internal levels above the leaves (>= pvec_bits)
	root  &PVNode = unsafe { nil }
	tail  []Node
	// tail_edit — the transient token that owns the tail buffer (nil: shared).
	tail_edit voidptr
	// head — the tree's leading items that are NOT the vector's (0 <= head <
	// 32; 0 when the tree holds none of its items): a drop of fewer than the
	// first leaf's worth moves `head` and shares the whole tree, O(1), so a
	// fold of [$array:tail] costs what a fold of pops does (cx-core-data#67).
	// The tree physically holds head + tail_off() items; every index into it
	// is offset by `head`. At most 31 dropped items stay reachable.
	head int
}

fn pvec_empty_node() &PVNode {
	return &PVNode{}
}

// pvec_from builds a vector holding `items`, bottom-up in O(n).
pub fn pvec_from(items []Node) &PVec {
	n := items.len
	tail_off := pvec_tail_off_of(n)
	mut level := []&PVNode{cap: tail_off / pvec_width + 1}
	for i := 0; i < tail_off; i += pvec_width {
		level << &PVNode{
			vals: items[i..i + pvec_width].clone()
		}
	}
	mut shift := pvec_bits
	for level.len > pvec_width {
		mut up := []&PVNode{cap: level.len / pvec_width + 1}
		for i := 0; i < level.len; i += pvec_width {
			end := if i + pvec_width < level.len { i + pvec_width } else { level.len }
			up << &PVNode{
				kids: level[i..end].clone()
			}
		}
		level = unsafe { up }
		shift += pvec_bits
	}
	return &PVec{
		cnt:   n
		shift: shift
		root:  &PVNode{
			kids: level
		}
		tail:  items[tail_off..].clone()
	}
}

fn pvec_tail_off_of(cnt int) int {
	if cnt < pvec_width {
		return 0
	}
	return ((cnt - 1) >> pvec_bits) << pvec_bits
}

@[inline]
pub fn (v &PVec) len() int {
	return v.cnt
}

fn (v &PVec) tail_off() int {
	return v.cnt - v.tail.len
}

// get answers the item at 0-based `i` (the caller checks the bound).
pub fn (v &PVec) get(i int) Node {
	toff := v.tail_off()
	if i >= toff {
		return v.tail[i - toff]
	}
	mut node := v.root
	mut idx := i + v.head
	mut level := v.shift
	for level > 0 {
		// The index stays RELATIVE to the node it descends into: a strict node
		// finds the child by its bits, a relaxed one (RRB) by its sizes.
		slot, start := pvec_child_slot(node, level, idx)
		idx -= start
		node = node.kids[slot]
		level -= pvec_bits
	}
	return node.vals[idx]
}

// set answers a vector with 0-based position `i` replaced by `x` — the path
// to its leaf (or the tail) copied, every other node shared.
pub fn (v &PVec) set(i int, x Node) &PVec {
	toff := v.tail_off()
	if i >= toff {
		mut t := v.tail.clone()
		t[i - toff] = x
		return &PVec{
			cnt:   v.cnt
			shift: v.shift
			root:  v.root
			tail:  t
			head:  v.head
		}
	}
	return &PVec{
		cnt:   v.cnt
		shift: v.shift
		root:  pvec_assoc(v.shift, v.root, i + v.head, x)
		tail:  v.tail
		head:  v.head
	}
}

fn pvec_assoc(level int, node &PVNode, i int, x Node) &PVNode {
	if level == 0 {
		mut vals := node.vals.clone()
		vals[i] = x
		return &PVNode{
			vals: vals
		}
	}
	slot, start := pvec_child_slot(node, level, i)
	mut kids := node.kids.clone()
	kids[slot] = pvec_assoc(level - pvec_bits, node.kids[slot], i - start, x)
	return &PVNode{
		kids:  kids
		sizes: node.sizes
	}
}

// push answers a vector with `x` appended: the tail grows (a copy of at most
// 31 slots), and a full tail moves into the tree as a leaf once per 32 pushes.
pub fn (v &PVec) push(x Node) &PVec {
	if v.tail.len < pvec_width {
		mut t := []Node{cap: v.tail.len + 1}
		t << v.tail
		t << x
		return &PVec{
			cnt:   v.cnt + 1
			shift: v.shift
			root:  v.root
			tail:  t
			head:  v.head
		}
	}
	root, shift := pvec_tree_push_leaf(v.root, v.shift, &PVNode{ vals: v.tail })
	return &PVec{
		cnt:   v.cnt + 1
		shift: shift
		root:  root
		tail:  [x]
		head:  v.head
	}
}

// pvec_tree_push_leaf answers the tree with `leaf` placed after its last leaf
// (a new root one level up when the tree is full). The leaf may be partial
// (concatenation flushes a partial tail); every node it passes is rebuilt by
// pvec_mk_internal, which keeps it strict when it still is and relaxed when not.
fn pvec_tree_push_leaf(root &PVNode, shift int, leaf &PVNode) (&PVNode, int) {
	if r := pvec_push_leaf(root, shift, leaf) {
		return r, shift
	}
	return pvec_mk_internal([root, pvec_new_path(shift, leaf)], shift + pvec_bits), shift + pvec_bits
}

fn pvec_push_leaf(node &PVNode, shift int, leaf &PVNode) ?&PVNode {
	if shift == pvec_bits {
		if node.kids.len >= pvec_width {
			return none
		}
		mut kids := []&PVNode{cap: node.kids.len + 1}
		kids << node.kids
		kids << leaf
		return pvec_mk_internal(kids, shift)
	}
	if node.kids.len > 0 {
		if c := pvec_push_leaf(node.kids.last(), shift - pvec_bits, leaf) {
			mut kids := node.kids.clone()
			kids[kids.len - 1] = c
			return pvec_mk_internal(kids, shift)
		}
	}
	if node.kids.len >= pvec_width {
		return none
	}
	mut kids := []&PVNode{cap: node.kids.len + 1}
	kids << node.kids
	kids << pvec_new_path(shift - pvec_bits, leaf)
	return pvec_mk_internal(kids, shift)
}

fn pvec_new_path(level int, leaf &PVNode) &PVNode {
	if level == 0 {
		return leaf
	}
	return &PVNode{
		kids: [pvec_new_path(level - pvec_bits, leaf)]
	}
}

// pvec_count answers the items under a node at `shift` (0 = a leaf).
fn pvec_count(node &PVNode, shift int) int {
	if shift == 0 {
		return node.vals.len
	}
	if node.kids.len == 0 {
		return 0
	}
	if node.sizes.len > 0 {
		return node.sizes.last()
	}
	return ((node.kids.len - 1) << shift) + pvec_count(node.kids.last(), shift - pvec_bits)
}

// pvec_mk_internal builds the node at `shift` over `kids`: STRICT (no sizes:
// an index descends by its bits) when every child but the last holds its full
// 1 << shift items, RELAXED (cumulative sizes) otherwise.
fn pvec_mk_internal(kids []&PVNode, shift int) &PVNode {
	full := 1 << shift
	mut strict := true
	for k in 0 .. kids.len - 1 {
		if pvec_count(kids[k], shift - pvec_bits) != full {
			strict = false
			break
		}
	}
	if strict {
		return &PVNode{
			kids: kids
		}
	}
	return pvec_mk_sized(kids, shift)
}

// pvec_mk_sized builds a relaxed node at `shift` over `kids`.
fn pvec_mk_sized(kids []&PVNode, shift int) &PVNode {
	mut sizes := []int{cap: kids.len}
	mut acc := 0
	for k in kids {
		acc += pvec_count(k, shift - pvec_bits)
		sizes << acc
	}
	return &PVNode{
		kids:  kids
		sizes: sizes
	}
}

// pvec_kid_end answers the cumulative item count through child `i` of a node
// at `shift` holding `total` items: its size table's entry (relaxed), or the
// strict shape's arithmetic (every child but the last is full; the last ends
// at `total`). No child is walked.
@[inline]
fn pvec_kid_end(node &PVNode, shift int, total int, i int) int {
	if node.sizes.len > 0 {
		return node.sizes[i]
	}
	if i == node.kids.len - 1 {
		return total
	}
	return (i + 1) << shift
}

// pvec_kid_count answers the items under child `i` (pvec_kid_end's terms).
@[inline]
fn pvec_kid_count(node &PVNode, shift int, total int, i int) int {
	if i == 0 {
		return pvec_kid_end(node, shift, total, 0)
	}
	return pvec_kid_end(node, shift, total, i) - pvec_kid_end(node, shift, total, i - 1)
}

// pvec_mk_known builds the node at `shift` over `kids` whose cumulative counts
// `sizes` the caller already knows — pvec_mk_internal's node (strict when every
// child but the last is full, relaxed otherwise) without counting a child.
fn pvec_mk_known(kids []&PVNode, sizes []int, shift int) &PVNode {
	full := 1 << shift
	for k in 0 .. kids.len - 1 {
		if sizes[k] != (k + 1) * full {
			return &PVNode{
				kids:  kids
				sizes: sizes
			}
		}
	}
	return &PVNode{
		kids: kids
	}
}

// pvec_child_slot answers the child of a node at `shift` that holds its
// relative index `idx`, and the index that child starts at.
fn pvec_child_slot(node &PVNode, shift int, idx int) (int, int) {
	if node.sizes.len == 0 {
		slot := idx >> shift
		return slot, slot << shift
	}
	mut slot := (idx >> shift) & pvec_mask
	if slot >= node.sizes.len {
		slot = node.sizes.len - 1
	}
	for slot > 0 && node.sizes[slot - 1] > idx {
		slot--
	}
	for node.sizes[slot] <= idx {
		slot++
	}
	start := if slot > 0 { node.sizes[slot - 1] } else { 0 }
	return slot, start
}

fn pvec_collapse(root &PVNode, shift int) (&PVNode, int) {
	mut r := root
	mut s := shift
	for s > pvec_bits && r.kids.len == 1 {
		r = r.kids[0]
		s -= pvec_bits
	}
	return r, s
}

fn pvec_empty_vec() &PVec {
	return &PVec{
		cnt:   0
		shift: pvec_bits
		root:  &PVNode{}
		tail:  []Node{}
	}
}

// pop answers the vector without its last item (the empty vector's pop is
// itself): the tail shrinks, and an emptied tail takes the tree's last leaf.
pub fn (v &PVec) pop() &PVec {
	if v.cnt <= 1 {
		return pvec_empty_vec()
	}
	if v.tail.len > 1 {
		return &PVec{
			cnt:   v.cnt - 1
			shift: v.shift
			root:  v.root
			tail:  v.tail[..v.tail.len - 1].clone()
			head:  v.head
		}
	}
	if v.head > 0 {
		return v.norm().pop()
	}
	// The tail holds at most one item: the tree's last leaf becomes the tail.
	rest, leaf := pvec_pop_leaf(v.root, v.shift)
	mut tail := leaf.vals.clone()
	if v.tail.len == 0 {
		tail = tail[..tail.len - 1].clone()
	}
	mut root := &PVNode{}
	mut shift := pvec_bits
	if !isnil(rest) {
		root, shift = pvec_collapse(rest, v.shift)
	}
	return &PVec{
		cnt:   v.cnt - 1
		shift: shift
		root:  root
		tail:  tail
	}
}

// pvec_pop_leaf answers the tree without its last leaf (nil when that leaf
// was its only one) and that leaf.
fn pvec_pop_leaf(node &PVNode, shift int) (&PVNode, &PVNode) {
	if shift == pvec_bits {
		leaf := node.kids.last()
		if node.kids.len == 1 {
			return unsafe { nil }, leaf
		}
		return pvec_mk_internal(node.kids[..node.kids.len - 1].clone(), shift), leaf
	}
	c, leaf := pvec_pop_leaf(node.kids.last(), shift - pvec_bits)
	mut kids := node.kids[..node.kids.len - 1].clone()
	if !isnil(c) {
		kids << c
	}
	if kids.len == 0 {
		return unsafe { nil }, leaf
	}
	return pvec_mk_internal(kids, shift), leaf
}

// take answers the vector of the first `n` items (0 <= n <= len): the path to
// the cut copied, every node left of it shared — O(log32 n).
pub fn (v &PVec) take(n int) &PVec {
	if n >= v.cnt {
		return v
	}
	if n <= 0 {
		return pvec_empty_vec()
	}
	toff := v.tail_off()
	if n >= toff {
		return &PVec{
			cnt:   n
			shift: v.shift
			root:  v.root
			tail:  v.tail[..n - toff].clone()
			head:  v.head
		}
	}
	root, shift := pvec_collapse(pvec_tree_take(v.root, v.shift, v.head + toff, v.head + n),
		v.shift)
	return &PVec{
		cnt:   n
		shift: shift
		root:  root
		tail:  []Node{}
		head:  v.head
	}
}

// pvec_tree_take answers the first `k` items of `node` (at `shift`, holding
// `total` items). The kept children's counts come from the node's size table
// or its strict shape (pvec_kid_count), never from walking them
// (cx-core-data#67).
fn pvec_tree_take(node &PVNode, shift int, total int, k int) &PVNode {
	if shift == 0 {
		return &PVNode{
			vals: node.vals[..k].clone()
		}
	}
	slot, start := pvec_child_slot(node, shift, k - 1)
	mut kids := []&PVNode{cap: slot + 1}
	mut sizes := []int{cap: slot + 1}
	for i in 0 .. slot {
		kids << node.kids[i]
		sizes << pvec_kid_end(node, shift, total, i)
	}
	kids << pvec_tree_take(node.kids[slot], shift - pvec_bits, pvec_kid_count(node, shift, total,
		slot), k - start)
	sizes << k
	return pvec_mk_known(kids, sizes, shift)
}

// drop answers the vector without its first `k` items (0 <= k <= len). A cut
// that leaves `head` under 32 moves it and shares the tree — O(1), the shape
// of a fold of [$array:tail]; a farther cut copies the path to it and shares
// every node right of it — O(log32 n) (cx-core-data#67).
pub fn (v &PVec) drop(k int) &PVec {
	if k <= 0 {
		return v
	}
	if k >= v.cnt {
		return pvec_empty_vec()
	}
	toff := v.tail_off()
	if k >= toff {
		return &PVec{
			cnt:   v.cnt - k
			shift: pvec_bits
			root:  &PVNode{}
			tail:  v.tail[k - toff..].clone()
		}
	}
	nh := v.head + k
	if nh < pvec_width {
		return &PVec{
			cnt:   v.cnt - k
			shift: v.shift
			root:  v.root
			tail:  v.tail
			head:  nh
		}
	}
	root, shift := pvec_collapse(pvec_tree_drop(v.root, v.shift, v.head + toff, nh),
		v.shift)
	return &PVec{
		cnt:   v.cnt - k
		shift: shift
		root:  root
		tail:  v.tail
	}
}

// norm answers this vector with `head` 0: the dropped items cut out of the
// tree (O(log32 n)) — for the operations that rebuild the tree's edges (pop's
// leaf move, concat's seam) and read it from its first leaf.
fn (v &PVec) norm() &PVec {
	if v.head == 0 {
		return v
	}
	toff := v.tail_off()
	root, shift := pvec_collapse(pvec_tree_drop(v.root, v.shift, v.head + toff, v.head),
		v.shift)
	return &PVec{
		cnt:   v.cnt
		shift: shift
		root:  root
		tail:  v.tail
	}
}

// pvec_tree_drop answers `node` (at `shift`, holding `total` items) without
// its first `k` items. The new size table is the old one from the cut's slot
// on, less `k` — read off the node's size table or its strict shape, never by
// walking the kept children (cx-core-data#67: the walks were ~1.4 µs of a
// [$array:tail] at 400,000 items).
fn pvec_tree_drop(node &PVNode, shift int, total int, k int) &PVNode {
	if shift == 0 {
		return &PVNode{
			vals: node.vals[k..].clone()
		}
	}
	slot, start := pvec_child_slot(node, shift, k)
	n := node.kids.len - slot
	mut kids := []&PVNode{cap: n}
	mut sizes := []int{cap: n}
	if k == start {
		kids << node.kids[slot]
	} else {
		kids << pvec_tree_drop(node.kids[slot], shift - pvec_bits, pvec_kid_count(node, shift,
			total, slot), k - start)
	}
	sizes << pvec_kid_end(node, shift, total, slot) - k
	for i in slot + 1 .. node.kids.len {
		kids << node.kids[i]
		sizes << pvec_kid_end(node, shift, total, i) - k
	}
	return pvec_mk_known(kids, sizes, shift)
}

// concat answers the items of `v` then those of `w` — the RRB concatenation
// (Bagwell & Rompf 2011; L'orange 2014): the two trees meet along their inner
// edges, where the nodes on the seam are redistributed so that a search takes
// at most two extra steps; every node off the seam is shared. O(log32 n).
pub fn (v &PVec) concat(w &PVec) &PVec {
	if w.cnt == 0 {
		return v
	}
	if v.cnt == 0 {
		return w
	}
	if v.head > 0 || w.head > 0 {
		return v.norm().concat(w.norm())
	}
	// v's tail joins v's tree as its last (possibly partial) leaf.
	mut aroot := v.root
	mut ashift := v.shift
	if v.tail.len > 0 {
		aroot, ashift = pvec_tree_push_leaf(v.root, v.shift, &PVNode{ vals: v.tail })
	}
	if w.tail_off() == 0 {
		return &PVec{
			cnt:   v.cnt + w.cnt
			shift: ashift
			root:  aroot
			tail:  w.tail
		}
	}
	if aroot.kids.len == 0 {
		return &PVec{
			cnt:   v.cnt + w.cnt
			shift: w.shift
			root:  w.root
			tail:  w.tail
		}
	}
	r, rs := pvec_concat_sub(aroot, ashift, w.root, w.shift, true)
	root, shift := pvec_collapse(r, rs)
	return &PVec{
		cnt:   v.cnt + w.cnt
		shift: shift
		root:  root
		tail:  w.tail
	}
}

// pvec_concat_sub merges two subtrees at `ls` / `rs` along the seam. Off the
// top it answers a node one level above the taller of the two holding one or
// two children; at the top, the merged node itself when it fits.
fn pvec_concat_sub(l &PVNode, ls int, r &PVNode, rs int, top bool) (&PVNode, int) {
	if ls > rs {
		c, _ := pvec_concat_sub(l.kids.last(), ls - pvec_bits, r, rs, false)
		return pvec_rebalance(l, c, unsafe { nil }, ls, top)
	}
	if ls < rs {
		c, _ := pvec_concat_sub(l, ls, r.kids[0], rs - pvec_bits, false)
		return pvec_rebalance(unsafe { nil }, c, r, rs, top)
	}
	if ls == 0 {
		if top && l.vals.len + r.vals.len <= pvec_width {
			mut vals := []Node{cap: l.vals.len + r.vals.len}
			vals << l.vals
			vals << r.vals
			return &PVNode{
				kids: [&PVNode{
					vals: vals
				}]
			}, pvec_bits
		}
		return pvec_mk_sized([l, r], pvec_bits), pvec_bits
	}
	c, _ := pvec_concat_sub(l.kids.last(), ls - pvec_bits, r.kids[0], rs - pvec_bits, false)
	return pvec_rebalance(l, c, r, ls, top)
}

// pvec_rebalance redistributes the children on the seam — l's but its last,
// the centre's, r's but its first — so that nodes are nearly full (a plan
// that leaves at most pvec_extras more nodes than the optimum), and answers
// them as one node at `shift` or two under a node one level up.
const pvec_invariant = 1
const pvec_extras = 2

fn pvec_rebalance(l &PVNode, c &PVNode, r &PVNode, shift int, top bool) (&PVNode, int) {
	mut all := []&PVNode{cap: 2 * pvec_width + 2}
	if !isnil(l) {
		all << l.kids[..l.kids.len - 1]
	}
	all << c.kids
	if !isnil(r) {
		all << r.kids[1..]
	}
	plan := pvec_concat_plan(all, shift)
	merged := pvec_execute_plan(all, plan, shift)
	if merged.len <= pvec_width {
		node := pvec_mk_sized(merged, shift)
		if top {
			return node, shift
		}
		return pvec_mk_sized([node], shift + pvec_bits), shift + pvec_bits
	}
	left := pvec_mk_sized(merged[..pvec_width].clone(), shift)
	right := pvec_mk_sized(merged[pvec_width..].clone(), shift)
	return pvec_mk_sized([left, right], shift + pvec_bits), shift + pvec_bits
}

fn pvec_slots(n &PVNode, shift int) int {
	return if shift == pvec_bits { n.vals.len } else { n.kids.len }
}

fn pvec_concat_plan(all []&PVNode, shift int) []int {
	mut sizes := []int{cap: all.len}
	mut total := 0
	for n in all {
		k := pvec_slots(n, shift)
		sizes << k
		total += k
	}
	optimal := (total - 1) / pvec_width + 1
	mut len := sizes.len
	mut i := 0
	for optimal + pvec_extras < len {
		for sizes[i] > pvec_width - pvec_invariant {
			i++
		}
		mut remaining := sizes[i]
		for remaining > 0 {
			min_size := if remaining + sizes[i + 1] < pvec_width {
				remaining + sizes[i + 1]
			} else {
				pvec_width
			}
			sizes[i] = min_size
			remaining = remaining + sizes[i + 1] - min_size
			i++
		}
		for j := i; j < len - 1; j++ {
			sizes[j] = sizes[j + 1]
		}
		len--
		i--
	}
	return sizes[..len].clone()
}

// pvec_execute_plan builds the children the plan sizes (the nodes on the seam
// are children of a node at `shift`: leaves when shift is pvec_bits).
fn pvec_execute_plan(all []&PVNode, plan []int, shift int) []&PVNode {
	mut out := []&PVNode{cap: plan.len}
	mut idx := 0
	mut offset := 0
	for want in plan {
		old := all[idx]
		if offset == 0 && pvec_slots(old, shift) == want {
			out << old
			idx++
			continue
		}
		if shift == pvec_bits {
			mut vals := []Node{cap: want}
			for vals.len < want {
				o := all[idx]
				take := if want - vals.len < o.vals.len - offset {
					want - vals.len
				} else {
					o.vals.len - offset
				}
				vals << o.vals[offset..offset + take]
				offset += take
				if offset == o.vals.len {
					idx++
					offset = 0
				}
			}
			out << &PVNode{
				vals: vals
			}
		} else {
			mut kids := []&PVNode{cap: want}
			for kids.len < want {
				o := all[idx]
				take := if want - kids.len < o.kids.len - offset {
					want - kids.len
				} else {
					o.kids.len - offset
				}
				kids << o.kids[offset..offset + take]
				offset += take
				if offset == o.kids.len {
					idx++
					offset = 0
				}
			}
			out << pvec_mk_sized(kids, shift - pvec_bits)
		}
	}
	return out
}

// ── transient updates (slice 3: fold and accumulate shapes) ─────────────────
//
// A fold whose step answers `[$array:put $acc …]` or `[$array:append $acc …]`
// and names its accumulator nowhere else leaves each step's operand dead the
// moment the step answers. The evaluator then runs the fold under a TOKEN
// (cx-core-code's eval_reduce_directive, which proves that shape), and these
// updates write in place every node the token owns — a node an earlier update
// under the same token made — copying only the nodes it does not own (the
// init value's, or anything shared). A value the fold answers is an ordinary
// persistent vector afterwards: a persistent update never writes an owned
// node, and no later fold holds this token. Same answers as set/push; no
// O(log32 n) path copy per step once the path is owned.

// set_owned is set under the transient token `tok`.
pub fn (v &PVec) set_owned(tok voidptr, i int, x Node) &PVec {
	toff := v.tail_off()
	if i >= toff {
		mut t := unsafe { v.tail }
		if v.tail_edit != tok {
			t = []Node{cap: pvec_width}
			t << v.tail
		}
		t[i - toff] = x
		return &PVec{
			cnt:       v.cnt
			shift:     v.shift
			root:      v.root
			tail:      t
			tail_edit: tok
			head:      v.head
		}
	}
	return &PVec{
		cnt:       v.cnt
		shift:     v.shift
		root:      pvec_assoc_owned(tok, v.shift, v.root, i + v.head, x)
		tail:      v.tail
		tail_edit: v.tail_edit
		head:      v.head
	}
}

fn pvec_assoc_owned(tok voidptr, level int, node &PVNode, i int, x Node) &PVNode {
	mut n := unsafe { node }
	if node.edit != tok {
		n = &PVNode{
			kids:  node.kids.clone()
			vals:  node.vals.clone()
			sizes: node.sizes
			edit:  tok
		}
	}
	if level == 0 {
		unsafe {
			n.vals[i] = x
		}
		return n
	}
	slot, start := pvec_child_slot(n, level, i)
	unsafe {
		n.kids[slot] = pvec_assoc_owned(tok, level - pvec_bits, n.kids[slot], i - start, x)
	}
	return n
}

// push_owned is push under the transient token `tok`: an owned tail grows in
// place (it was allocated with room for 32); a full tail joins the tree.
pub fn (v &PVec) push_owned(tok voidptr, x Node) &PVec {
	if v.tail.len < pvec_width {
		mut t := unsafe { v.tail }
		if v.tail_edit != tok {
			t = []Node{cap: pvec_width}
			t << v.tail
		}
		t << x
		return &PVec{
			cnt:       v.cnt + 1
			shift:     v.shift
			root:      v.root
			tail:      t
			tail_edit: tok
			head:      v.head
		}
	}
	root, shift := pvec_tree_push_leaf(v.root, v.shift, &PVNode{ vals: v.tail })
	mut t := []Node{cap: pvec_width}
	t << x
	return &PVec{
		cnt:       v.cnt + 1
		shift:     shift
		root:      root
		tail:      t
		tail_edit: tok
		head:      v.head
	}
}

// to_slice answers the items in order — O(n), a fresh slice.
pub fn (v &PVec) to_slice() []Node {
	mut out := []Node{cap: v.cnt + v.head}
	pvec_collect(v.root, v.shift, mut out)
	out << v.tail
	if v.head > 0 {
		return out[v.head..].clone()
	}
	return out
}

fn pvec_collect(node &PVNode, level int, mut out []Node) {
	if level == 0 {
		out << node.vals
		return
	}
	for k in node.kids {
		pvec_collect(k, level - pvec_bits, mut out)
	}
}

// ── the array value a persistent vector backs ────────────────────────────────
//
// A vector-backed array is an Element (the evaluator's array marker) whose own
// `items` are EMPTY and whose ElementMeta.opaque is a PVecBox — the slot no
// emitter, codec, equality or canonical form reads. `Node.element()` is the one
// door to an Element payload: on such an array it answers a flat twin built
// from the vector on first use and kept on the box (pvec_flat_twin), so every
// reader in every repository sees the ordinary flat item list without knowing
// the vector exists, and pays the O(n) walk once per value. The array
// operations that know the vector (cx-core-code's stdlib_array: size, get,
// put, append …) read it through `Node.array_pvec()` without building the twin.
//
// The box names the payload it was made for (`owner`), so an Element copied
// with this meta but other items — or a copy of the twin — never reads a vector
// that is not its own.

@[heap]
struct PVecState {
mut:
	vec   &PVec    = unsafe { nil }
	owner voidptr  = unsafe { nil }
	twin  &Element = unsafe { nil }
}

// pvec_twin_lock — one spin lock for every twin build (a build happens once
// per value, on its first flat read; a per-value mutex cost an allocation and
// a pthread init on every put).
@[heap]
struct PVecTwinLock {
mut:
	held u64
}

const pvec_twin_lock = &PVecTwinLock{}

pub struct PVecBox {
	st &PVecState = unsafe { nil }
}

pub fn (b PVecBox) opaque_kind() string {
	return 'persistent-vector'
}

// mk_pvec_array answers the array element named `name` that `vec` backs.
// `has_err` is its contains-err bit (RULED: 1239-a), which the caller derives
// from the operand and the item it wrote — never a rescan of the items.
pub fn mk_pvec_array(name string, vec &PVec, flags u16) Node {
	st := &PVecState{
		vec: vec
	}
	mut el := Element{
		name: name
	}
	el.set_opaque(OpaqueValue(PVecBox{ st: st }))
	n := mk_element_grown(el, flags)
	unsafe {
		st.owner = voidptr(n.u.p_element)
	}
	return n
}

// pvec_state_of answers the vector state an Element payload owns, or none.
@[inline]
fn pvec_state_of(p &Element) ?&PVecState {
	if p.items.len != 0 || isnil(p.meta) {
		return none
	}
	ov := p.meta.opaque or { return none }
	if ov is PVecBox {
		st := ov.st
		if !isnil(st) && st.owner == voidptr(p) {
			return st
		}
	}
	return none
}

// pvec_flat_twin answers the flat Element a vector-backed payload reads as,
// building it once (under the box's lock: two threads never build two).
fn pvec_flat_twin(p &Element) ?&Element {
	mut st := pvec_state_of(p) or { return none }
	t := st.twin
	if !isnil(t) {
		return t
	}
	for C.atomic_exchange_u64(voidptr(&pvec_twin_lock.held), 1) != 0 {
	}
	if isnil(st.twin) {
		mut twin := &Element{
			...*p
			items: st.vec.to_slice()
		}
		st.twin = twin
	}
	t2 := st.twin
	C.atomic_store_u64(voidptr(&pvec_twin_lock.held), 0)
	return t2
}

// array_pvec answers the persistent vector this node's array payload is, or
// none for any other node (a flat array included). It never builds the flat
// twin — the door the array operations use to stay O(log32 n).
pub fn (n Node) array_pvec() ?&PVec {
	if n.nkind != .element {
		return none
	}
	p := unsafe { n.u.p_element }
	if isnil(p) {
		return none
	}
	st := pvec_state_of(p) or { return none }
	// The flat twin, once built, is a read view: an array value is immutable,
	// so the vector stays the operations' operand (answering none here made a
	// fold that read its accumulator once copy it at every later step).
	return st.vec
}

// element_head answers this node's Element payload WITHOUT building a
// vector-backed array's flat twin — for a reader of the name, the attributes
// or the meta only (a type test, a marker check). On such an array its
// `items` are EMPTY: a reader of the items goes through `element()`.
pub fn (n Node) element_head() &Element {
	if n.nkind != .element {
		panic(node_kind_panic('element', n))
	}
	p := unsafe { n.u.p_element }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('Element', n))
	}
	return p
}


// payload_id answers an element node's payload address — the identity a
// transient fold recognises its accumulator by (cx-core-code's [?reduce]);
// nil for any other node.
pub fn (n Node) payload_id() voidptr {
	if n.nkind != .element {
		return unsafe { nil }
	}
	return unsafe { voidptr(n.u.p_element) }
}
