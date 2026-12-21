@[has_globals]
module store

import code { is_err_value, mk_err, render_canonical }
import cx
import sync
import time

// store_group_move.v — the ownership move of an aggregate between groups
// (distributed_store.md §5.4; cx-private#784 S3; cx-platform-store#18
// window 10 slice 2): the target group ingests the aggregate byte-identically
// (the entries in-band, landed by every target voter in log order), the
// source group freezes it in its own log (later appends refuse CXER5066,
// deterministically), the target ingests the tail to the frozen head, the
// placement journal flips the aggregate to the target, and the target thaws
// a freeze an earlier move away left on it there (a move back).

const sx_err_frozen = 'cx-err:CXER5066' // E_XSP_STORE_FROZEN

// voter-local (grp_local_alias_prefix): a frozen aggregate's target, and a
// group's own head of an aggregate a move's ingest wrote ahead of its apply
const grp_frozen_alias = grp_local_alias_prefix + 'frozen/'
const grp_lag_alias = grp_local_alias_prefix + 'lag/'

// grp_ingest_entries lands `entries` (hydrated [entry …] of one stream, seq
// ascending and contiguous) in journal `h` byte for byte: what the journal
// already holds is checked hash for hash and skipped, the rest verified as
// a chain continuing its head and written as the replica ingest writes it
// (journal_ingest.v). An entry text differing from the destination's
// refuses CXER5050; a chain that does not verify CXER5051.
fn grp_ingest_entries(h cx.Node, stream string, entries []cx.Node, keep bool) cx.Node {
	mut jd, derr, dok := jrn_get_open(h)
	if !dok {
		return derr
	}
	if entries.len == 0 {
		return jrn_empty()
	}
	if keep {
		return grp_ingest_kept(mut jd, stream, entries[entries.len - 1])
	}
	mut texts := []string{}
	mut payloads := map[string]cx.Node{}
	mut first := 0
	for i, n in entries {
		if !n.is_element() || n.element().name != 'entry' {
			return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: move-ingest carries a non-entry')
		}
		e := n.element()
		seq := jrn_entry_attr(e, 'seq').int()
		if i == 0 {
			first = seq
		} else if seq != first + i {
			return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: move-ingest skips from seq ${first + i - 1} to ${seq}')
		}
		mut bare := cx.Element{
			name:  e.name
			attrs: e.attrs.clone()
		}
		for it in e.items {
			if it.is_element() && it.element().name == 'event' {
				for p in it.element().items {
					if p.is_element() {
						payloads[jrn_entry_attr(e, 'payload')] = p
					}
				}
				continue
			}
			bare.items << it
		}
		texts << render_canonical(cx.mk_element(bare))
	}
	last := first + texts.len - 1
	last_e := jrn_parse_entry(texts[texts.len - 1]) or {
		return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: entry at seq ${last} unparsable')
	}
	last_hash := jrn_entry_attr(last_e, 'hash')
	jrn_refresh_head(mut jd, stream)
	mut dst_head := 0
	mut dst_hash := ''
	if st := jrn_named_get(jd, stream) {
		dst_head = st.head_seq
		dst_hash = st.head_hash
	}
	if first > dst_head + 1 {
		return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: `${stream}` ends at seq ${dst_head} here; move-ingest starts at ${first}')
	}
	// what the destination holds: the same entries, hash for hash
	held := if dst_head < last { dst_head } else { last }
	for s in first .. held + 1 {
		dtext := jrn_store_entry_text(jd.store_id, jd.tenant, stream, s) or {
			return mk_err(sync_err_divergent, 'E_SYNC_STREAM_DIVERGENT: `${stream}` entry ${s} unreadable here')
		}
		de := jrn_parse_entry(dtext) or {
			return mk_err(sync_err_divergent, 'E_SYNC_STREAM_DIVERGENT: `${stream}` entry ${s} unparsable here')
		}
		se := jrn_parse_entry(texts[s - first]) or {
			return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: entry at seq ${s} unparsable')
		}
		if jrn_entry_attr(de, 'hash') != jrn_entry_attr(se, 'hash') {
			return mk_err(sync_err_divergent, 'E_SYNC_STREAM_DIVERGENT: `${stream}` exists here with a different chain at seq ${s}')
		}
	}
	if last <= dst_head {
		return jrn_ingest_report(stream, texts.len, 0, texts.len, dst_head, dst_hash, 0)
	}
	start := dst_head + 1
	prev := if dst_head == 0 { jrn_genesis_prev } else { dst_hash }
	v := jrn_walk_verify_texts(texts, first - 1, last_hash, jd.hash_algo, start, last, prev)
	if jrn_entry_attr_of(v) != 'true' {
		reason := if v.is_element() { v.element().attr('reason') } else { '' }
		return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: `${stream}` fails verification from seq ${start} (${reason})')
	}
	mut msh := store_lookup(jd.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: destination store handle gone')
	}
	store_flush_hold(mut msh)
	mut absent := 0
	for s in start .. last + 1 {
		e := jrn_parse_entry(texts[s - first]) or {
			store_flush_release(mut msh) or {}
			return mk_err(sync_err_chain_invalid, 'E_SYNC_CHAIN_INVALID: entry at seq ${s} unparsable')
		}
		paddr := jrn_entry_attr(e, 'payload')
		if paddr != '' && jrn_store_get_doc_text(jd.store_id, paddr) == none {
			if p := payloads[paddr] {
				jrn_store_put_doc(jd.store_id, p) or {
					store_flush_release(mut msh) or {}
					return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: payload doc write failed at seq ${s}')
				}
			} else {
				absent++
			}
		}
		dh := jrn_store_put_doc(jd.store_id, cx.mk_element(e)) or {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry doc write failed at seq ${s}')
		}
		if werr := jrn_store_set_alias(jd.store_id, jrn_entry_alias_s(jd.tenant, stream, s), dh) {
			store_flush_release(mut msh) or {}
			return jrn_err_caused(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry pointer write failed at seq ${s}',
				werr)
		}
	}
	if werr := jrn_set_meta_alias(jd.store_id, jrn_head_alias_s(jd.tenant, stream), jrn_head_doc(last,
		last_hash))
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
	store_flush_release(mut msh) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: durable flush failed: ${err.msg()}')
	}
	mut st := jrn_named_state(mut jd, stream)
	st.head_seq = last
	st.head_hash = last_hash
	return jrn_ingest_report(stream, texts.len, last - dst_head, dst_head - first + 1, last,
		last_hash, absent)
}

