module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import strings

// store_w1lean_2037_test.v — cx-private#2037 LEVERS P13X (CX_2037_W1LEAN, pp2037-p13xa):
// W1 1 writer's footprint. One writer appending 1 KB events at durability full to one
// stream of a fresh journal keeps, between two refs checkpoints, every record since
// the last one in the store's hot tier (docs, aliases and their manifests' maps, the
// object roots, the lineage acts staged for the checkpoint): on box-2 the collector's
// marked set climbed to 5-6 MB before each checkpoint and fell back to ~1 MB after it
// (VGC_GCTRACE=1, STREAMS/state/measure/p13xa/r1), and the hot tier at the first
// freeze held 4,098 records, ~1.3 MB of keys and texts before the maps' slots.
// With the switch on, a small store checkpoints every cxpack_checkpoint_floor_lean
// records, so the hot tier never holds more than about a quarter of that; a large
// store's floor is its own rule's, unchanged.

const wl_appends = 1400 // past one default floor: 1,400 appends write ~5,600 refs records
const wl_hot_records_cap = cxpack_checkpoint_floor_lean + 64 // a batch past the floor at most
const wl_hot_bytes_cap = 512 * 1024

fn wl_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t2037')]) or { panic('open') }
}

fn wl_append(j cx.Node, i int, pad string) {
	ev := (cx.parse('[put k="${i}" v="${pad}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('w1')),
		cx.mk_entry('authority', cx.mk_string('bench')),
		cx.mk_entry('stream', cx.mk_string('w1')),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn wl_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn wl_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

// wl_hot — the hot tier's records (the manifest delta since the last checkpoint) and
// the bytes of the keys and texts its maps and lists hold, read under the op-lock
fn wl_hot(mut ms MemStore) (int, i64) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	mut b := i64(0)
	for s in ms.doc_order {
		b += s.len
	}
	for k, v in ms.aliases {
		b += k.len + v.len
	}
	for s in ms.alias_order {
		b += s.len
	}
	for k, v in ms.obj_roots {
		b += k.len + v.len
	}
	for a in ms.advances {
		b += a.plane.len + a.kind.len + a.name.len + a.hash.len + a.root.len + 8
	}
	for k, _ in ms.adv_pos {
		b += k.len + 8
	}
	for k, _ in ms.doc_manifested {
		b += k.len + 1
	}
	for k, v in ms.alias_manifested {
		b += k.len + v.len
	}
	return ms.refs_delta, b
}

fn test_the_lean_floor_is_a_quarter_on_a_small_store_and_the_rule_on_a_large_one() {
	old := w1lean_set(false)
	defer {
		w1lean_set(old)
	}
	mut ms := &MemStore{}
	assert store_refs_floor(ms) == cxpack_checkpoint_floor, 'off: today'
	w1lean_set(true)
	assert store_refs_floor(ms) == cxpack_checkpoint_floor_lean, 'on: an empty store checkpoints every ${store_refs_floor(ms)} records'
	ms.refs_floor = 12
	assert store_refs_floor(ms) == 12, 'a floor a test sets stands'
	assert cxpack_floor_for_lean(0) == cxpack_checkpoint_floor_lean
	assert cxpack_floor_for_lean(100_000) == cxpack_checkpoint_floor_lean
	assert cxpack_floor_for_lean(1_000_000) == cxpack_floor_for(1_000_000), 'a large store keeps its own rule'
	assert cxpack_floor_for_lean(500_000_000) == cxpack_checkpoint_floor_max
}

fn test_one_writer_hot_tier_stays_under_the_lean_floor_2037() {
	caps_set_all()
	old := w1lean_set(true)
	defer {
		w1lean_set(old)
	}
	root := os.join_path(os.temp_dir(), 'cx_w1lean_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	pad := strings.repeat(`x`, 1000)
	j := wl_open(root)
	mut ms := wl_store(j)
	mut max_rec := 0
	mut max_bytes := i64(0)
	mut at_max := 0
	for i in 1 .. wl_appends + 1 {
		wl_append(j, i, pad)
		r, b := wl_hot(mut ms)
		if r > max_rec {
			max_rec = r
			at_max = i
		}
		if b > max_bytes {
			max_bytes = b
		}
	}
	$if vgc ? {
		gc_collect()
		eprintln('store_w1lean_2037_test: ${wl_appends} appends, hot tier at most ${max_rec} records (append ${at_max}) and ${max_bytes} B; live after a collection ${gc_heap_usage().total_bytes} B; ${s2_store_fields(ms)}')
	}
	wl_close(j)
	// the journal reads back whole after the reopen
	j2 := wl_open(root)
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('w1')]) or { panic('head') }
	assert h.is_element(), 'head of w1: ${render_canonical(h)}'
	assert jrn_entry_attr(h.element(), 'seq') == '${wl_appends}', 'head of w1 after ${wl_appends} appends and a reopen: ${render_canonical(h)}'
	wl_close(j2)
	assert max_rec <= wl_hot_records_cap, 'the hot tier held ${max_rec} records (append ${at_max}); cap ${wl_hot_records_cap}'
	assert max_bytes <= wl_hot_bytes_cap, 'the hot tier held ${max_bytes} B of keys and texts; cap ${wl_hot_bytes_cap}'
}
