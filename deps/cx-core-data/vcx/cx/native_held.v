module cx

// ── The native-held node (cx-private#1934 lever 8b; cxdm.md §2.10, ast.md §NativeHeld) ──
//
// A `NativeHeld` is a value another runtime owns in its own memory — the
// native backend's answer of a tree or array type, kept in the arena that
// built it — standing in a walker binding as a Node. Nothing in this module
// knows what the holder keeps: the node carries the holder's handle, the
// name of the type the value signs with, and two functions of the holder's —
// one that materialises the value as an ordinary Node, one that releases the
// holder's memory. This module owns the discipline, not the memory.
//
// WHY THIS EXISTS. binary-trees' `[= $long-lived [$tree $deepest]]` answers
// natively and was converted OUT into 2^17 walker nodes at once, although the
// only reader, `[$check $long-lived]`, is itself native: the walker copy
// slowed every later native line by ~5–8 ms (the collector scans it) and
// doubled the peak (bin/native-epic/lever8-design.md). A held node keeps the
// answer where it was built; a native reader whose signature names the held
// type takes it by its handle, and a walker reader forces it once.
//
// THE FORCING DISCIPLINE is the lazy record's (lazy_record.v): a held node
// reaching general code must be forced first, and `force` is the one way to
// read it. Forcing is idempotent — the first call materialises and memoises,
// every later call answers the memo — and the memo outlives a release, so a
// walker reader that comes after the holder let go still reads the value.
// A held node is never written through: the value it stands for is immutable.
pub struct NativeHeld {
pub:
	// type_name is the name of the type the holder signs the value with — the
	// name a seed, a schema or a native signature reads (never 'NativeHeld').
	type_name string
	// handle is the holder's own reference to the value. Opaque here.
	handle voidptr
	// force_fn materialises the held value as an ordinary Node. Called at
	// most once, by `force`.
	force_fn fn (voidptr) Node = unsafe { nil }
	// release_fn gives the holder's memory back. Called at most once, by
	// `release`; a holder with nothing to release leaves it nil.
	release_fn fn (voidptr) = unsafe { nil }
pub mut:
	// memo is the materialised value once `force` ran (kind .invalid before).
	memo     Node
	forced   bool
	released bool
}

// new_native_held wraps a holder's value. `type_name` is the type it signs
// with; `force_fn` must answer the whole value as a Node.
pub fn new_native_held(type_name string, handle voidptr, force_fn fn (voidptr) Node, release_fn fn (voidptr)) NativeHeld {
	return NativeHeld{
		type_name:  type_name
		handle:     handle
		force_fn:   force_fn
		release_fn: release_fn
	}
}

// force materialises the held value once and answers the memo after that.
// A held node without a materialiser is a broken invariant (the holder built
// the node wrong), not bad input: it fails loudly, like the lazy record.
pub fn (mut h NativeHeld) force() Node {
	if h.forced {
		return h.memo
	}
	if h.force_fn == unsafe { nil } {
		panic('native held: a ${h.type_name} value with no materialiser — the holder that built the node must name one (lever 8b)')
	}
	h.memo = h.force_fn(h.handle)
	h.forced = true
	return h.memo
}

// release gives the holder's memory back, once. The memo, if any, stays
// readable; a force after a release that never forced is the holder's
// error and `force_fn` must say so.
pub fn (mut h NativeHeld) release() {
	if h.released {
		return
	}
	h.released = true
	if h.release_fn != unsafe { nil } {
		h.release_fn(h.handle)
	}
}

// force_held materialises a held node for a reader that holds only the Node:
// the general emitters' one call. Panics on any other kind, by name.
pub fn (n Node) force_held() Node {
	mut h := n.native_held_mut()
	return h.force()
}