// grp_frozen_key — the alias a frozen aggregate's target is kept under
fn grp_frozen_key(group string, stream string) string {
	return '${grp_frozen_alias}${group}/${grp_stream_key(stream).bytes().hex()}'
}

// grp_frozen_refusal — CXER5066 for an append to an aggregate frozen for a
// move to group `to`
fn grp_frozen_refusal(stream string, to string) cx.Node {
	return mk_err(sx_err_frozen, 'E_XSP_STORE_FROZEN: aggregate `${stream}` is frozen for its move to group ${to}; retry once the placement routes it there')
}

// grp_send_lease_budget — how long grp_send_lease looks for the leaseholder
const grp_send_lease_budget = 15 * time.second

// GrpLeasePeers — the sessions a move's requests go through (grp_lease_peer)
struct GrpLeasePeers {
mut:
	peers map[string]&RemoteBackend
}

__global (
	g_grp_lease_peers voidptr
)

const g_grp_lease_lock = &sync.Mutex(sync.new_mutex())

fn grp_lease_reg() &GrpLeasePeers {
	if g_grp_lease_peers == unsafe { nil } {
		r := &GrpLeasePeers{}
		g_grp_lease_peers = voidptr(r)
	}
	return unsafe { &GrpLeasePeers(g_grp_lease_peers) }
}

// grp_lease_identity — the identity `base` sends as: its scheme, mount,
// tenant, did and key
fn grp_lease_identity(base &RemoteBackend) string {
	return '${base.scheme}|${base.dir}|${base.xsp.tenant}|${base.xsp.did}|${base.xsp.seed.hex()}|'
}

// grp_lease_peer — the session to the voter at `url` (xsp://host:port) a
// move sends through as `base`'s identity: one per voter and identity in the
// process, made on the first ask and reused by every step and every move
// (distributed_store.md §5.4 Ownership move) — a session per step left a
// connection, its two threads and its buffers at the target's leaseholder
// for every step until the mover exited (cx-private#784 M2). A session runs
// one exchange at a time and reconnects when its connection is gone
// (xcl_ensure_locked).
fn grp_lease_peer(base &RemoteBackend, url string) &RemoteBackend {
	if base.xsp == unsafe { nil } {
		return jrn_group_peer(base, url)
	}
	key := grp_lease_identity(base) + url
	mut l := unsafe { g_grp_lease_lock }
	l.@lock()
	defer {
		l.unlock()
	}
	mut reg := grp_lease_reg()
	if p := reg.peers[key] {
		return p
	}
	p := jrn_group_peer(base, url)
	reg.peers[key] = p
	return p
}

// grp_lease_peer_count — how many sessions the process holds for `base`'s
// identity (grp_lease_peer)
fn grp_lease_peer_count(base &RemoteBackend) int {
	if base.xsp == unsafe { nil } {
		return 0
	}
	id := grp_lease_identity(base)
	mut l := unsafe { g_grp_lease_lock }
	l.@lock()
	defer {
		l.unlock()
	}
	reg := grp_lease_reg()
	mut n := 0
	for k, _ in reg.peers {
		if k.starts_with(id) {
			n++
		}
	}
	return n
}

// grp_send_lease sends `req` to `group`'s leaseholder over the store wire:
// to `voters` in turn, following a not-leaseholder refusal to the leader it
// names, within grp_send_lease_budget, each voter through the one session
// the process holds to it (grp_lease_peer)
fn grp_send_lease(ms &MemStore, voters []string, verb string, req string) cx.Node {
	return grp_send_lease_within(ms, voters, verb, req, grp_send_lease_budget)
}

// grp_send_lease_within — grp_send_lease within `budget`
fn grp_send_lease_within(ms &MemStore, voters []string, verb string, req string, budget time.Duration) cx.Node {
	mut rb := ms.remote
	if voters.len > 0 {
		rb = grp_lease_peer(ms.remote, voters[0])
	}
	deadline := time.now().add(budget)
	mut k := 0
	for time.now() < deadline {
		r, ok := xcl_exchange(rb, verb, req)
		if ok && is_err_value(r) && render_canonical(r).contains('CXER5060') {
			lead := render_canonical(r).all_after('leader=').all_before('"').all_before(' ').all_before("'")
			if lead != '' && lead != 'none' {
				rb = grp_lease_peer(ms.remote, lead)
			} else if voters.len > 0 {
				k++
				rb = grp_lease_peer(ms.remote, voters[k % voters.len])
			}
			time.sleep(20 * time.millisecond)
			continue
		}
		if !ok {
			k++
			if voters.len > 0 {
				rb = grp_lease_peer(ms.remote, voters[k % voters.len])
			}
			time.sleep(50 * time.millisecond)
			continue
		}
		return r
	}
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no leaseholder took the ${verb}')
}

