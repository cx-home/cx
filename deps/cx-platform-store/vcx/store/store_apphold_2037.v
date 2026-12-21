@[has_globals]
module store

import arrow
import code { render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

// cx-private#2037 P27X step 1 READ (CX_COLD_STATS): the appender's three takes
// of the store lock, step by step, in ns from the take (ms.lock_t0) to its
// release — every step of a take is named, so a take's steps sum to its hold.
//   take 1 = jrn_first_touch_warm's take (the memo, the head alias, the packs' guesses)
//   take 2 = jrn_append_as's speculation take (the stream's load, jrn_spec_head)
//   take 3 = jrn_append_as's hold (store_flush_hold .. store_flush_release_gc)
__global (
	g_ap_ns      [32]u64
	g_ap_hold_ns [4]u64
	g_ap_takes   [4]u64
	// the put-doc's own steps inside the hold (payload and entry together)
	g_ap_put_ns  [8]u64
	g_ap_put_n   u64
	g_ap_put_dup u64 // puts whose document the store holds already
	g_ap_put_t   u64 // the put's last mark, handed from the put-doc branch to the graph put and back
	// P27X step 2: what an append's put made under the store lock in a stepped
	// hold — object graph builds, table-columns renders (tests, the READ)
	g_ap_ul_graphs u64
	g_ap_ul_tc     u64
	// the sub-steps of the speculation take's load and the hold's
	// declared-writer check (ap_sub; ap_sub_names)
	g_ap_sub_ns [8]u64
	// P27X step 3: cold-stack walks made under the store lock inside the
	// speculation take's load (1) and the hold's declared-writer check (2):
	// g_ap_walk_in names the step its holder is in (set and cleared under the
	// lock; tests are one thread)
	g_ap_walk_in    int
	g_ap_step_walks [4]u64
	// CX_2037_APPHOLD: 0 = read the env, 1 on, 2 off (tests set it)
	g_2037_apphold int
	// P27X step 4: a named stream's state built (the head parsed, StreamState,
	// the handle's named / head_seen entries) with the store lock held by the
	// loading thread; loads whose state was built after the speculation take
	// let the lock go and found a state the handle loaded meanwhile (re-check);
	// heads the hold's refresh moved past a state built from the take's answer
	g_ap_ul_states   u64
	g_ap_load_recheck u64
	g_ap_load_moved   u64
	// tests: run between a first touch's answer and its build (step 4's gap; a
	// switch-off append runs it before its speculation take)
	g_ap_gap ApGapHook
)

// ApGapHook — a test's work for the append to stream `stream` at step 4's gap
struct ApGapHook {
	stream string
	f      fn () = unsafe { nil }
}

// ap_gap_fire — the test's gap work for `stream`, once
fn ap_gap_fire(stream string) {
	if g_ap_gap.stream == '' || g_ap_gap.stream != stream || isnil(g_ap_gap.f) {
		return
	}
	f := g_ap_gap.f
	g_ap_gap = ApGapHook{}
	f()
}

// apphold_on — CX_2037_APPHOLD (on unless =0: the landing default): an append's puts take their object graph and
// their table-columns answer from the speculation, made before the take
fn apphold_on() bool {
	if g_2037_apphold == 0 {
		g_2037_apphold = if os.getenv('CX_2037_APPHOLD') != '0' { 1 } else { 2 }
	}
	return g_2037_apphold == 1
}

const ap_put_names = ['put-checks', 'put-has-root', 'put-graph-build', 'put-root+feed+follow',
	'put-record+append']

const ap_sub_names = ['load-head-alias', 'load-doc-text', 'load-keep-meta', 'load-state',
	'decl-lineage-head', 'decl-alias', 'decl-rest']

// ap_sub — the time since `t` to sub-step `k` when a take of the appender is
// stepped (k < 0: only the now); the now, or 0 when not stepped
@[inline]
fn ap_sub(ms &MemStore, k int, t u64) u64 {
	if ms.ap_take == 0 {
		return 0
	}
	n := time.sys_mono_now()
	if k >= 0 && t > 0 {
		stdatomic.add_u64(&g_ap_sub_ns[k], int(n - t))
	}
	return n
}

// ap_put — the time since `t` to put step `k` when the hold is stepped; the now
@[inline]
fn ap_put(ms &MemStore, k int, t u64) u64 {
	if ms.ap_take != 3 {
		return 0
	}
	n := time.sys_mono_now()
	if t > 0 {
		stdatomic.add_u64(&g_ap_put_ns[k], int(n - t))
	}
	return n
}

const ap_step_names = ['ft-pre', 'ft-cold-memo-put', 'ft-cold-pre-keep', 'ft-alias+root+sink',
	'ft-held-guesses', 'ft-exit', 'sp-pre', 'sp-load', 'sp-refresh-head', 'sp-keys', 'sp-lin-register',
	'sp-exit', 'h-pre', 'h-load', 'h-lin-memo-puts', 'h-cold-pre-keep', 'h-declared-writer',
	'h-refresh-head', 'h-head+checks', 'h-payload-put', 'h-entry-build', 'h-entry-put',
	'h-entry-alias', 'h-head-alias', 'h-tail-to-exit']

// the first and the last step (its exit) of each take
const ap_take_first = [0, 0, 6, 12]
const ap_take_exit = [0, 5, 11, 24]

// ap_begin — the outermost take `take` of the store lock is stepped from here
// (the caller holds the lock it just took)
@[inline]
fn ap_begin(mut ms MemStore, take int) {
	if !g_wl_stat || ms.lock_depth != 1 {
		return
	}
	ms.ap_take = take
	ms.ap_t = ms.lock_t0
}

// ap_mark — the time since the take's last mark is step `k`'s
@[inline]
fn ap_mark(mut ms MemStore, k int) {
	if ms.ap_take == 0 {
		return
	}
	n := time.sys_mono_now()
	stdatomic.add_u64(&g_ap_ns[k], int(n - ms.ap_t))
	ms.ap_t = n
}

// ap_exit — at the take's release (store_lock_exit, the lock still held)
@[inline]
fn ap_exit(mut ms MemStore, t_rel u64) {
	k := ms.ap_take
	if k <= 0 || k > 3 {
		return
	}
	stdatomic.add_u64(&g_ap_ns[ap_take_exit[k]], int(t_rel - ms.ap_t))
	stdatomic.add_u64(&g_ap_hold_ns[k], int(t_rel - ms.lock_t0))
	stdatomic.add_u64(&g_ap_takes[k], 1)
	ms.ap_take = 0
}

// ApTake — one take's read: takes, hold and the sum of its steps (ns)
struct ApTake {
	takes   u64
	hold_ns u64
	sum_ns  u64
}

fn ap_take_read(k int) ApTake {
	mut s := u64(0)
	for i in ap_take_first[k] .. ap_take_exit[k] + 1 {
		s += stdatomic.load_u64(&g_ap_ns[i])
	}
	return ApTake{
		takes:   stdatomic.load_u64(&g_ap_takes[k])
		hold_ns: stdatomic.load_u64(&g_ap_hold_ns[k])
		sum_ns:  s
	}
}

fn ap_step_ns(i int) u64 {
	return stdatomic.load_u64(&g_ap_ns[i])
}

// store_ap_steps_line — the CX_COLD_STATS line: us an append of each take's
// hold, the sum of its steps, and each step
fn store_ap_steps_line(appends u64) string {
	a := if appends > 0 { f64(appends) } else { 1.0 }
	mut out := 'ap-steps appends=${appends}'
	for k, n in ['ft', 'sp', 'h'] {
		t := ap_take_read(k + 1)
		out += ' ${n}-takes-per-append=${f64(t.takes) / a:.3f} ${n}-hold-us=${f64(t.hold_ns) / 1000.0 / a:.2f} ${n}-steps-us=${f64(t.sum_ns) / 1000.0 / a:.2f}'
	}
	for i, n in ap_step_names {
		out += ' ${n}=${f64(ap_step_ns(i)) / 1000.0 / a:.2f}'
	}
	out += ' puts=${stdatomic.load_u64(&g_ap_put_n)} puts-dup=${stdatomic.load_u64(&g_ap_put_dup)}'
	mut ps := u64(0)
	for i, n in ap_put_names {
		v := stdatomic.load_u64(&g_ap_put_ns[i])
		ps += v
		out += ' ${n}=${f64(v) / 1000.0 / a:.2f}'
	}
	// the two puts' steps (payload, entry) less the put-doc branch's: the call
	// down to the branch (args, guard, caps, dispatch)
	pp := ap_step_ns(19) + ap_step_ns(21)
	for i, n in ap_sub_names {
		out += ' ${n}=${f64(stdatomic.load_u64(&g_ap_sub_ns[i])) / 1000.0 / a:.2f}'
	}
	out += ' load-walks-under-lock=${ap_step_walks(1)} decl-walks-under-lock=${ap_step_walks(2)}'
	out += ' load-states-under-lock=${stdatomic.load_u64(&g_ap_ul_states)} load-rechecks=${stdatomic.load_u64(&g_ap_load_recheck)} load-moved=${stdatomic.load_u64(&g_ap_load_moved)}'
	out += ' graphs-under-lock=${stdatomic.load_u64(&g_ap_ul_graphs)} tc-renders-under-lock=${stdatomic.load_u64(&g_ap_ul_tc)} apphold=${if apphold_on() { 1 } else { 0 }}'
	out += pa_steps_part()
	out += ' put-to-branch=${(f64(pp) - f64(ps)) / 1000.0 / a:.2f}'
	return out + ' (us an append)'
}

// ap_walk_count — a cold walk under the lock, by the appender's step it is in
@[inline]
fn ap_walk_count() {
	k := g_ap_walk_in
	if k > 0 && k < 4 {
		stdatomic.add_u64(&g_ap_step_walks[k], 1)
	}
}

fn ap_step_walks(k int) u64 {
	return stdatomic.load_u64(&g_ap_step_walks[k])
}

// ap_reset — tests
fn ap_reset() {
	pa_reset()
	for i in 0 .. 32 {
		stdatomic.store_u64(&g_ap_ns[i], 0)
	}
	for i in 0 .. 8 {
		stdatomic.store_u64(&g_ap_put_ns[i], 0)
		stdatomic.store_u64(&g_ap_sub_ns[i], 0)
	}
	stdatomic.store_u64(&g_ap_put_n, 0)
	stdatomic.store_u64(&g_ap_ul_graphs, 0)
	for k in 0 .. 4 {
		stdatomic.store_u64(&g_ap_step_walks[k], 0)
	}
	stdatomic.store_u64(&g_ap_ul_tc, 0)
	stdatomic.store_u64(&g_ap_ul_states, 0)
	stdatomic.store_u64(&g_ap_load_recheck, 0)
	stdatomic.store_u64(&g_ap_load_moved, 0)
	stdatomic.store_u64(&g_ap_put_dup, 0)
	for k in 0 .. 4 {
		stdatomic.store_u64(&g_ap_hold_ns[k], 0)
		stdatomic.store_u64(&g_ap_takes[k], 0)
	}
}

// PutPre — what an append's speculation made of a prepared document before the
// store lock (CX_2037_APPHOLD): its object graph, built as put-docs' workers
// build one (DocGraph; the hold absorbs it — the sink is then the one the
// document's own puts would have left, ObjectSink.absorb), and the
// table-columns check's answer (`tc_none`: the document carries no table
// columns, so store_tc_put renders nothing under the lock). Both are pure
// functions of the document and of the store's open-time kind.
@[heap]
struct PutPre {
mut:
	graph   DocGraph
	tc_none bool
	// P26X (CX_2037_PREANS): the refs cold stack's doc_has of the document,
	// read by the speculation off the lock; taken by the hold's has-root only
	// while its stack is still the store's (ColdKnown)
	cold ColdKnown
}

// ap_prep_pre — `p` with its PutPre made (off the store lock) when the store
// keeps an object graph of a parsed document; `p` as it is otherwise
fn ap_prep_pre(ms &MemStore, p PutPrep, v cx.Node, k ColdKnown) PutPrep {
	if !p.ok || !isnil(p.pre) {
		return p
	}
	if !apphold_on() || !p.parsed || !store_objgraph_active(ms) || ms.model == 'document' {
		// P26X (CX_2037_PREANS): the read-ahead answer alone (no graph, no
		// columns answer: the hold builds and checks them as store_tc_put does)
		if k.st == unsafe { nil } {
			return p
		}
		return PutPrep{
			...p
			pre: &PutPre{
				cold: k
			}
		}
	}
	mut pre := &PutPre{
		cold: k
	}
	pre.graph.built = true
	pre.graph.root = cxstore.store_document(mut pre.graph.sink, p.doc(), cxstore.default_fanout)
	if !store_tc_keeps(ms) || !store_tc_may_hold_cols(v) {
		// P31X S1: a document with no shaped record list answers no columns
		// whatever its text (arrow.table_doc_columns reads the text only for
		// a list it masked) — no second render of a text the prep holds
		pre.tc_none = true
	} else {
		// store_tc_put's own check, made here: the same text, the same columns
		text := if store_tc_holds_text(ms) { render_canonical(v) } else { p.canonical }
		pre.tc_none = arrow.table_doc_columns(v, text, store_tc_render, store_tc_parse).len == 0
	}
	return PutPrep{
		...p
		pre: pre
	}
}

// store_tc_put_p — store_tc_put of a put whose prep may carry its PutPre: the
// graph absorbed, and no columns check under the lock when the speculation
// answered it (CX_2037_APPHOLD)
fn store_tc_put_p(mut ms MemStore, hash string, canonical string, v cx.Node, prep PutPrep) !bool {
	pre := prep.pre
	if isnil(pre) {
		return store_tc_put(mut ms, hash, canonical, v, prep.parsed, prep.doc())
	}
	g := if pre.graph.built { &pre.graph } else { unsafe { &DocGraph(nil) } }
	if !store_put_canonical_doc_g(mut ms, hash, canonical, prep.parsed, prep.elems, prep.full,
		pre.cold, g, false)! {
		return false
	}
	if pre.tc_none || !store_tc_keeps(ms) {
		return true
	}
	return store_tc_put_cols(mut ms, hash, canonical, v)
}

// JrnLoadAns — the reads of a named stream's load made in the speculation take
// (P27X step 4, CX_2037_APPHOLD): the head alias's doc, the doc's text when the
// first touch did not decode it (pre), and the stream's kind. Nothing is parsed
// and nothing of the handle is written under the take: jrn_load_build makes the
// state from these with the lock let go.
struct JrnLoadAns {
mut:
	found       bool // a head the store holds, read whole
	fault       ?cx.Node
	alias       string
	dhash       string
	pre_hit     bool // the head alias still names the doc the first touch decoded
	text        string
	keep_newest bool
}

// jrn_load_reads — the load's reads, by the caller that holds the store lock
// (jrn_load_named_pre's own, in its order and with its sub-steps)
fn jrn_load_reads(mut j Journal, msh &MemStore, name string, pre JrnPreHead) JrnLoadAns {
	alias := jrn_head_alias_s(j.tenant, name)
	mut lt := ap_sub(msh, -1, 0)
	dhash, ok, af := jrn_store_get_alias_err(j.store_id, alias)
	lt = ap_sub(msh, 0, lt)
	mut a := JrnLoadAns{
		alias: alias
		dhash: dhash
	}
	if f := af {
		a.fault = f
		return a
	}
	if !ok {
		return a
	}
	a.pre_hit = pre.ok && pre.dhash == dhash
	if !a.pre_hit {
		text, tok, tf := jrn_store_get_doc_text_err(j.store_id, dhash)
		lt = ap_sub(msh, 1, lt)
		if f := tf {
			a.fault = f
			return a
		}
		if !tok {
			return a
		}
		a.text = text
	} else {
		lt = ap_sub(msh, 1, lt)
	}
	kd, kfound, _ := jrn_get_meta_doc_err(j.store_id, jrn_keep_alias(j.tenant, name))
	a.keep_newest = kfound && kd.attr('kind') == jrn_keep_newest_kind
	ap_sub(msh, 2, lt)
	a.found = true
	return a
}

// jrn_spec_head_ans — jrn_spec_head for a stream whose load the take just read
// (the caller holds the store lock): no head refresh (the head alias was read
// in this take; the hold refreshes it again), the head from the first touch's
// decode when it still stands, else left for jrn_load_build (`cur_seq` -1).
// The lineage stack is registered for the read off the lock as jrn_spec_head
// registers it; with the entry's key not yet known it is registered whenever
// the store has one (a stream the store holds in memory answers from adv_pos
// first, so a stack head read for it is never used).
fn jrn_spec_head_ans(mut j Journal, mut ms MemStore, stream string, a JrnLoadAns, pre JrnPreHead) JrnSpecHead {
	ap_mark(mut ms, 8)
	mut cur_seq := -1
	mut cur_hash := ''
	mut ekey := ''
	hkey := store_feed_stream_key('aliases', jrn_head_alias_s(j.tenant, stream))
	if a.pre_hit {
		cur_seq = pre.seq
		cur_hash = pre.hash
		ekey = store_feed_stream_key('aliases', jrn_entry_alias_s(j.tenant, stream, cur_seq + 1))
	}
	ap_mark(mut ms, 9)
	lst := ms.lin_cold
	mut lin_read := false
	if lst != unsafe { nil } && ms.op_lock != unsafe { nil }
		&& (ekey == '' || ekey !in ms.adv_pos || hkey !in ms.adv_pos) {
		lin_read = cold_free_read_enter()
	}
	ap_mark(mut ms, 10)
	return JrnSpecHead{
		cur_seq:  cur_seq
		cur_hash: cur_hash
		ekey:     ekey
		hkey:     hkey
		lst:      lst
		lin_read: lin_read
	}
}

// jrn_load_build — the load's state made from the take's answer with no lock
// held: the head parsed (unless the first touch decoded it), the StreamState,
// the handle's named / head_seen entries, a keep-newest stream's floor; and
// the speculation's head completed from it. A state the handle loaded
// meanwhile (another reader of the handle) is kept and answers the head
// (g_ap_load_recheck). False: the head did not parse — the caller reloads as
// before.
fn jrn_load_build(mut j Journal, stream string, a JrnLoadAns, pre JrnPreHead, sh JrnSpecHead) (JrnSpecHead, bool) {
	mut shs := pre.seq
	mut shh := pre.hash
	if a.pre_hit {
		stdatomic.add_u64(&g_jrn_pre_heads, 1)
	} else {
		shd := jrn_parse_entry(a.text) or { return sh, false }
		shs = jrn_entry_attr(shd, 'seq').int()
		shh = jrn_entry_attr(shd, 'hash')
	}
	if shs < 1 || shh == '' {
		return sh, false
	}
	if cur := jrn_named_peek(j, stream) {
		stdatomic.add_u64(&g_ap_load_recheck, 1)
		shs = cur.head_seq
		shh = cur.head_hash
	} else {
		mut st := &StreamState{
			head_seq:    shs
			head_hash:   shh
			base_seq:    0
			seam_anchor: jrn_genesis_prev
			ecache:      &JrnEntryCache{}
		}
		st.kind_known = true
		st.keep_newest = a.keep_newest
		jrn_named_put(mut j, stream, st)
		jrn_seen_put(mut j, a.alias, a.dhash + '|' + shh)
		if st.keep_newest {
			jrn_keep_floor(mut j, stream)
		}
	}
	if sh.cur_seq == shs && sh.cur_hash == shh {
		return sh, true
	}
	return JrnSpecHead{
		cur_seq:  shs
		cur_hash: shh
		ekey:     store_feed_stream_key('aliases', jrn_entry_alias_s(j.tenant, stream, shs + 1))
		hkey:     sh.hkey
		lst:      sh.lst
		lin_read: sh.lin_read
	}, true
}

// jrn_named_has — whether the handle holds the stream's state
fn jrn_named_has(j &Journal, stream string) bool {
	if _ := jrn_named_peek(j, stream) {
		return true
	}
	return false
}
