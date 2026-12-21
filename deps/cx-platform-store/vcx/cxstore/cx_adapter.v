module cxstore

import cx

// cx_adapter — content-addresses a parsed CX document into the object graph
// (object_model.md §4 + §7). Each element becomes a Node object whose own data
// (name/attrs/meta, children stripped) is ast_bin-encoded, plus a seqtree spine
// over its content-addressed children. Scalars become Leaf objects. Because
// children are addressed through the seqtree and excluded from the parent's own
// bytes, editing one deep element rehashes only the path from that node to the
// document root — and every untouched subtree dedups across versions.

pub const obj_doc = u8(4)

// store_document content-addresses an entire parsed CX document and returns the
// document-root hash. All objects are written into `sink`. The doc object is
//   v1  [obj_doc][1][prolog_seq_root:32][elements_seq_root:32]
//   v2  [obj_doc][2][prolog count:u16][entries…][elements count:u16][entries…]
// v2 (cx-private#784, write amplification; store.md §7) is written when the
// prolog and the element sequence each hold at most `fanout` items — every
// journal entry and nearly every document. Its sequences are inlined exactly
// as an obj_node_inline's children are (child hashes, small leaves carried),
// so a small document is one root object fewer: the seq-tree spine object a
// one-element sequence cost (37 bytes, plus its pack entry and index record).
// Elements stay objects of their own, so cross-document subtree dedup is
// unchanged. A v1 root still loads.
//
// A document that IS one element (no prolog, one top-level element) has no
// doc object at all: its root is that element's node object, the same object
// the element is wherever else it occurs (cx-private#784; a journal entry and
// its payload are such documents). load_document_from reads a node root as
// that one-element document.
//
// Every payload it puts is a buffer it has just built and never writes again, so the sink keeps
// it (put_owned) rather than a copy; each element's own data is emitted through ONE scratch
// element (OwnScratch) rather than a heap Element a child
// (https://github.com/cx-home/cx-platform-store/issues/174 C3: 5.5 MB of a 12,000-child put).
pub fn store_document(mut sink ObjectSink, doc cx.Document, fanout int) []u8 {
	mut sc := new_own_scratch()
	if doc.prolog.len == 0 && doc.elements.len == 1 && doc.elements[0].is_element() {
		return store_element(mut sink, mut sc, doc.elements[0].element(), fanout)
	}
	if doc.prolog.len <= fanout && doc.elements.len <= fanout {
		mut payload := [obj_doc, u8(2)]
		put_inline_items(mut sink, mut sc, mut payload, doc.prolog, fanout)
		put_inline_items(mut sink, mut sc, mut payload, doc.elements, fanout)
		return put_built(mut sink, payload)
	}
	mut prolog_h := [][]u8{cap: doc.prolog.len}
	for n in doc.prolog {
		prolog_h << store_item_sc(mut sink, mut sc, n, fanout)
	}
	prolog_root := build_seqtree(mut sink, prolog_h, fanout)
	mut elem_h := [][]u8{cap: doc.elements.len}
	for el in doc.elements {
		elem_h << store_item_sc(mut sink, mut sc, el, fanout)
	}
	elem_root := build_seqtree(mut sink, elem_h, fanout)
	mut payload := [obj_doc, u8(1)]
	payload << prolog_root
	payload << elem_root
	return put_built(mut sink, payload)
}

// OwnScratch — the one element node store_document emits each element's own data through: the
// element's fields with no items, written over the same Element each time. ast_bin reads the
// payload, not the node's flags, so the bytes are the ones a fresh shallow element emits.
struct OwnScratch {
mut:
	node cx.Node
	el   &cx.Element = unsafe { nil }
}

fn new_own_scratch() OwnScratch {
	n := cx.mk_element(cx.Element{})
	return OwnScratch{
		node: n
		el:   n.element_mut()
	}
}