// apply_move applies a move's step in log order on every voter:
// [move-ingest tenant= stream= from= stamp=? [entry …]… [rid id= seq=]…]
// lands the entries, and with them the source's request ids of the
// aggregate (a retry of an append the source applied answers its entry
// here) and its newest stamp (a read below it is too old here);
// [move-freeze tenant= stream= to=] freezes the aggregate here and answers
// [move-frozen stream= seq= hash= to= stamp=? [rid id= seq=]…] — its head,
// its newest stamp and the request ids of it the window holds — refused
// CXER5064 reason=push while a transaction's intent holds the stream, whose
// resolution would land behind the frozen head;
// [move-thaw tenant= stream=] ends a freeze here: [move-thawed stream= group=]
fn (mut gs GroupServe) apply_move(group string, e GrpEntry, req cx.Element, h cx.Node) string {
	mut j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	store_flush_hold(mut ms)
	stream := req.attr('stream')
	sh := grp_stream_key(stream).bytes().hex()
	mut rids := []string{}
	res := match req.name {
		'move-ingest' {
			mut ents := []cx.Node{}
			for it in req.items {
				if !it.is_element() {
					continue
				}
				el := it.element()
				if el.name == 'entry' {
					ents << it
				} else if el.name == 'rid' && el.attr('id') != '' && !el.attr('id').contains(' ') {
					rids << el.attr('id')
					store_alias_set_local(mut ms, '${grp_rid_alias}${group}/${el.attr('id')}',
						el.attr('seq') + if sh == '' { '' } else { ' ' + sh })
				}
			}
			gs.lag_mark(mut ms, group, req.attr('from'), mut j, stream, ents)
			r := grp_ingest_entries(h, stream, ents, req.attr('keep') == jrn_keep_newest_kind)
			if st := grp_hlc_parse(req.attr('stamp')) {
				grp_hlc_raise(mut ms, '${grp_hlc_alias}${group}/${sh}', st)
				grp_hlc_raise(mut ms, grp_hlc_dropped_alias + group, st)
			}
			r
		}
		'move-thaw' {
			store_alias_delete_local(mut ms, grp_frozen_key(group, stream))
			grp_el('move-thawed', {
				'stream': stream
				'group':  group
			})
		}
		else {
			to := req.attr('to')
			if to == '' || stream == '' {
				mk_err(sx_err_body, 'E_XSP_STORE_BODY: move-freeze needs stream= and to=')
			} else if held := store_alias(ms, '${grp_intent_alias}${group}/${sh}') {
				grp_txn_push_refusal(held, 'a transaction\'s intent holds the stream; it is frozen once the intent is resolved')
			} else {
				store_alias_set_local(mut ms, grp_frozen_key(group, stream), to)
				gs.frozen_answer(ms, group, mut j, stream, to, req.attr('rids-after').int(),
					e.index)
			}
		}
	}
	gs.rid_slot(mut ms, group, e.index, rids.join(' '))
	gs.stamp_slot(mut ms, group, e.index, []string{}, GrpHlc{})
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store flush failed: ${err.msg()}'))
	}
	return render_canonical(res)
}

// frozen_answer — [move-frozen stream= seq= hash= to= stamp=? [rid id= seq=]…]:
// the aggregate's head as this group holds it, its newest stamp here (or,
// with none in the index, the highest the index dropped) and the request
// ids of its entries the window holds past seq `rids_after` (those up to it
// rode the pre-copy), read back from the freeze's own log index `index`
// (grp_rids_tail: the tail, not the whole window — cx-private#2033)
fn (gs &GroupServe) frozen_answer(ms &MemStore, group string, mut j Journal, stream string, to string, rids_after int, index u64) cx.Node {
	sh := grp_stream_key(stream).bytes().hex()
	mut seq, mut hash := 0, ''
	if lag := store_alias(ms, grp_lag_key(group, stream)) {
		seq = lag.all_before(' ').int()
		hash = if lag.contains(' ') { lag.all_after(' ') } else { '' }
	} else {
		jrn_refresh_head(mut j, stream)
		seq, hash = jrn_cached_head(mut j, stream)
	}
	mut attrs := {
		'stream': stream
		'seq':    '${seq}'
		'hash':   hash
		'to':     to
	}
	if st := store_alias(ms, '${grp_hlc_alias}${group}/${sh}') {
		attrs['stamp'] = st
	} else if st := store_alias(ms, grp_hlc_dropped_alias + group) {
		attrs['stamp'] = st
	}
	if jrn_keeps_newest(mut j, stream) {
		// distributed_store.md §5.2: the target keeps only its newest entry too
		attrs['keep'] = jrn_keep_newest_kind
	}
	mut el := grp_el('move-frozen', attrs).element()
	w := u64(if gs.rid_window > 0 { gs.rid_window } else { grp_rid_window_default })
	el.items << grp_rids_tail(ms, group, sh, rids_after, index, w)
	return cx.mk_element(el)
}

