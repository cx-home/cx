module store

import code { is_err_value, mk_err, render_canonical }
import cx
import cxstore

// store_vis_repl.v — class-scoped replication (store.md §6.7 slice 2,
// cx-private#1939 S2-3b; RULED: STREAM-1, VIS801 = (a)).
//
// A session bound below the top class syncs its class corpus: `refs` answers
// a class address's CLASS root (the object graph of that document's class
// view, links rewritten in-class), `objects-have`/`objects-get` answer only
// objects of class views this mount served at that class, and `log` answers
// the per-epoch history by class address (ref@class). A peer that fetches
// over such a session receives projected documents under their class
// addresses and never a true hash or object below the class, so the replica
// verifies as a closed, hash-consistent corpus. The class objects are
// derived state (MemStore.vis_objs / vis_roots), rebuilt on demand and
// dropped on every erase.

// vis_repl_fresh drops the class replication state when an erase has
// happened since it was built.
fn vis_repl_fresh(mut ms MemStore) {
	if ms.vis_objs_gen != ms.vis_gen {
		ms.vis_objs = map[string]&cxstore.ObjectSink{}
		ms.vis_roots = map[string][]u8{}
		ms.vis_objs_gen = ms.vis_gen
	}
}

// vis_class_node answers the class-`cls` view at `key` that a session may
// read: a class-corpus address this mount served at `cls`, or a true hash
// whose projection is itself (sx_vis_get's rule); none for anything else
// (absent, erased, concealing, a blob).
fn vis_class_node(ms &MemStore, local cx.Node, cls string, key string) ?cx.Node {
	if key in ms.erased {
		return none
	}
	mut want := key + '@' + cls
	if d := ms.vis_derived[key] {
		_, dcls := vis_split_key(d)
		if dcls != cls {
			return none
		}
		want = d
	}
	r := store_stdlib_builtin_inner('store-get-doc', [local, store_str(want)]) or { return none }
	if is_err_value(r) || !r.is_element() {
		return none
	}
	h := cx.cx_node_hash(r) or { return none }
	if h != key {
		return none
	}
	return r
}

// vis_repl_sink answers the class-`cls` object sink (created empty).
fn vis_repl_sink(mut ms MemStore, cls string) &cxstore.ObjectSink {
	if s := ms.vis_objs[cls] {
		return s
	}
	s := &cxstore.ObjectSink{}
	ms.vis_objs[cls] = s
	return s
}

// vis_class_root answers the class root of the class address `key` at
// `cls`, building that view's object graph into the class sink: a structured
// document's class view is decomposed exactly as the mount stores documents
// (its model), a blob is its own view (its true objects; no labels). none:
// the key is no class-`cls` address.
fn vis_class_root(mut ms MemStore, local cx.Node, cls string, key string) ?[]u8 {
	vis_repl_fresh(mut ms)
	rk := cls + '|' + key
	if r := ms.vis_roots[rk] {
		return r
	}
	mut sink := vis_repl_sink(mut ms, cls)
	mut root := []u8{}
	if store_root_is_blob(ms, key) {
		if key in ms.erased {
			return none
		}
		tr := store_root(ms, key) or { return none }
		live := cxstore.mark_live(store_graph_getter(ms), [tr])
		// cx-platform-store#128: a fetch of the walk that failed leaves a
		// short live set — no class root and nothing in the class sink; the
		// session's reply answers store_miss_err (vis_miss_reply)
		if store_miss_pending(ms) {
			return none
		}
		for _, p in live {
			sink.put(p)
		}
		root = tr.clone()
	} else {
		r := vis_class_node(ms, local, cls, key) or { return none }
		if ms.model == 'document' {
			root = sink.put(render_canonical(r).bytes())
		} else {
			root = cxstore.store_document(mut sink, cx.Document{
				elements: [r]
			}, cxstore.default_fanout)
		}
	}
	ms.vis_roots[rk] = root
	return root
}

// vis_miss_reply: a class root that did not come back because a fetch of
// its walk failed is answered as that failure (store_miss_err: CXER1131 /
// CXER1101 …), never present=false or a log line with no root
// (cx-platform-store#128). true = the error was sent.
fn vis_miss_reply(mut srv StoreXspServer, mut c SxConn, stream i64, mut guard MemStore) bool {
	if !store_miss_pending(guard) {
		return false
	}
	e := store_miss_err(mut guard) or {
		mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: object fetch failed walking a class root')
	}
	sx_error_locked(mut srv, c.id, stream, e)
	return true
}