// set makes the scratch element `e` with its children stripped (a node object's own data)
fn (mut sc OwnScratch) set(e &cx.Element) {
	unsafe {
		*sc.el = *e
		sc.el.items = e.items[..0]
	}
}

// put_built puts a payload store_document has just built: the sink keeps the buffer itself when it
// is tight (no copy), and a copy when it grew past its reserve — a kept buffer's slack would live
// as long as the sink (a store's live in-memory graph)
@[inline]
fn put_built(mut sink ObjectSink, payload []u8) []u8 {
	if payload.cap - payload.len > 16 + payload.len / 8 {
		return sink.put(payload)
	}
	return sink.put_owned(payload)
}

// put_built_to is put_built with the object name appended to `out`
@[inline]
fn put_built_to(mut sink ObjectSink, payload []u8, mut out []u8) {
	if payload.cap - payload.len > 16 + payload.len / 8 {
		sink.put_to(payload, mut out)
		return
	}
	sink.put_owned_to(payload, mut out)
}

fn store_item(mut sink ObjectSink, n cx.Node, fanout int) []u8 {
	mut sc := new_own_scratch()
	return store_item_sc(mut sink, mut sc, n, fanout)
}

fn store_item_sc(mut sink ObjectSink, mut sc OwnScratch, n cx.Node, fanout int) []u8 {
	if n.is_element() {
		return store_element(mut sink, mut sc, n.element(), fanout)
	}
	return put_built(mut sink, leaf_payload(n, cx.emit_node_bin(n)))
}

// store_item_sc_to is store_item_sc with the object name appended to `out`
fn store_item_sc_to(mut sink ObjectSink, mut sc OwnScratch, n cx.Node, fanout int, mut out []u8) {
	if n.is_element() {
		store_element_to(mut sink, mut sc, n.element(), fanout, mut out)
		return
	}
	put_built_to(mut sink, leaf_payload(n, cx.emit_node_bin(n)), mut out)
}

// leaf_payload — a leaf object: [obj_leaf][1][framed ast_bin of the node]; or,
// when ast_bin cannot hold the node, [obj_leaf][2][the node's cx text]
// (cx-platform-store#35; store.md §7). ast_bin counts a container's children
// and attributes in 16 bits, so a list of 65,536 records or more inside a map,
// array or sequence leaf was written with its count wrapped (65,536 read back
// as none) while the document's address covered every record: get-doc then
// refused it (CXER1120). `bin` is the node's ast_bin, already made.
fn leaf_payload(n cx.Node, bin []u8) []u8 {
	// a container of more than 0xFFFF children takes at least one byte each
	if bin.len > 0xFFFF && !leaf_bin_holds(n) {
		mut p := [obj_leaf, u8(2)]
		p << cx.emit_cx(cx.Document{
			elements: [n]
		}).bytes()
		return p
	}
	mut p := []u8{cap: bin.len + 2}
	p << obj_leaf
	p << u8(1)
	p << bin
	return p
}

// leaf_bin_holds — every count ast_bin writes for `n` fits its 16 bits: the
// children and attributes of each element, directive and block, and the items
// of each sequence, array and map, at every depth.
fn leaf_bin_holds(n cx.Node) bool {
	lim := 0xFFFF
	match n.kind() {
		.element {
			e := n.element()
			if e.attrs.len > lim || e.items.len + 1 > lim {
				return false
			}
			for it in e.items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
		}
		.cx_directive_node {
			d := n.cx_directive_node()
			if d.attrs.len > lim || d.items.len > lim {
				return false
			}
			for it in d.items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
		}
		.eval_directive_node {
			d := n.eval_directive_node()
			if d.attrs.len > lim || d.items.len > lim {
				return false
			}
			for it in d.items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
		}
		.block_content_node {
			for it in n.block_content_node().items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
			return n.block_content_node().items.len <= lim
		}
		.sequence_node {
			sq := n.sequence_node()
			if sq.items.len > lim {
				return false
			}
			for it in sq.items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
		}
		.array_node {
			ar := n.array_node()
			if ar.items.len > lim {
				return false
			}
			for it in ar.items {
				if !leaf_bin_holds(it) {
					return false
				}
			}
		}
		.map_node {
			mp := n.map_node()
			if mp.len() > lim {
				return false
			}
			for en in mp.entries() {
				if !leaf_bin_holds(en.value) {
					return false
				}
			}
		}
		else {}
	}

	return true
}

