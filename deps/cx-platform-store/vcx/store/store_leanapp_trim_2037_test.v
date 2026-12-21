module store

// cx-private#2037 P22X W1, the guard of the record arena's trim (design-private2037v 04:37):
// a checkpoint's drop of kept records trims the active log's arena — the records it still
// keeps MOVE to a fresh arena and the old one is freed. Five rounds, the collector forced
// between: each round appends enough for the arena to pass its trim bound, reads every
// stream's head, checkpoints WITHOUT a seal (the log keeps its newest records, moved),
// reads the heads again, appends on the moved records, and reads them after a reopen.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn ltr_append(j cx.Node, stream string, i int) {
	ev := (cx.parse('[put i="${i}" who="agg"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
}

fn ltr_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn ltr_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn ltr_heads(j cx.Node, n int) []string {
	mut out := []string{}
	for k in 0 .. n {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		out << render_canonical(h)
	}
	return out
}

fn test_the_kept_records_read_the_same_across_an_arena_trim_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	// cx-private#2037 L2 (landing defaults): the trims are counted at this
	// test's own checkpoints; CX_2037_W1LEAN (on by default since L2) lowers
	// the floor to a quarter, so the appends' own checkpoints trim first and
	// leave these nothing to trim (the heads still read the same each round)
	// — pinned off
	w1 := w1lean_set(false)
	defer {
		w1lean_set(w1)
	}
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_t_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		cxstore.rec_arena_set(0)
	}
	cxstore.rec_arena_set(1)
	n := 40
	mut j := ltr_open(root)
	mut trims := 0
	for round in 0 .. 5 {
		mut ms := ltr_store(j)
		ms.obj_pack.set_active_seal(1 << 20)
		for r in 0 .. 8 {
			for k in 0 .. n {
				ltr_append(j, 'agg-${k}', round * 100000 + r * n + k)
			}
		}
		want := ltr_heads(j, n)
		before := cxstore.rec_arena_bytes()
		store_lock_enter(mut ms)
		store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
		store_lock_exit(mut ms)
		after := cxstore.rec_arena_bytes()
		if after < before {
			trims++
		}
		gc_collect()
		gc_collect()
		assert ltr_heads(j, n) == want, 'round ${round}: the heads after the trim differ'
		for k in 0 .. n {
			ltr_append(j, 'agg-${k}', round * 100000 + 50000 + k)
		}
		want2 := ltr_heads(j, n)
		gc_collect()
		assert ltr_heads(j, n) == want2, 'round ${round}: the heads appended after the trim differ'
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
		gc_collect()
		j = ltr_open(root)
		assert ltr_heads(j, n) == want2, 'round ${round}: the heads after the reopen differ'
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	println('P22X trim guard: ${trims} of 5 checkpoints trimmed the arena')
	assert trims >= 3, 'only ${trims} of 5 checkpoints trimmed the arena'
}
