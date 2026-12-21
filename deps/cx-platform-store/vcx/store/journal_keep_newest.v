module store

import code
import cx

// journal_keep_newest.v — a stream that keeps only its newest entry
// (journal.md §3.2, §4.5's one exception; distributed_store.md §5.2 "A group
// stream bounded by its tail"; cx-home/cx-platform-fabric#5, decision 58 (a)).
// The kind is chosen by the append that creates a named stream (`keep:
// "newest"`) and recorded beside it; every later append drops the entry
// before it — its pointer and its entry doc — in the append's own store
// batch, and the stream's retained floor moves to the kept entry, its
// prev-hash the seam (§4.10's fields), so reads answer the kept entry and
// verify checks it alone.

const jrn_keep_newest_kind = 'newest'

fn jrn_keep_alias(tenant string, stream string) string {
	return 'cx-journal/keep/${tenant}/s/${stream}'
}

// jrn_keeps_newest — whether `stream` was created to keep only its newest
// entry. Read from the store once the stream exists (its kind never changes
// after its first append), then from the stream's state.
fn jrn_keeps_newest(mut j Journal, stream string) bool {
	if jrn_is_default(stream) {
		return false
	}
	mut st := jrn_named_state(mut j, stream)
	if st.kind_known {
		return st.keep_newest
	}
	// under the store's op-lock (cx-private#2037: another stream's append on
	// this handle may be staging; the guarded funnel's try-lock answered
	// nothing then, and a stream's kind was read as the plain one for good)
	d, found, _ := jrn_get_meta_doc_locked(j.store_id, jrn_keep_alias(j.tenant, stream))
	if found && d.attr('kind') == jrn_keep_newest_kind {
		st.keep_newest = true
		st.kind_known = true
		return true
	}
	if st.head_seq > 0 {
		st.kind_known = true
	}
	return false
}

// jrn_keep_drop runs inside an append's store batch on a stream that keeps
// only its newest entry, after the entry at `seq` is written and the head
// advanced: the first append records the kind; a later one drops the entry at
// seq-1 (its pointer, then its entry doc) and moves the stream's retained
// floor to seq-1 with `prev_hash` (the dropped entry's hash) as the seam.
fn jrn_keep_drop(mut j Journal, stream string, seq int, prev_hash string, first bool) ?cx.Node {
	mut st := jrn_named_state(mut j, stream)
	if first {
		if e := jrn_set_meta_alias(j.store_id, jrn_keep_alias(j.tenant, stream), cx.mk_element(cx.Element{
			name:  'journal-keep'
			attrs: [cx.Attribute{
				name:  'kind'
				value: cx.sv_of(jrn_keep_newest_kind)
			}]
		}))
		{
			return e
		}
		st.keep_newest = true
		st.kind_known = true
		return none
	}
	if seq < 2 {
		return none
	}
	old := jrn_entry_alias_s(j.tenant, stream, seq - 1)
	dh, found, af := jrn_store_get_alias_err(j.store_id, old)
	if f := af {
		return f
	}
	if found {
		h := jrn_store_handle(j.store_id)
		r := store_stdlib_builtin('store-delete-alias', [h, jrn_str(old)]) or { cx.mk_null() }
		if code.is_err_value(r) {
			return r
		}
		// the entry doc is this entry's alone: its canonical bytes carry the
		// stream, seq and prev-hash (§2.2), so no other entry names it
		d := store_stdlib_builtin('store-delete-doc', [h, jrn_str(dh)]) or { cx.mk_null() }
		if code.is_err_value(d) {
			return d
		}
	}
	jrn_ecache_drop(st.ecache, seq - 1)
	st.keep_newest = true
	st.kind_known = true
	if st.base_seq < seq - 1 {
		st.base_seq = seq - 1
		st.seam_anchor = prev_hash
	}
	return none
}

// jrn_keep_floor sets a stream's retained floor from its head when it keeps
// only its newest entry (a reattach, or a head a sibling handle advanced):
// the floor is head-1 and the seam is the kept entry's prev-hash.
fn jrn_keep_floor(mut j Journal, stream string) {
	if !jrn_keeps_newest(mut j, stream) {
		return
	}
	mut st := jrn_named_state(mut j, stream)
	if st.head_seq < 2 || st.base_seq >= st.head_seq - 1 {
		return
	}
	mut msh := store_lookup(j.store_id) or { return }
	store_lock_enter(mut msh)
	text := jrn_store_entry_text(j.store_id, j.tenant, stream, st.head_seq) or {
		store_lock_exit(mut msh)
		return
	}
	store_lock_exit(mut msh)
	e := jrn_parse_entry(text) or { return }
	st.base_seq = st.head_seq - 1
	st.seam_anchor = jrn_entry_attr(e, 'prev-hash')
}

// jrn_keep_refusal — snapshot, retain and compact of a stream that keeps only
// its newest entry refuse (journal.md §3.2: nothing is retained to cover)
fn jrn_keep_refusal(mut j Journal, stream string, verb string) ?cx.Node {
	if jrn_keeps_newest(mut j, stream) {
		return code.mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: ${verb} — stream `${stream}` keeps only its newest entry; there is no history to ${verb} (journal.md §3.2)')
	}
	return none
}