// grp_rids_tail — the request ids of the aggregate whose stream key is `sh`
// with a seq above `after` that group `group`'s window of `w` slots holds
// here, read back from the slot of log index `index - 1` and stopping after
// the first slot that holds one of the aggregate's ids at or below `after`,
// as [rid id= seq=] in log order. An aggregate's ids rise with the log: its
// appends take rising seqs in log order, and an ingest's ids are at or below
// the ingested head that the later appends follow, so no older slot holds one
// above `after`. A freeze reads the ids appended since the pre-copy's last
// window, a few slots back, instead of all `w` slots inside its apply, where
// every writer of the group waits behind it (cx-private#2033: 196 ms over
// 131,072 slots alone on box-2, freeze-ms=977 in box-2's 300 k row, a 1,400 ms
// stall in box-p's 10 M row against the M2 bound of 1,000 ms). An aggregate
// with no id at or below `after` in the window reads all of it, as before.
fn grp_rids_tail(ms &MemStore, group string, sh string, after int, index u64, w u64) []cx.Node {
	mut slots := [][]cx.Node{}
	for k := u64(1); k <= w && k < index; k++ {
		mut here := []cx.Node{}
		mut stop := false
		for rid in (store_alias(ms, '${grp_rid_slot_alias}${group}/${(index - k) % w}') or {
			continue
		}).fields() {
			v := store_alias(ms, '${grp_rid_alias}${group}/${rid}') or { continue }
			if (if v.contains(' ') {
				v.all_after(' ')
			} else {
				''
			}) != sh {
				continue
			}
			seq := v.all_before(' ').int()
			if seq > after {
				here << grp_el('rid', {
					'id':  rid
					'seq': '${seq}'
				})
			} else {
				stop = true
			}
		}
		if here.len > 0 {
			slots << here
		}
		if stop {
			break
		}
	}
	mut out := []cx.Node{}
	for i := slots.len - 1; i >= 0; i-- {
		out << slots[i]
	}
	return out
}

// grp_rids_of — the request ids of the aggregate whose stream key is `sh` that
// group `group`'s window of `w` slots holds here, with a seq in (after, upto]
// (upto -1: no bound), as [rid id= seq=] in slot order
fn grp_rids_of(ms &MemStore, group string, sh string, after int, upto int, w u64) []cx.Node {
	mut out := []cx.Node{}
	for i in u64(0) .. w {
		for rid in (store_alias(ms, '${grp_rid_slot_alias}${group}/${i}') or { continue }).fields() {
			v := store_alias(ms, '${grp_rid_alias}${group}/${rid}') or { continue }
			if (if v.contains(' ') {
				v.all_after(' ')
			} else {
				''
			}) != sh {
				continue
			}
			seq := v.all_before(' ').int()
			if seq > after && (upto < 0 || seq <= upto) {
				out << grp_el('rid', {
					'id':  rid
					'seq': '${seq}'
				})
			}
		}
	}
	return out
}

// grp_hlc_raise sets the stamp alias `key` to `st` when it is below it
fn grp_hlc_raise(mut ms MemStore, key string, st GrpHlc) {
	if cur := grp_hlc_parse(store_alias(ms, key) or { '' }) {
		if !cur.less(st) {
			return
		}
	}
	store_alias_set_local(mut ms, key, st.str())
}

// grp_lag_key — the alias holding `group`'s own head of an aggregate
// ('<seq> <hash>') on a daemon where a move's ingest wrote the aggregate's
// entries ahead of that group's apply
fn grp_lag_key(group string, stream string) string {
	return '${grp_lag_alias}${group}/${grp_stream_key(stream).bytes().hex()}'
}

// lag_mark, on a move's ingest into `group` from `from`: this group's own
// head of the aggregate is now the ingested chain (any lag of it here ends);
// on a daemon voting in both groups over one store, entries the ingest
// writes past the stream's head here are ahead of the source's apply, whose
// own head of the aggregate is kept until its apply has gone past them
fn (mut gs GroupServe) lag_mark(mut ms MemStore, group string, from string, mut j Journal, stream string, ents []cx.Node) {
	store_alias_delete_local(mut ms, grp_lag_key(group, stream))
	if from == '' || from == group || ents.len == 0 {
		return
	}
	mut fj := gs.journals[from] or { return }
	fj.mu.@lock()
	fh := fj.attach() or {
		fj.mu.unlock()
		return
	}
	fj.mu.unlock()
	f, _, fok := jrn_get_open(fh)
	if !fok || f.store_id != j.store_id || f.tenant != j.tenant {
		return
	}
	lkey := grp_lag_key(from, stream)
	if store_has_alias(ms, lkey) {
		return
	}
	jrn_refresh_head(mut j, stream)
	seq, hash := jrn_cached_head(mut j, stream)
	last := jrn_entry_attr(ents[ents.len - 1].element(), 'seq').int()
	if last > seq {
		store_alias_set_local(mut ms, lkey, '${seq} ${hash}')
	}
}

// grp_lag_append is the append of an apply of `group`: on a daemon where a
// move's ingest wrote the aggregate's entries ahead of this group's apply,
// it is decided against the group's own head — its entry is the one the
// ingest wrote, byte for byte, and its refusals the ones the source decided
fn grp_lag_append(mut ms MemStore, group string, h cx.Node, stream string, args []cx.Node) cx.Node {
	key := grp_lag_key(group, stream)
	lag := store_alias(ms, key) or {
		return jrn_append(args) or { mk_err(sx_err_group, 'group ${group}: append failed') }
	}
	mut j, _, ok := jrn_get_open(h)
	if !ok {
		return mk_err(sx_err_group, 'group ${group}: journal closed')
	}
	jrn_set_cached_head(mut j, stream, lag.all_before(' ').int(), if lag.contains(' ') {
		lag.all_after(' ')
	} else {
		''
	})
	j.pin_on = true
	j.pin = stream
	r := jrn_append(args) or { mk_err(sx_err_group, 'group ${group}: append failed') }
	j.pin_on = false
	j.pin = ''
	seq, hash := jrn_cached_head(mut j, stream)
	dseq, _ := jrn_durable_head(j, stream)
	if seq >= dseq {
		store_alias_delete_local(mut ms, key)
	} else {
		store_alias_set_local(mut ms, key, '${seq} ${hash}')
	}
	jrn_refresh_head(mut j, stream)
	return r
}