// leaf_node — the node a leaf object holds (leaf_payload's two forms).
fn leaf_node(payload []u8) !cx.Node {
	if payload[1] == 2 {
		d := cx.parse(payload[2..].bytestr()) or {
			return error('cxstore: a text leaf does not parse: ${err.msg()}')
		}
		if d.prolog.len != 0 || d.elements.len != 1 {
			return error('cxstore: a text leaf is not one node')
		}
		return d.elements[0]
	}
	return cx.node_from_bin(payload[2..])!
}

// put_inline_items appends an inline child list — [count:u16] then, per item,
// child_tag_hash + the item's object hash, or child_tag_leaf + u16 length + a
// small leaf's ast_bin (a large leaf stays a shared object) — the children of
// an obj_node_inline and the sequences of a v2 doc root.
fn put_inline_items(mut sink ObjectSink, mut sc OwnScratch, mut body []u8, items []cx.Node, fanout int) {
	put_u16(mut body, u16(items.len))
	for item in items {
		if item.is_element() {
			body << child_tag_hash
			store_element_to(mut sink, mut sc, item.element(), fanout, mut body)
		} else {
			bin := cx.emit_node_bin(item)
			if bin.len <= leaf_inline_max {
				body << child_tag_leaf
				put_u16(mut body, u16(bin.len))
				body << bin
			} else {
				body << child_tag_hash
				put_built_to(mut sink, leaf_payload(item, bin), mut body)
			}
		}
	}
}

fn store_element(mut sink ObjectSink, mut sc OwnScratch, e &cx.Element, fanout int) []u8 {
	mut out := []u8{cap: 32}
	store_element_to(mut sink, mut sc, e, fanout, mut out)
	return out
}

// store_element_to stores element `e` and appends its object name to `out` (a parent's child
// list or flat hash list): a child's name is written where it is read, never allocated on its
// own (https://github.com/cx-home/cx-platform-store/issues/174)
fn store_element_to(mut sink ObjectSink, mut sc OwnScratch, e &cx.Element, fanout int, mut out []u8) {
	// node object own-data = the element with its children stripped, so a child
	// edit never perturbs the parent's own bytes (only its child refs). It is measured here and
	// written straight into the payload after the children (cx.emit_node_bin_to): the scratch is
	// set again then, since a child's store reuses it (cx-platform-store#174: the own data was
	// emitted to its own buffer and copied in behind the header, 266 B a child)
	sc.set(e)
	own_len := cx.node_bin_len(sc.node)
	if e.items.len <= fanout {
		// #129 D6: inline the child sequence — no seq-tree spine object, and small
		// leaves carried inline rather than as their own objects.
		// cx-platform-store#60: the payload is built in one buffer sized for
		// its parts (the child list written in place, not into a body copied
		// after) — the same bytes: [obj_node_inline][1][child list][own]
		mut payload := []u8{cap: 4 + 34 * e.items.len + own_len}
		payload << obj_node_inline
		payload << u8(1)
		put_inline_items(mut sink, mut sc, mut payload, e.items, fanout)
		sc.set(e)
		cx.emit_node_bin_to(mut payload, sc.node)
		put_built_to(mut sink, payload, mut out)
		return
	}
	// large child list: keep the seq-tree (its O(log N) sharing earns its keep). The child
	// names go to one flat list, 32 B a child (cx-platform-store#174: an array a child before)
	mut flat := []u8{cap: 32 * e.items.len}
	// a child an object, and the seq-tree's nodes (about one a fanout/2 children)
	sink.reserve(e.items.len + 2 * e.items.len / fanout + 2)
	for item in e.items {
		store_item_sc_to(mut sink, mut sc, item, fanout, mut flat)
	}
	seq_root := build_seqtree_flat(mut sink, flat, fanout)
	mut payload := []u8{cap: 2 + 32 + own_len}
	payload << obj_node
	payload << u8(1)
	payload << seq_root[..32]
	sc.set(e)
	cx.emit_node_bin_to(mut payload, sc.node)
	put_built_to(mut sink, payload, mut out)
}