// sx_vis_refs_locked answers `refs` at class `cls`: each key's class root,
// present=false for a key that is no class-`cls` address.
fn sx_vis_refs_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node, mut guard MemStore, cls string) {
	mut sb := '[refs-result'
	for it in req.items {
		if it.is_element() && it.element().name == 'k' {
			k := sw_attr(it.element(), 'key')
			if k == '' {
				continue
			}
			if root := vis_class_root(mut guard, local, cls, k) {
				mh := cx.cx_multihash_encode('sha2-256', root) or {
					sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
						'E_XSP_STORE_INTERNAL: multihash encode failed'))
					return
				}
				sb += ' [r key="${sw_msg_esc(k)}" present=true root::bytes=0x${mh.hex()}]'
			} else {
				if vis_miss_reply(mut srv, mut c, stream, mut guard) {
					return
				}
				sb += ' [r key="${sw_msg_esc(k)}" present=false]'
			}
		}
	}
	sx_reply_locked(mut srv, c.id, stream, sb + ']')
}

// sx_vis_objects_locked answers `objects-have` / `objects-get` at class
// `cls` from the class sink only: an object of no class view this mount
// served at `cls` is missing (have) or omitted (get), exactly like an
// absent one — no existence oracle for the true object graph.
fn sx_vis_objects_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, mut guard MemStore, cls string) {
	vis_repl_fresh(mut guard)
	sink := vis_repl_sink(mut guard, cls)
	have := req.name == 'objects-have'
	mut sb := if have { '[have-result' } else { '[get-result' }
	for it in req.items {
		if it.is_element() && it.element().name == 'o' {
			mh, _, digest := sx_mh_attr(it.element(), 'h') or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
					'E_XSP_STORE_ADDRESS: ${req.name}: h must be a registered varint multihash (h::bytes=0x…)'))
				return
			}
			payload := sink.get(digest) or {
				if have {
					sb += ' [o h::bytes=0x${mh.hex()}]'
				}
				continue
			}
			if !have {
				sb += ' [o h::bytes=0x${mh.hex()} [bytes::bytes 0x${payload.hex()}]]'
			}
		}
	}
	sx_reply_locked(mut srv, c.id, stream, sb + ']')
}

// sx_vis_log_locked answers `log` at class `cls`: the per-epoch history by
// reference at the class (ref@class) — a document advance names the
// document's class address and its class root, an alias advance its
// target's class address. An epoch whose document has no class view now
// (erased, deleted, unreadable) answers present=false with no address: the
// true hash never appears below the class. Named-ref advances carry no root
// below the top (a ref's root is a true object).
fn sx_vis_log_locked(mut srv StoreXspServer, mut c SxConn, stream i64, local cx.Node, mut guard MemStore, cls string) {
	vc := vis_class_of(&guard.vis, cls) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(vis_err_class, 'E_STORE_VIS_CLASS_UNKNOWN: class `${cls}`'))
		return
	}
	mut sb := '[log-result'
	for i, a in store_adv_all(guard) {
		if a.plane == 'aliases' && a.name.starts_with(vis_journal_alias_prefix) {
			continue // the journal is top-class only (VIS801 (a))
		}
		mut attrs := 'epoch=${i} plane=${a.plane} kind=${a.kind} pos=${a.pos}'
		match a.plane {
			'docs' {
				if ca := vis_log_address(mut guard, local, &vc, a.hash) {
					attrs += ' key="${ca}"'
					if root := vis_class_root(mut guard, local, cls, ca) {
						attrs += ' root="${root.hex()}"'
					} else if vis_miss_reply(mut srv, mut c, stream, mut guard) {
						return
					}
				} else {
					attrs += ' present=false'
				}
			}
			'aliases' {
				attrs += ' key="${sw_msg_esc(a.name)}"'
				if a.hash != '' {
					if ca := vis_log_address(mut guard, local, &vc, a.hash) {
						attrs += ' target="${ca}"'
					} else {
						attrs += ' present=false'
					}
				}
			}
			else {
				attrs += ' key="${sw_msg_esc(a.name)}"'
			}
		}
		sb += ' [advance ${attrs}]' // `ref` is reserved in CX text (E207)
	}
	sx_reply_locked(mut srv, c.id, stream, sb + ']')
}

// vis_log_address answers the class address of the stored document `h`
// when it has a class view now; none for an erased, absent or unreadable one.
fn vis_log_address(mut ms MemStore, local cx.Node, cls &VisClass, h string) ?string {
	if h in ms.erased || !store_doc_present(ms, h) {
		return none
	}
	if store_root_is_blob(ms, h) {
		return h
	}
	a := vis_class_address(ms, cls, h, 0)
	if a == h {
		// unchanged at the class: still answer only what the class serves
		_ := vis_class_node(ms, local, cls.name, h) or { return none }
	}
	return a
}