// sx_group_move_locked serves `[group-ingest group= tenant= stream=
// [entry …]…]`, `[group-freeze group= tenant= stream= to=]` and
// `[group-thaw group= tenant= stream=]` (class admin)
// at the group's leaseholder: the step proposed into the group's log, the
// answer once it has applied here
fn sx_group_move_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	if req.attr('stream') == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: ${req.name} needs stream='))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	step := cx.Element{
		name:  req.name.replace_once('group-', 'move-')
		attrs: req.attrs.filter(it.name != 'group')
		items: req.items.clone()
	}
	data := render_canonical(cx.mk_element(step)).bytes()
	conn_id := c.id
	spawn grp_append_wait(mut srv, mut gs, group, data, GrpHlc{}, conn_id, stream)
}

// sx_group_rids_locked serves `[group-rids group= tenant= stream= after=
// upto=]` (class admin) at the group's leaseholder: [group-rids stream=
// [rid id= seq=]…], the request ids of the aggregate's entries with a seq in
// (after, upto] that the group's window holds here — an ownership move's
// pre-copy carries them to the target, so its freeze carries only the ids
// appended since (distributed_store.md §5.4 Ownership move)
fn sx_group_rids_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	if req.attr('stream') == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: group-rids needs stream='))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	mut ms := gs.group_store(group) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, 'group ${group}: store gone'))
		return
	}
	w := u64(if gs.rid_window > 0 { gs.rid_window } else { grp_rid_window_default })
	upto := if req.attr('upto') == '' { -1 } else { req.attr('upto').int() }
	store_lock_enter(mut ms)
	rids := grp_rids_of(ms, group, grp_stream_key(req.attr('stream')).bytes().hex(),
		req.attr('after').int(), upto, w)
	store_lock_exit(mut ms)
	mut el := grp_el('group-rids', {
		'stream': req.attr('stream')
	}).element()
	el.items << rids
	sx_reply_locked(mut srv, c.id, stream, render_canonical(cx.mk_element(el)))
}

// grp_move_journal attaches tenant `tenant` on the store handle `sh` as a
// journal replicated by `group` (its voters `voters`), read at the leaseholder
fn grp_move_journal(sh cx.Node, tenant string, group string, voters []string) !cx.Node {
	h := jrn_attach([sh, store_str(tenant), cx.mk_map([cx.mk_entry('create', cx.mk_string('false'))])]) or {
		return error('cannot attach tenant ${tenant}')
	}
	if is_err_value(h) {
		return error('cannot attach tenant ${tenant}: ${render_canonical(h)}')
	}
	mut j, _, ok := jrn_get_open(h)
	if !ok {
		return error('cannot attach tenant ${tenant}')
	}
	j.group = group
	j.group_voters = voters.clone()
	j.group_read = 'linearizable'
	return h
}

// a move reads the source in windows of this many entries (distributed_store.md
// §5.4 Ownership move, step 1): one read of a long aggregate held the source
// leaseholder for the whole of it and outwaited the client's idle budget
const grp_move_read_window = 1024

// grp_move_read — the stream's entries from seq `from` on, at `group`'s leaseholder
fn grp_move_read(h cx.Node, stream string, from int) ![]cx.Node {
	ents, _ := grp_move_read_windowed(h, stream, from, grp_move_read_window)!
	return ents
}

// grp_move_read_windowed reads the stream from seq `from` to its head as
// slices of at most `window` entries, each from the last entry read on, until
// one is empty; it answers the entries and the number of reads. A first
// window that is empty is read again as a since: the stream's entries may
// start above `from` (a retention floor), where since starts at the seam.
fn grp_move_read_windowed(h cx.Node, stream string, from int, window int) !([]cx.Node, int) {
	mut out := []cx.Node{}
	mut at := from
	mut reads := 0
	for {
		r := journal_stdlib_builtin_op('journal-slice', [h, cx.mk_int(at), cx.mk_int(at + window - 1),
			store_str(stream)]) or { return error('cannot read `${stream}`') }
		reads++
		if is_err_value(r) {
			return error('cannot read `${stream}`: ${render_canonical(r)}')
		}
		ents := grp_seq_items(r).filter(it.is_element() && it.element().name == 'entry')
		if ents.len == 0 {
			if reads == 1 {
				s := journal_stdlib_builtin_op('journal-since', [h, cx.mk_int(at), store_str(stream)]) or {
					return error('cannot read `${stream}`')
				}
				if is_err_value(s) {
					return error('cannot read `${stream}`: ${render_canonical(s)}')
				}
				seam := grp_seq_items(s).filter(it.is_element() && it.element().name == 'entry')
				return seam, reads + 1
			}
			break
		}
		out << ents
		at = jrn_entry_attr(ents.last().element(), 'seq').int() + 1
	}
	return out, reads
}

// a move's group-ingest step carries at most this many entries and at most
// this many request ids (distributed_store.md §5.4 Ownership move): one step
// carrying a long window's request ids was a log entry of megabytes whose
// replication lapsed the target leaseholder's lease
const grp_move_step_items = 256

// the pre-copy's rounds (each from the head the last one reached, while it
// copied more than one step) and the window reads a round makes at most
const grp_move_rounds = 4
const grp_move_round_reads = 16384