// ── load (object graph → cx.Document) ─────────────────────────────────

// load_document_from reconstructs a cx.Document from a doc-root hash using the
// given object getter (sink, pack, or store). Inverse of store_document.
pub fn load_document_from(get Getter, doc_root []u8) !cx.Document {
	payload := get.get(doc_root) or { return error('cxstore: doc root not found') }
	load_depth_in()
	defer {
		load_depth_out()
	}
	if payload.len >= 2 && (payload[0] == obj_node || payload[0] == obj_node_inline) {
		// a one-element document: its root is the element's node
		return cx.Document{
			elements: [load_item(get, doc_root)!]
		}
	}
	if payload.len >= 2 && payload[0] == obj_doc && payload[1] == 2 {
		prolog, at := load_inline_items(get, payload, 2)!
		elements, end := load_inline_items(get, payload, at)!
		if end != payload.len {
			return error('cxstore: doc root has trailing bytes')
		}
		return cx.Document{
			prolog:   prolog
			elements: elements
		}
	}
	if payload.len < 66 || payload[0] != obj_doc {
		return error('cxstore: not a doc object')
	}
	prolog := load_seq(get, payload[2..34])!
	elements := load_seq(get, payload[34..66])!
	return cx.Document{
		prolog:   prolog
		elements: elements
	}
}

// load_inline_items reads the inline child list at payload[at..] (see
// put_inline_items) and answers its items and the offset past it.
// inline_entry_min — the fewest bytes one inline child entry takes: child_tag_leaf + a u16 length
const inline_entry_min = 3

fn load_inline_items(get Getter, payload []u8, at int) !([]cx.Node, int) {
	if at + 2 > payload.len {
		return error('cxstore: truncated inline child count')
	}
	count := int(read_u16(payload, at))
	mut off := at + 2
	// the count sizes the item list before any entry is read: refuse one its bytes cannot hold
	// (the smallest entry is a tagged leaf of length 0: 3 bytes), as collect_flat's
	// seqnode_count_fits and cx-core-data's count_fits (judge 11:00 ET 12-12 on
	// https://github.com/cx-home/cx-platform-store/issues/174)
	if count > (payload.len - off) / inline_entry_min {
		return error('cxstore: inline child count ${count} overstates its ${payload.len - off} bytes')
	}
	mut items := []cx.Node{cap: count}
	for _ in 0 .. count {
		if off >= payload.len {
			return error('cxstore: truncated inline node entries')
		}
		tag := payload[off]
		off++
		match tag {
			child_tag_hash {
				if off + 32 > payload.len {
					return error('cxstore: truncated inline child hash')
				}
				ch := payload[off..off + 32]
				off += 32
				items << load_item(get, ch)!
			}
			child_tag_leaf {
				if off + 2 > payload.len {
					return error('cxstore: truncated inline leaf length')
				}
				ln := int(read_u16(payload, off))
				off += 2
				if off + ln > payload.len {
					return error('cxstore: truncated inline leaf body')
				}
				items << cx.node_from_bin(payload[off..off + ln])!
				off += ln
			}
			else {
				return error('cxstore: unknown inline child tag ${tag}')
			}
		}
	}
	return items, off
}