// jrn_ecache_drop forgets a dropped seq's text (a read below the floor never
// reaches the window; this frees the slot's text)
fn jrn_ecache_drop(c &JrnEntryCache, seq int) {
	if c == unsafe { nil } || c.seqs.len != jrn_entry_cache_slots {
		return
	}
	mut m := &JrnEntryCache(unsafe { nil })
	m = c
	i := seq % jrn_entry_cache_slots
	if m.seqs[i] == seq {
		m.seqs[i] = 0
		m.texts[i] = ''
	}
}

// jrn_entry_with_inline — the persisted entry of a stream that keeps only its
// newest entry: the address-only entry (I1 row 11) with its event inside, so
// the entry doc holds the payload and dropping it drops both (journal.md
// §3.2). The chain hash covers the payload address alone, unchanged.
fn jrn_entry_with_inline(entry cx.Node, event cx.Node) cx.Node {
	if !entry.is_element() {
		return entry
	}
	mut e := *entry.element()
	e.items << cx.mk_element(cx.Element{
		name:  'event'
		items: [event]
	})
	return cx.mk_element(e)
}

// grp_ingest_kept lands, in a target group, the newest entry of a stream that
// keeps only its newest entry (distributed_store.md §5.2, §5.4): the entry is
// checked against itself (its hash from its prev-hash, the seam), written with
// its event inside (journal.md §3.2), the stream's kind recorded, and the
// entry the target held before it dropped, in one store batch. An entry the
// target already holds at that seq is checked hash for hash and skipped.
fn grp_ingest_kept(mut jd Journal, stream string, n cx.Node) cx.Node {
	if !n.is_element() || n.element().name != 'entry' {
		return code.mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: move-ingest carries a non-entry')
	}
	e := n.element()
	seq := jrn_entry_attr(e, 'seq').int()
	mut bare := cx.Element{
		name:  e.name
		attrs: e.attrs.clone()
	}
	mut event := ?cx.Node(none)
	for it in e.items {
		if it.is_element() && it.element().name == 'event' {
			for p in it.element().items {
				if p.is_element() {
					event = p
				}
			}
			continue
		}
		bare.items << it
	}
	text := code.render_canonical(cx.mk_element(bare))
	hash := jrn_entry_attr(e, 'hash')
	prev := jrn_entry_attr(e, 'prev-hash')
	jrn_refresh_head(mut jd, stream)
	mut dst_head := 0
	mut dst_hash := ''
	if st := jrn_named_get(jd, stream) {
		dst_head = st.head_seq
		dst_hash = st.head_hash
	}
	if dst_head == seq && dst_hash != hash {
		return code.mk_err(sync_err_divergent, 'E_SYNC_STREAM_DIVERGENT: `${stream}` exists here with a different entry at seq ${seq}')
	}
	if dst_head >= seq {
		return jrn_ingest_report(stream, 1, 0, 1, dst_head, dst_hash, 0)
	}
	v := jrn_walk_verify_texts([text], seq - 1, hash, jd.hash_algo, seq, seq, prev)
	if jrn_entry_attr_of(v) != 'true' {
		reason := if v.is_element() { v.element().attr('reason') } else { '' }
		return code.mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: `${stream}` fails verification at seq ${seq} (${reason})')
	}
	mut msh := store_lookup(jd.store_id) or {
		return code.mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: destination store handle gone')
	}
	store_flush_hold(mut msh)
	stored := if ev := event { jrn_entry_with_inline(cx.mk_element(bare), ev) } else { cx.mk_element(bare) }
	dh := jrn_store_put_doc(jd.store_id, stored) or {
		store_flush_release(mut msh) or {}
		return code.mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry doc write failed at seq ${seq}')
	}
	if werr := jrn_store_set_alias(jd.store_id, jrn_entry_alias_s(jd.tenant, stream, seq), dh) {
		store_flush_release(mut msh) or {}
		return jrn_err_caused(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry pointer write failed at seq ${seq}',
			werr)
	}
	if werr := jrn_set_meta_alias(jd.store_id, jrn_head_alias_s(jd.tenant, stream), jrn_head_doc(seq,
		hash))
	{
		store_flush_release(mut msh) or {}
		return jrn_err_caused(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head advance failed', werr)
	}
	if dst_head == 0 {
		if werr := jrn_index_stream(jd.store_id, jd.tenant, stream) {
			store_flush_release(mut msh) or {}
			return jrn_err_caused(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: stream index write failed',
				werr)
		}
	}
	// the kind, and the entry the target held before this one, dropped
	if r := jrn_keep_drop(mut jd, stream, 1, jrn_genesis_prev, true) {
		store_flush_release(mut msh) or {}
		return r
	}
	if dst_head > 0 {
		old := jrn_entry_alias_s(jd.tenant, stream, dst_head)
		if odh := jrn_store_get_alias(jd.store_id, old) {
			h := jrn_store_handle(jd.store_id)
			store_stdlib_builtin('store-delete-alias', [h, jrn_str(old)]) or { cx.mk_null() }
			store_stdlib_builtin('store-delete-doc', [h, jrn_str(odh)]) or { cx.mk_null() }
		}
	}
	store_flush_release(mut msh) or {
		return code.mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: durable flush failed: ${err.msg()}')
	}
	mut st := jrn_named_state(mut jd, stream)
	st.head_seq = seq
	st.head_hash = hash
	if st.base_seq < seq - 1 {
		st.base_seq = seq - 1
		st.seam_anchor = prev
	}
	return jrn_ingest_report(stream, 1, 1, 0, seq, hash, 0)
}