// grp_move_ingest_reqs — the group-ingest requests carrying `ents` and the
// request ids `rids` to `group`, each naming the source group `from`: step k
// carries the k-th grp_move_step_items of each; `stamp` (when set) rides the
// last step, which is sent even when it carries nothing else
fn grp_move_ingest_reqs(group string, from string, tenant string, stream string, ents []cx.Node, rids []cx.Node, stamp string) []string {
	return grp_move_ingest_steps(group, from, tenant, stream, ents, rids, stamp, false)
}

// grp_move_ingest_steps — grp_move_ingest_reqs, every step carrying
// keep="newest" when `keep`: a stream that keeps only its newest entry
// (journal.md §3.2) moves as its newest entry, and the target keeps it so
// (distributed_store.md §5.2)
fn grp_move_ingest_steps(group string, from string, tenant string, stream string, ents []cx.Node, rids []cx.Node, stamp string, keep bool) []string {
	kattr := if keep { ' keep="${jrn_keep_newest_kind}"' } else { '' }
	ne := (ents.len + grp_move_step_items - 1) / grp_move_step_items
	nr := (rids.len + grp_move_step_items - 1) / grp_move_step_items
	mut n := if ne > nr { ne } else { nr }
	if n == 0 && stamp != '' {
		n = 1
	}
	mut out := []string{}
	for k in 0 .. n {
		mut req := '[group-ingest group="${group}" from="${from}" tenant="${tenant}" stream="${stream}"${kattr}${if
			k == n - 1 && stamp != '' {
			' stamp="${stamp}"'
		} else {
			''
		}}'
		for part in [ents, rids] {
			lo := k * grp_move_step_items
			if lo >= part.len {
				continue
			}
			hi := if lo + grp_move_step_items < part.len {
				lo + grp_move_step_items
			} else {
				part.len
			}
			for e in part[lo..hi] {
				req += ' ' + render_canonical(e)
			}
		}
		out << req + ']'
	}
	return out
}

// grp_move_ingest sends entries and request ids to the target group, a step
// at a time (grp_move_ingest_reqs)
fn grp_move_ingest(ms &MemStore, voters []string, group string, from string, tenant string, stream string, ents []cx.Node, rids []cx.Node, stamp string, keep bool) ! {
	for req in grp_move_ingest_steps(group, from, tenant, stream, ents, rids, stamp, keep) {
		r := grp_send_lease(ms, voters, 'group-ingest', req)
		if is_err_value(r) {
			return error('the ingest into ${group} refused: ${render_canonical(r)}')
		}
	}
}

// GrpMoveSource — the source group of a move's pre-copy: a window of the
// aggregate from a seq (at most grp_move_read_window entries; none at the
// head) and the request ids of its entries with a seq in (after, upto]
interface GrpMoveSource {
mut:
	read_window(from int) ![]cx.Node
	rids(after int, upto int) ![]cx.Node
}

// GrpMoveTarget — the target group of a move's pre-copy
interface GrpMoveTarget {
mut:
	ingest(ents []cx.Node, rids []cx.Node) !
}

// grp_move_precopy copies the aggregate from seq `from` on, nothing frozen
// (§5.4 Ownership move, step 1): a round reads the source a window at a time,
// each window ingested before the next is read, until a window comes back
// shorter than the window (the head as it stood then) or after `max_reads`
// reads; then the request ids of what the round copied; and another round
// from there while a round copied more than one step, at most
// grp_move_rounds. It answers the last seq copied (from - 1 when none).
fn grp_move_precopy(mut src GrpMoveSource, mut dst GrpMoveTarget, from int, max_reads int) !int {
	mut copied := from - 1
	for _ in 0 .. grp_move_rounds {
		start := copied
		for _ in 0 .. max_reads {
			ents := src.read_window(copied + 1)!
			if ents.len == 0 {
				break
			}
			dst.ingest(ents, []cx.Node{})!
			copied = jrn_entry_attr(ents.last().element(), 'seq').int()
			if ents.len < grp_move_read_window {
				break
			}
		}
		if copied > start {
			dst.ingest([]cx.Node{}, src.rids(start, copied)!)!
		}
		if copied - start <= grp_move_step_items {
			break
		}
	}
	return copied
}

// GrpMoveWire — a move's pre-copy over the store wire: the source read at
// its leaseholder (journal `src`, group `from` of voters `src_voters`), the
// target group `to` of voters `tv`
struct GrpMoveWire {
	ms         &MemStore = unsafe { nil }
	src        cx.Node
	src_voters []string
	tv         []string
	from       string
	to         string
	tenant     string
	stream     string
mut:
	reads int
	// the aggregate keeps only its newest entry (journal.md §3.2): its first
	// ingested entry was past seq 1 (a placement mount has no compacted
	// stream); every later step carries the kind
	keep    bool
	decided bool
}

fn (mut w GrpMoveWire) read_window(from int) ![]cx.Node {
	w.reads++
	r := journal_stdlib_builtin_op('journal-slice', [w.src, cx.mk_int(from),
		cx.mk_int(from + grp_move_read_window - 1), store_str(w.stream)]) or {
		return error('cannot read `${w.stream}`')
	}
	if is_err_value(r) {
		return error('cannot read `${w.stream}`: ${render_canonical(r)}')
	}
	ents := grp_seq_items(r).filter(it.is_element() && it.element().name == 'entry')
	if ents.len == 0 && w.reads == 1 {
		// the stream's entries may start above `from` (a retention floor),
		// where since starts at the seam: its first window
		s := journal_stdlib_builtin_op('journal-since', [w.src, cx.mk_int(from),
			store_str(w.stream)]) or { return error('cannot read `${w.stream}`') }
		if is_err_value(s) {
			return error('cannot read `${w.stream}`: ${render_canonical(s)}')
		}
		seam := grp_seq_items(s).filter(it.is_element() && it.element().name == 'entry')
		return if seam.len > grp_move_read_window { seam[..grp_move_read_window] } else { seam }
	}
	return ents
}