fn load_seq(get Getter, seq_root []u8) ![]cx.Node {
	// the child hashes in ONE flat buffer, 32 B a child (collect_flat_via): an array of its own
	// a hash was 1.5 MB of a 12,000-child load (https://github.com/cx-home/cx-platform-store/issues/174)
	flat := collect_flat(get, seq_root)!
	count := flat.len / 32
	mut out := []cx.Node{cap: count}
	// a seq wider than the reader's page cache takes loads its children wide (load_wide.v)
	wide := load_wide_enter(seq_root, count)
	for i := 0; i < flat.len; i += 32 {
		n := load_item(get, flat[i..i + 32]) or {
			load_wide_exit(wide)
			return err
		}
		out << n
	}
	load_wide_exit(wide)
	return out
}

// wrap_loaded answers own — an Element node node_from_bin just decoded, no items of its own —
// with items as its children: in place, own's Element takes the items and the node its flags,
// as mk_element computes them (the propagated bits of name + table, which own carries, OR the
// items'). load_item copied the Element by value and wrapped the copy with mk_element: a second
// Element on the heap a child, 2.6 MB of a 12,000-child load
// (https://github.com/cx-home/cx-platform-store/issues/174). An Element with metadata takes the
// copy path: element() of a persistent-vector or shaped payload answers its flat twin (which
// copies the metadata), not the node's own Element.
fn wrap_loaded(own cx.Node, items []cx.Node) cx.Node {
	mut el := own.element_mut()
	if !isnil(el.meta) || el.items.len != 0 {
		mut cp := *own.element()
		cp.items = items
		return cx.mk_element(cp)
	}
	if items.len == 0 {
		return own
	}
	el.items = items
	mut f := own.flags & cx.node_flag_propagated
	for it in items {
		f |= it.flags & cx.node_flag_propagated
		if f == cx.node_flag_propagated {
			break
		}
	}
	return cx.Node{
		nkind: .element
		flags: f
		u:     own.u
	}
}

fn load_item(get Getter, h []u8) !cx.Node {
	payload := get.get(h) or { return error('cxstore: object ${h.hex()} not found') }
	// the reads under this one go a depth deeper (load_depth): payload is walked after them
	load_depth_in()
	defer {
		load_depth_out()
	}
	if payload.len < 2 {
		return error('cxstore: truncated object')
	}
	match payload[0] {
		obj_leaf {
			return leaf_node(payload)!
		}
		obj_node {
			if payload.len < 34 {
				return error('cxstore: truncated node object')
			}
			seq_root := payload[2..34]
			own := cx.node_from_bin(payload[34..])!
			if own.is_element() {
				return wrap_loaded(own, load_seq(get, seq_root)!)
			}
			return error('cxstore: node object own-data is not an Element')
		}
		obj_node_inline {
			// [obj_node_inline][ver][count:u16][entries…][own ast_bin]
			items, off := load_inline_items(get, payload, 2)!
			own := cx.node_from_bin(payload[off..])!
			if own.is_element() {
				return wrap_loaded(own, items)
			}
			return error('cxstore: inline node object own-data is not an Element')
		}
		else {
			return error('cxstore: unexpected object kind ${payload[0]}')
		}
	}
}

// ── Store high-level document API ─────────────────────────────────────

// commit_document content-addresses a document into a fresh pack, registers the
// pack in the store, and advances ref_name to the new document root.
pub fn (mut s Store) commit_document(doc cx.Document, ref_name string, pack_path string, reflog_path string) ! {
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	payloads := sink.payloads()
	write_pack(pack_path, payloads)!
	r := open_pack(pack_path)!
	idx := s.packs.len
	s.packs << r
	for hh in r.hashes() {
		hk := hh.hex()
		if hk !in s.location {
			s.location[hk] = idx
		}
	}
	rl := open_reflog(reflog_path)
	rl.commit(ref_name, root, 'cxstore'.bytes())!
}

// load_document resolves ref_name to its current root and reconstructs the doc.
pub fn (s &Store) load_document(ref_name string, reflog_path string) !cx.Document {
	rl := open_reflog(reflog_path)
	root := rl.current_root(ref_name) or { return error('cxstore: ref ${ref_name} not found') }
	return load_document_from(s, root)!
}