fn (mut w GrpMoveWire) rids(after int, upto int) ![]cx.Node {
	r := grp_send_lease(w.ms, w.src_voters, 'group-rids',
		'[group-rids group="${w.from}" tenant="${w.tenant}" stream="${w.stream}" after="${after}" upto="${upto}"]')
	if is_err_value(r) || !r.is_element() {
		return error('the request ids in ${w.from} refused: ${render_canonical(r)}')
	}
	return r.element().items.filter(it.is_element() && it.element().name == 'rid')
}

fn (mut w GrpMoveWire) ingest(ents []cx.Node, rids []cx.Node) ! {
	if !w.decided && ents.len > 0 {
		w.keep = jrn_entry_attr(ents[0].element(), 'seq').int() > 1
		w.decided = true
	}
	grp_move_ingest(w.ms, w.tv, w.to, w.from, w.tenant, w.stream, ents, rids, '', w.keep)!
}

// grp_move_thaw ends a freeze of the aggregate in `group` (its voters
// `voters`), in that group's log
fn grp_move_thaw(ms &MemStore, voters []string, group string, tenant string, stream string) ! {
	r := grp_send_lease(ms, voters, 'group-thaw', '[group-thaw group="${group}" tenant="${tenant}" stream="${stream}"]')
	if is_err_value(r) {
		return error('the thaw in ${group} refused: ${render_canonical(r)}')
	}
}

// grp_move_note appends one fact to the placement journal, a compare-and-set
// on the placement's position `pos` (a stale one refuses E_JOURNAL_STALE_TAIL)
fn grp_move_note(ph cx.Node, ev cx.Node, pos i64) ! {
	at := [cx.mk_entry('actor', cx.mk_string('store:group-move')),
		cx.mk_entry('authority', cx.mk_string('placement')),
		cx.mk_entry('stream', cx.mk_string(grp_placement_stream)),
		cx.mk_entry('expect-pos', cx.mk_int(pos))]
	r := journal_stdlib_builtin_op('journal-append', [ph, ev, cx.mk_map(at)]) or {
		return error('cannot append to the placement journal')
	}
	if is_err_value(r) {
		return error('the placement journal refused: ${render_canonical(r)}')
	}
}

// grp_move_done records a move's last step, at the placement's position as
// read again on a stale one
fn grp_move_done(ph cx.Node, mut place GrpPlacement, ev cx.Node) ! {
	for attempt := 0; true; attempt++ {
		grp_placement_fold_journal(mut place, ph)
		grp_move_note(ph, ev, place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return err
		}
		return
	}
}

// grp_move_step — a [move id= kind=ownership …] record of the placement journal
fn grp_move_step(id string, tenant string, stream string, from string, to string, step string) cx.Node {
	return grp_el('move', {
		'id':     id
		'kind':   'ownership'
		'tenant': tenant
		'stream': stream
		'from':   from
		'to':     to
		'step':   step
	})
}

fn grp_el(name string, attrs map[string]string) cx.Node {
	mut a := []cx.Attribute{}
	for k, v in attrs {
		val := '${v}'
		a << cx.Attribute{
			name:  k
			value: cx.sv_of(val)
		}
	}
	return cx.mk_element(cx.Element{
		name:  name
		attrs: a
	})
}

// store_group_move — `[$store:group-move $store $tenant $stream $to]`
// (§5.4 Ownership move): pre-copy, freeze, tail, flip, thaw; an interrupted move
// is run again and resumes (every step is idempotent)
fn store_group_move(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: group-move expects ($store $tenant $stream $to)'
	if args.len < 4 || !args[1].is_scalar_node() || !args[2].is_scalar_node() || !args[3].is_scalar_node() {
		return mk_err('cx-err:CXER0108', usage)
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: group-move is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	tenant := args[1].string_value()
	stream := args[2].string_value()
	to := args[3].string_value()
	if tenant == '' || stream == '' || to == '' {
		return mk_err('cx-err:CXER0108', usage)
	}
	fail := fn (msg string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-move: ${msg}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	// the move's claim: its pre-copy record, a compare-and-set on the
	// placement's position, so two moves of one aggregate never interleave
	mut place := &GrpPlacement{}
	mut from := ''
	mut id := ''
	for attempt := 0; true; attempt++ {
		grp_placement_fold_journal(mut place, ph)
		from = place.group_for(tenant, stream)
		if from == '' {
			return fail('the placement routes `${stream}` of tenant ${tenant} to no group')
		}
		if place.group_voters(to).len == 0 {
			return fail('group ${to} is not in the slot map')
		}
		if mv := place.move_in_flight(tenant, stream) {
			if mv.to != to {
				return fail('a move of `${stream}` from ${mv.from} to ${mv.to} is in flight; run it again to finish it first')
			}
			if from == to {
				// interrupted after its flip: the thaw and the record finish it
				grp_move_thaw(ms, place.group_voters(to), to, tenant, stream) or { return fail(err.msg()) }
				grp_move_done(ph, mut place, grp_move_step(mv.id, tenant, stream, mv.from, to,
					'done')) or { return fail(err.msg()) }
				// the substrates the move leaves: moved-from copies, the target's nodes
				// (cx-private#2035 row D3)
				grp_substrates_note_move(ph, mut place, tenant, stream, mv.from, to) or {
					return fail(err.msg())
				}
				return grp_el('group-moved', {
					'tenant': tenant
					'stream': stream
					'from':   mv.from
					'to':     to
				})
			}
			id = mv.id
			break // resumed: every step again, each idempotent
		}
		if from == to {
			return grp_el('group-moved', {
				'tenant': tenant
				'stream': stream
				'from':   from
				'to':     to
			})
		}
		// the move's id: the position its first record takes
		id = '${place.position() + 1}'
		grp_move_note(ph, grp_move_step(id, tenant, stream, from, to, 'pre-copy'), place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return fail(err.msg())
		}
		break
	}
	src := grp_move_journal(args[0], tenant, from, place.group_voters(from)) or { return fail(err.msg()) }
	defer {
		jrn_close([src]) or {}
	}
	tv := place.group_voters(to)
	// 1. pre-copy, nothing frozen: windows read and ingested in turn, with the
	// request ids of what they copied, in rounds until one copied one step
	mut rd := &GrpMoveWire{
		ms:         ms
		src:        src
		src_voters: place.group_voters(from)
		tv:         tv
		from:       from
		to:         to
		tenant:     tenant
		stream:     stream
	}
	mut wr := &GrpMoveWire{
		ms:         ms
		src:        src
		src_voters: place.group_voters(from)
		tv:         tv
		from:       from
		to:         to
		tenant:     tenant
		stream:     stream
	}
	copied := grp_move_precopy(mut rd, mut wr, 1, grp_move_round_reads) or {
		return fail(err.msg())
	}
	// 2. freeze in the source group's log, once no transaction's intent holds
	// the aggregate there; it answers the request ids past what the pre-copy carried
	freq := '[group-freeze group="${from}" tenant="${tenant}" stream="${stream}" to="${to}" rids-after="${copied}"]'
	// each step's time from the freeze on, in the answer (cx-private#2033: the
	// writer's stall is the freeze to the flip; the row names which step holds it)
	t_freeze := time.now()
	mut fr := grp_send_lease(ms, place.group_voters(from), 'group-freeze', freq)
	fdeadline := time.now().add(grp_client_deadline)
	for is_err_value(fr) && render_canonical(fr).contains('CXER5064') && time.now() < fdeadline {
		time.sleep(50 * time.millisecond)
		fr = grp_send_lease(ms, place.group_voters(from), 'group-freeze', freq)
	}
	if is_err_value(fr) || !fr.is_element() {
		return fail('the freeze in ${from} refused: ${render_canonical(fr)}')
	}
	frozen := fr.element().attr('seq').int()
	t_frozen := time.now()
	// 3. the tail, to the frozen head, with the source's stamp and request
	// ids of the aggregate
	tail := if frozen > copied {
		(grp_move_read(src, stream, copied + 1) or { return fail(err.msg()) }).filter(jrn_entry_attr(it.element(),
			'seq').int() <= frozen)
	} else {
		[]cx.Node{}
	}
	fe := fr.element()
	// the frozen head names the kind (frozen_answer), the pre-copy's first entry too
	tail_keep := wr.keep || fe.attr('keep') == jrn_keep_newest_kind
	grp_move_ingest(ms, tv, to, from, tenant, stream, tail, fe.items.filter(it.is_element()
		&& it.element().name == 'rid'), fe.attr('stamp'), tail_keep) or { return fail(err.msg()) }
	t_tail := time.now()
	nrids := fe.items.filter(it.is_element() && it.element().name == 'rid').len
	mut flips := 0
	// 4. the flip: the placement routes the aggregate to the target, a
	// compare-and-set on the placement's position while this move is the
	// aggregate's last
	for attempt := 0; true; attempt++ {
		flips = attempt + 1
		grp_placement_fold_journal(mut place, ph)
		if place.group_for(tenant, stream) == to {
			break // this move's other run flipped it
		}
		mv := place.move_in_flight(tenant, stream) or {
			return fail('the move of `${stream}` to ${to} was ended by another run')
		}
		if mv.to != to {
			return fail('a move of `${stream}` to ${mv.to} took its place')
		}
		grp_move_note(ph, grp_el('override', {
			'tenant': tenant
			'stream': stream
			'group':  to
		}), place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return fail(err.msg())
		}
		break
	}
	t_flip := time.now()
	// 5. the thaw of a freeze an earlier move away left in the target
	grp_move_thaw(ms, tv, to, tenant, stream) or { return fail(err.msg()) }
	t_thaw := time.now()
	grp_move_done(ph, mut place, grp_move_step(id, tenant, stream, from, to, 'done')) or {
		return fail(err.msg())
	}
	grp_substrates_note_move(ph, mut place, tenant, stream, from, to) or {
		return fail(err.msg())
	}
	return grp_el('group-moved', {
		'tenant':       tenant
		'stream':       stream
		'from':         from
		'to':           to
		'seq':          '${frozen}'
		'freeze-ms':    '${(t_frozen - t_freeze).milliseconds()}'
		'tail-ms':      '${(t_tail - t_frozen).milliseconds()}'
		'tail-entries': '${tail.len}'
		'tail-rids':    '${nrids}'
		'flip-ms':      '${(t_flip - t_tail).milliseconds()}'
		'flip-tries':   '${flips}'
		'thaw-ms':      '${(t_thaw - t_flip).milliseconds()}'
		'record-ms':    '${(time.now() - t_thaw).milliseconds()}'
	})
}
