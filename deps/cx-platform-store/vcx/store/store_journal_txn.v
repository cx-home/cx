@[has_globals]
module store

import code { MatchEnv, apply_fn_value, err_to_node, is_err_value, mk_err, render_canonical }
import cx
import crypto.rand as crand
import sync
import time

// store_journal_txn.v — the client half of multi-partition transactions
// (cx-platform-store#18 window 9 slice 2; distributed_store.md §5.3):
// [$journal:txn handles fn opts] runs `fn` with a transaction over journal
// handles opened with `group`, one per group it may touch; inside it
// [$journal:txn-read $t $j stream] reads a stream at the transaction's
// timestamp and [$journal:txn-append $t $j event attribution] adds an
// append, buffered here. When `fn` returns, the program commits: the record
// in the anchor group (the group of the first append) is written `pending`,
// every append is written as an intent at its group's leaseholder, the
// commit timestamp is the highest of T and the intents' stamps (the reads
// are refreshed at it when it rose), the record is written `staging` with
// the intents listed, then `committed`, then every group resolves its
// intents, the anchor last. A transaction that appends once in each group
// commits in three round trips instead (jrn_txn_commit_once): no record
// before its intents, every intent at once, the commit at the anchor (the
// record committed and the anchor's intent resolved in one entry), then the
// other groups' resolutions at once. A retryable refusal (CXER5064) runs `fn`
// again at a later timestamp, at most `retries` times.

struct JrnTxnAppend {
	handle      cx.Node
	event       cx.Node
	attribution cx.Node
}

struct JrnTxnRead {
	handle cx.Node
	stream string
	seq    i64
}

@[heap]
struct JrnTxn {
	id string
mut:
	ts      GrpHlc
	wall    i64 // the leaseholder's wall clock at txn-begin (0: not stated)
	appends []JrnTxnAppend
	reads   []JrnTxnRead
	retry    cx.Node = cx.mk_empty_map()
	retried  bool
	retry_at cx.Node = cx.mk_empty_map() // the journal whose group refused
}

struct JrnTxnRegistry {
mut:
	txns map[string]&JrnTxn
	// every owed resolution in flight in this process, drained at its exit
	// (§5.3 What the coordinator owes): a program that ends right after a
	// commit's answer still lands its resolutions
	owed   []&JrnOwed
	hooked bool
	// the sessions owed resolutions sent on their own go through (jrn_group_own)
	own map[string]&RemoteBackend
}

__global (
	g_jrn_txn_reg voidptr
)

const g_jrn_txn_lock = &sync.Mutex(sync.new_mutex())

fn jrn_txn_reg() &JrnTxnRegistry {
	if g_jrn_txn_reg == unsafe { nil } {
		r := &JrnTxnRegistry{}
		g_jrn_txn_reg = voidptr(r)
	}
	return unsafe { &JrnTxnRegistry(g_jrn_txn_reg) }
}

fn jrn_txn_put(t &JrnTxn) {
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	mut reg := jrn_txn_reg()
	reg.txns[t.id] = t
	l.unlock()
}

fn jrn_txn_drop(id string) {
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	mut reg := jrn_txn_reg()
	reg.txns.delete(id)
	l.unlock()
}

fn jrn_txn_of(n cx.Node) ?&JrnTxn {
	if !n.is_element() || n.element().name != 'txn' {
		return none
	}
	id := n.element().attr('id')
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	defer {
		l.unlock()
	}
	reg := jrn_txn_reg()
	return reg.txns[id] or { return none }
}

fn jrn_txn_node(t &JrnTxn) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'txn'
		attrs: [
			cx.Attribute{
				name:  'id'
				value: cx.sv_of(t.id)
			},
			cx.Attribute{
				name:  'ts'
				value: cx.sv_of(t.ts.str())
			},
		]
	})
}

// jrn_txn_retryable answers the timestamp a CXER5064 refusal names, or none
// for any other answer.
fn jrn_txn_retryable(r cx.Node) ?GrpHlc {
	if !is_err_value(r) {
		return none
	}
	msg := render_canonical(r)
	if !msg.contains('CXER5064') {
		return none
	}
	return grp_hlc_parse(msg.all_after(' ts=').all_before(':').all_before(' ').all_before('"')) or {
		GrpHlc{}
	}
}

fn jrn_txn_group_journal(h cx.Node) ?&Journal {
	j, _, ok := jrn_get_open(h)
	if !ok || j.group == '' {
		return none
	}
	return j
}

// jrn_txn — [$journal:txn handles fn opts]
fn jrn_txn(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn expects (journals, fn, opts?)')
	}
	handles := store_seq_items(args[0])
	if handles.len == 0 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn runs over at least one journal')
	}
	for h in handles {
		jrn_txn_group_journal(h) or {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn runs over journals opened with group= (distributed_store.md §5.3)')
		}
	}
	retries := if args.len > 2 { jrn_map_get_int(args[2], 'retries') or { 10 } } else { 10 }
	mut floor := GrpHlc{}
	mut last := cx.mk_empty_map()
	for attempt := 0; attempt <= retries; attempt++ {
		mut j0 := jrn_txn_group_journal(handles[0]) or { break }
		begun := jrn_group_send(mut j0, 'txn-begin', '[txn-begin group="${j0.group}" tenant="${j0.tenant}"]')
		if is_err_value(begun) {
			return begun
		}
		mut ts := grp_hlc_parse(begun.element().attr('ts')) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: txn-begin answered no timestamp')
		}
		if ts.less(floor) {
			ts = floor
		}
		mut t := &JrnTxn{
			id:   (crand.read(16) or { []u8{len: 16} }).hex()
			ts:   ts
			wall: begun.element().attr('wall').i64()
		}
		jrn_txn_put(t)
		res := apply_fn_value(args[1], [jrn_txn_node(t)], mut env) or {
			jrn_txn_drop(t.id)
			if t.retried {
				floor = jrn_txn_retryable(t.retry) or { ts }
				last = t.retry
				jrn_txn_backoff(handles, t.retry_at, t.retry, attempt)
				continue
			}
			return err_to_node(err)
		}
		if t.retried {
			jrn_txn_drop(t.id)
			floor = jrn_txn_retryable(t.retry) or { ts }
			last = t.retry
			jrn_txn_backoff(handles, t.retry_at, t.retry, attempt)
			continue
		}
		if is_err_value(res) {
			jrn_txn_drop(t.id)
			return res
		}
		out := jrn_txn_commit(mut t)
		jrn_txn_drop(t.id)
		if rt := jrn_txn_retryable(out) {
			floor = if t.ts.less(rt) { rt } else { t.ts }
			last = out
			jrn_txn_backoff(handles, t.retry_at, out, attempt)
			continue
		}
		return out
	}
	return last
}

// jrn_txn_read — [$journal:txn-read $t $j stream?]: the stream's entries at
// the transaction's timestamp, then its own appends to the stream as
// [pending] elements.
fn jrn_txn_read(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-read expects (txn, journal, stream?)')
	}
	mut t := jrn_txn_of(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-read outside its transaction')
	}
	mut j := jrn_txn_group_journal(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-read on a journal opened with group=')
	}
	stream := jrn_opt_stream(args, 2)
	sname := grp_stream_key(stream)
	jrn_owed_wait(mut j)
	r := jrn_group_send(mut j, 'txn-read', '[txn-read group="${j.group}" tenant="${j.tenant}" stream="${sname}" ts="${t.ts.str()}" txn="${t.id}"]')
	if is_err_value(r) {
		if _ := jrn_txn_retryable(r) {
			t.retry = r
			t.retried = true
			t.retry_at = args[1]
		}
		return r
	}
	seq := r.element().attr('seq').i64()
	t.reads << JrnTxnRead{
		handle: args[1]
		stream: sname
		seq:    seq
	}
	mut items := []cx.Node{}
	if seq > 0 {
		got := jrn_txn_slice(mut j, if sname == '' { jrn_default_stream } else { sname },
			seq)
		if is_err_value(got) {
			return got
		}
		items << store_seq_items(got)
	}
	for a in t.appends {
		if jrn_txn_same(a.handle, args[1])
			&& grp_stream_key(jrn_map_get(a.attribution, 'stream') or { '' }) == sname {
			items << cx.mk_element(cx.Element{
				name:  'pending'
				items: [a.event]
			})
		}
	}
	return store_seq(items)
}

fn jrn_txn_same(a cx.Node, b cx.Node) bool {
	ja := jrn_txn_group_journal(a) or { return false }
	jb := jrn_txn_group_journal(b) or { return false }
	return voidptr(ja) == voidptr(jb)
}

// jrn_txn_slice reads entries 1..seq of a stream from a voter that has
// applied them (the head-set read of §5.2: entries never change once
// appended, so the prefix the read at T named is fixed).
fn jrn_txn_slice(mut j Journal, stream string, seq i64) cx.Node {
	save_read := j.group_read
	save_at := j.group_at.clone()
	j.group_read = 'own-writes'
	key := if jrn_is_default(stream) { '' } else { stream }
	if seq > (j.group_at[key] or { 0 }) {
		j.group_at[key] = seq
	}
	out := jrn_group_read(mut j, 'journal-slice', [cx.mk_empty_map(), jrn_int(1), jrn_int(seq),
		jrn_str(stream)]) or { mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: txn-read slice') }
	j.group_read = save_read
	j.group_at = save_at.clone()
	return out
}

// jrn_txn_append — [$journal:txn-append $t $j event attribution]: buffered
// until the transaction commits; refused at once when the append itself
// would be (no actor or authority).
fn jrn_txn_append(args []cx.Node) ?cx.Node {
	if args.len < 4 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-append expects (txn, journal, event, attribution)')
	}
	mut t := jrn_txn_of(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-append outside its transaction')
	}
	jrn_txn_group_journal(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: txn-append on a journal opened with group=')
	}
	if (jrn_map_get(args[3], 'actor') or { '' }) == ''
		|| (jrn_map_get(args[3], 'authority') or { '' }) == '' {
		return mk_err(jrn_err_attr_invalid, 'E_JOURNAL_ATTRIBUTION_INVALID: append requires non-empty actor + authority (no anonymous appends)')
	}
	t.appends << JrnTxnAppend{
		handle:      args[1]
		event:       args[2]
		attribution: args[3]
	}
	return cx.mk_element(cx.Element{
		name: 'pending'
		items: [args[2]]
	})
}

// jrn_txn_commit writes the intents, the record and the resolutions (§5.3).
fn jrn_txn_commit(mut t JrnTxn) cx.Node {
	if t.appends.len == 0 {
		return cx.mk_element(cx.Element{
			name:  'txn-commit'
			attrs: [cx.Attribute{
				name:  'id'
				value: cx.sv_of(t.id)
			}, cx.Attribute{
				name:  'ts'
				value: cx.sv_of(t.ts.str())
			}]
		})
	}
	if idx := jrn_txn_once_per_group(t) {
		return jrn_txn_commit_once(mut t, idx)
	}
	mut groups := []cx.Node{} // one handle per group, the anchor first
	mut intents := []string{}
	mut commit := t.ts
	mut anchor := jrn_txn_group_journal(t.appends[0].handle) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: txn anchor')
	}
	groups << t.appends[0].handle
	// the record first, pending: a pusher that meets an intent finds it, and
	// its heartbeat (§5.3)
	pend := jrn_group_send(mut anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=pending ts="${t.ts.str()}"]')
	if is_err_value(pend) {
		return pend
	}
	mut beat := time.now()
	for n, a in t.appends {
		mut j := jrn_txn_group_journal(a.handle) or { continue }
		if !groups.any(jrn_txn_same(it, a.handle)) {
			groups << a.handle
		}
		if time.since(beat) > time.second {
			// the heartbeat: the pending record written again
			hb := jrn_group_send(mut anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=pending ts="${t.ts.str()}"]')
			if is_err_value(hb) {
				jrn_txn_abort(t, groups)
				return hb
			}
			beat = time.now()
		}
		r := jrn_group_send(mut j, 'txn-intent', '[txn-intent group="${j.group}" tenant="${j.tenant}" txn="${t.id}" anchor="${anchor.group}" n=${n} [event::bytes 0x${sxj_image(a.event)}] [attribution::bytes 0x${sxj_image(jrn_txn_attribution(a.attribution))}]]')
		if is_err_value(r) {
			jrn_txn_abort(t, groups)
			if _ := jrn_txn_retryable(r) {
				t.retry_at = a.handle
			}
			return r
		}
		st := grp_hlc_parse(r.element().attr('ts')) or { t.ts }
		if commit.less(st) {
			commit = st
		}
		intents << '[intent group="${j.group}" stream="${grp_stream_key(jrn_map_get(a.attribution,
			'stream') or { '' })}" ts="${st.str()}"]'
	}
	if t.ts.less(commit) {
		// the timestamp rose: the reads must still hold at the new one
		for rd in t.reads {
			mut j := jrn_txn_group_journal(rd.handle) or { continue }
			r := jrn_group_send(mut j, 'txn-read', '[txn-read group="${j.group}" tenant="${j.tenant}" stream="${rd.stream}" ts="${commit.str()}" txn="${t.id}"]')
			if is_err_value(r) || r.element().attr('seq').i64() != rd.seq {
				jrn_txn_abort(t, groups)
				return grp_txn_retry('refresh', commit.str(), 'a read of stream `${rd.stream}` changed between the transaction\'s timestamp and its commit timestamp')
			}
		}
	}
	// staging: the intents listed at the commit timestamp — once it is held
	// the transaction is committed; then the record says so
	stg := jrn_group_send(mut anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=staging ts="${commit.str()}" ${intents.join(' ')}]')
	if is_err_value(stg) {
		jrn_txn_abort(t, groups)
		return stg
	}
	rec := jrn_group_send(mut anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=committed ts="${commit.str()}"]')
	if is_err_value(rec) && !render_canonical(rec).contains('already committed') {
		// the committed write failed: the record's first final status stands
		// (a pusher's recovery may have decided first); abort it unless it
		// already says committed
		if jrn_txn_abort(t, groups) == 'committed' {
			return jrn_txn_committed(t.id, commit, []cx.Node{})
		}
		return rec
	}
	// committed: every group resolves its intents, the anchor (its record) last
	mut entries := []cx.Node{}
	for k := groups.len - 1; k >= 0; k-- {
		mut j := jrn_txn_group_journal(groups[k]) or { continue }
		r := jrn_group_send(mut j, 'txn-resolve', '[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=committed ts="${commit.str()}"]')
		if r.is_element() {
			for it in r.element().items {
				if it.is_element() && it.element().name == 'entry' {
					entries << it
					e := it.element()
					strm := jrn_entry_attr(e, 'stream')
					seq := jrn_entry_attr(e, 'seq').i64()
					if seq > (j.group_heads[strm] or { 0 }) {
						j.group_heads[strm] = seq
					}
				}
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'txn-commit'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(t.id)
		}, cx.Attribute{
			name:  'ts'
			value: cx.sv_of(commit.str())
		}]
		items: entries
	})
}

// jrn_txn_once_per_group answers, for a transaction that appends exactly
// once in each group it touches, the index of each group's append, the
// anchor's first; none otherwise.
fn jrn_txn_once_per_group(t &JrnTxn) ?[]int {
	mut idx := []int{}
	mut seen := []string{}
	for n, a in t.appends {
		j := jrn_txn_group_journal(a.handle) or { return none }
		if j.group in seen {
			return none
		}
		seen << j.group
		idx << n
	}
	return idx
}

// jrn_txn_commit_once commits a transaction that appends once in each group
// (distributed_store.md §5.3 Commit): no record before the intents; every
// group's intent at once; then, at the anchor, one entry that writes the
// record committed at the commit timestamp and resolves the anchor's intent,
// the record listing the other groups' intents; then every other group
// resolves its intent at once. Three round trips whatever the number of
// groups, against seven for two groups one step at a time.
fn jrn_txn_commit_once(mut t JrnTxn, idx []int) cx.Node {
	mut js := []&Journal{}
	mut groups := []cx.Node{}
	for n in idx {
		js << jrn_txn_group_journal(t.appends[n].handle) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: txn group')
		}
		groups << t.appends[n].handle
	}
	anchor := js[0]
	// Commit in one round trip (§5.3): the owed resolutions each group's
	// intent carries; S, the staging timestamp, above them; a transaction
	// that read reads again at S first
	mut carried := [][]&JrnOwed{}
	mut oweds := []string{}
	mut owed_all := []string{}
	for k, _ in idx {
		mut j := js[k]
		owed, carry := jrn_owed_carry(mut j)
		carried << carry
		oweds << owed
		owed_all << carry.map(it.text)
	}
	stage := jrn_txn_stage(t.ts, t.wall, owed_all)
	for rd in t.reads {
		mut j := jrn_txn_group_journal(rd.handle) or { continue }
		r := jrn_group_send(mut j, 'txn-read', '[txn-read group="${j.group}" tenant="${j.tenant}" stream="${rd.stream}" ts="${stage.str()}" txn="${t.id}"]')
		if is_err_value(r) || r.element().attr('seq').i64() != rd.seq {
			// no intent is sent: what they would have carried stays owed
			for c in carried {
				jrn_owed_release(c)
			}
			return grp_txn_retry('refresh', stage.str(), 'a read of stream `${rd.stream}` changed between the transaction\'s timestamp and its staging timestamp')
		}
	}
	mut listed := []string{}
	for k, n in idx {
		listed << '[intent group="${js[k].group}" stream="${grp_stream_key(jrn_map_get(t.appends[n].attribution,
			'stream') or { '' })}"]'
	}
	intent_req := fn [t, anchor] (j &Journal, n int, stage_items string, owed string) string {
		a := t.appends[n]
		return '[txn-intent group="${j.group}" tenant="${j.tenant}" txn="${t.id}" anchor="${anchor.group}" n=${n} ${stage_items}${owed}[event::bytes 0x${sxj_image(a.event)}] [attribution::bytes 0x${sxj_image(jrn_txn_attribution(a.attribution))}]]'
	}
	mut ths := []thread cx.Node{}
	for k, n in idx {
		j := js[k]
		stage_items := if k == 0 { 'stage="${stage.str()}" ${listed.join(' ')} ' } else { '' }
		ths << spawn jrn_txn_send(j, 'txn-intent', intent_req(j, n, stage_items, oweds[k]))
	}
	mut rs := ths.wait()
	mut staged := true
	if is_err_value(rs[0]) && render_canonical(rs[0]).contains('reason=stage') {
		// the anchor's leaseholder refused S (more than 0.2 x max-offset
		// above its clock, §5.3): its intent again without it, and the
		// transaction commits once per group
		staged = false
		mut j := js[0]
		jrn_owed_release(carried[0])
		owed, carry := jrn_owed_carry(mut j)
		carried[0] = carry
		rs[0] = jrn_txn_send(j, 'txn-intent', intent_req(j, idx[0], '', owed))
	}
	for k, r in rs {
		jrn_owed_settle(carried[k], r)
	}
	mut commit := t.ts
	mut intents := []string{}
	mut at_s := staged
	mut fixed := []cx.Node{}
	for k, r in rs {
		if is_err_value(r) || !r.is_element() {
			jrn_txn_abort(t, groups)
			if _ := jrn_txn_retryable(r) {
				t.retry_at = groups[k]
			}
			return r
		}
		st := grp_hlc_parse(r.element().attr('ts')) or { t.ts }
		if commit.less(st) {
			commit = st
		}
		if stage.less(st) {
			at_s = false
		}
		mut got := 0
		for it in r.element().items {
			if it.is_element() && it.element().name == 'entry' {
				fixed << it
				got++
			}
		}
		if got != 1 {
			at_s = false
		}
		a := t.appends[idx[k]]
		intents << '[intent group="${js[k].group}" stream="${grp_stream_key(jrn_map_get(a.attribution,
			'stream') or { '' })}" ts="${st.str()}"]'
	}
	if at_s {
		// committed at S: every intent is held at or below it. The caller
		// has the receipts the intents fixed; the explicit commit at the
		// anchor and the other groups' resolutions are owed, sent now, and
		// ride every request to their groups until they are answered
		// another group's resolution may land before the anchor's: that
		// group notes the intent it resolved (early=, or carried), for a
		// recovery to count held, until a [forget …] — carried once the
		// anchor's has landed, or sent at exit — says the record is final
		mut first := unsafe { &JrnOwed(nil) }
		for k, j in js {
			req := if k == 0 {
				'[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=committed ts="${stage.str()}" commit=true ${intents.join(' ')}]'
			} else {
				'[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=committed ts="${stage.str()}" early=true]'
			}
			o := &JrnOwed{
				text: '[owed txn="${t.id}" status=committed ts="${stage.str()}"]'
			}
			if k == 0 {
				first = o
			}
			mut jm := unsafe { j }
			jm.owed << o
			jrn_owed_track(o)
			spawn jrn_txn_owe(j, req, o)
		}
		for k in 1 .. js.len {
			j := js[k]
			f := &JrnOwed{
				text:  '[forget txn="${t.id}"]'
				after: first
				lazy:  true
				req:   '[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=committed ts="${stage.str()}"]'
				j:     j
			}
			mut jm := unsafe { j }
			jm.owed << f
			jrn_owed_track(f)
		}
		for k, it in fixed {
			mut j := js[k]
			e := it.element()
			strm := jrn_entry_attr(e, 'stream')
			seq := jrn_entry_attr(e, 'seq').i64()
			if seq > (j.group_heads[strm] or { 0 }) {
				j.group_heads[strm] = seq
			}
		}
		return cx.mk_element(cx.Element{
			name:  'txn-commit'
			attrs: [cx.Attribute{
				name:  'id'
				value: cx.sv_of(t.id)
			}, cx.Attribute{
				name:  'ts'
				value: cx.sv_of(stage.str())
			}]
			items: fixed
		})
	}
	if !at_s && staged {
		// the intents are held at or below S but a receipt is missing (an
		// append that lags a move): committed at S, its receipts from the
		// resolutions
		mut all_le := true
		for r in rs {
			st := grp_hlc_parse(r.element().attr('ts')) or { t.ts }
			if stage.less(st) {
				all_le = false
			}
		}
		if all_le {
			commit = stage
		}
	}
	if t.ts.less(commit) {
		// the timestamp rose: the reads must still hold at the new one
		for rd in t.reads {
			mut j := jrn_txn_group_journal(rd.handle) or { continue }
			r := jrn_group_send(mut j, 'txn-read', '[txn-read group="${j.group}" tenant="${j.tenant}" stream="${rd.stream}" ts="${commit.str()}" txn="${t.id}"]')
			if is_err_value(r) || r.element().attr('seq').i64() != rd.seq {
				jrn_txn_abort(t, groups)
				return grp_txn_retry('refresh', commit.str(), 'a read of stream `${rd.stream}` changed between the transaction\'s timestamp and its commit timestamp')
			}
		}
	}
	// the commit: the record, committed at the anchor, with the anchor's
	// intent resolved in the same entry
	mut done := []cx.Node{len: idx.len}
	c := jrn_txn_send(anchor, 'txn-resolve', '[txn-resolve group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=committed ts="${commit.str()}" commit=true ${intents.join(' ')}]')
	if is_err_value(c) || !c.is_element() {
		// not written, or the record was aborted first (a pusher): the
		// record's first final status stands
		if jrn_txn_abort(t, groups) == 'committed' {
			return jrn_txn_committed(t.id, commit, []cx.Node{})
		}
		return c
	}
	done[0] = c
	// committed: every other group resolves its intent at once
	mut rths := []thread cx.Node{}
	for k in 1 .. js.len {
		j := js[k]
		rths << spawn jrn_txn_send(j, 'txn-resolve', '[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=committed ts="${commit.str()}"]')
	}
	rr := rths.wait()
	for k, r in rr {
		done[k + 1] = r
	}
	// one receipt per append, in append order
	mut entries := []cx.Node{}
	for k, r in done {
		if !r.is_element() {
			continue
		}
		mut j := js[k]
		for it in r.element().items {
			if it.is_element() && it.element().name == 'entry' {
				entries << it
				e := it.element()
				strm := jrn_entry_attr(e, 'stream')
				seq := jrn_entry_attr(e, 'seq').i64()
				if seq > (j.group_heads[strm] or { 0 }) {
					j.group_heads[strm] = seq
				}
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'txn-commit'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(t.id)
		}, cx.Attribute{
			name:  'ts'
			value: cx.sv_of(commit.str())
		}]
		items: entries
	})
}

fn jrn_txn_committed(id string, ts GrpHlc, entries []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'txn-commit'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(id)
		}, cx.Attribute{
			name:  'ts'
			value: cx.sv_of(ts.str())
		}]
		items: entries
	})
}

// the attribution a transactional append carries: the journal's, without a
// durability level (the group log makes it durable)
fn jrn_txn_attribution(a cx.Node) cx.Node {
	if !a.is_map_node() {
		return a
	}
	mut entries := []cx.MapEntry{}
	for e in a.map_entries() {
		if e.key_image_is('durability') {
			continue
		}
		entries << e
	}
	return cx.mk_map(entries)
}

// jrn_txn_abort writes the record aborted and resolves the intents the
// transaction wrote, group by group, its anchor's (and its record) last — by
// the status the record then holds: a recovery that committed it first wins
// (§5.3), and its intents are then applied, not dropped.
fn jrn_txn_abort(t &JrnTxn, groups []cx.Node) string {
	if groups.len == 0 {
		return 'aborted'
	}
	mut anchor := jrn_txn_group_journal(groups[0]) or { return 'unknown' }
	mut status := 'aborted'
	mut ts := t.ts.str()
	r := jrn_group_send(mut anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}" status=aborted ts="${t.ts.str()}"]')
	if is_err_value(r) {
		if render_canonical(r).contains('already committed') {
			// the record stands committed: learn its timestamp
			p := jrn_group_send(mut anchor, 'txn-push', '[txn-push group="${anchor.group}" tenant="${anchor.tenant}" txn="${t.id}"]')
			if is_err_value(p) || !p.is_element() || p.element().attr('status') != 'committed' {
				return 'committed' // the next pusher resolves it
			}
			status = 'committed'
			ts = p.element().attr('ts')
		} else if !render_canonical(r).contains('already aborted') {
			return 'unknown' // not written: the record's own recovery decides
		}
	}
	for k := groups.len - 1; k >= 0; k-- {
		mut j := jrn_txn_group_journal(groups[k]) or { continue }
		jrn_group_send(mut j, 'txn-resolve', '[txn-resolve group="${j.group}" tenant="${j.tenant}" txn="${t.id}" status=${status} ts="${ts}"]')
	}
	return status
}

// jrn_txn_backoff waits before a transaction runs again — after pushing the
// transaction a push refusal names — a randomized time that grows with the
// attempts.
fn jrn_txn_backoff(handles []cx.Node, at cx.Node, refusal cx.Node, attempt int) {
	if render_canonical(refusal).contains('reason=push') {
		mut js := []&Journal{}
		for h in handles {
			js << jrn_txn_group_journal(h) or { continue }
		}
		if origin := jrn_txn_group_journal(at) {
			jrn_txn_push(js, origin, refusal)
		}
	}
	n := (crand.read(1) or { [u8(0)] })[0]
	cap := if attempt < 6 { 5 << attempt } else { 320 }
	time.sleep(i64(1 + int(n) % cap) * time.millisecond)
}

// jrn_txn_field reads `name=<value>` out of a refusal's message.
fn jrn_txn_field(msg string, name string) string {
	if !msg.contains(' ${name}=') {
		return ''
	}
	return msg.all_after(' ${name}=').all_before(' ').all_before(':').all_before('"').all_before("'")
}

// jrn_txn_journal_of answers a journal of `group` among `js`, else a route
// to it through the first one's daemons (a group the daemons hold beside
// the journal's own answers there; one they do not hold refuses CXER5061).
fn jrn_txn_journal_of(js []&Journal, group string) ?&Journal {
	for j in js {
		if j.group == group {
			return j
		}
	}
	if js.len == 0 {
		return none
	}
	return &Journal{
		...*js[0]
		group:      group
		group_lead: ''
	}
}

// the staging timestamp's lead over the transaction's timestamp (§5.3
// Commit in one round trip): at most 0.2 x max-offset
const jrn_txn_stage_lead = i64(20_000_000)

// jrn_txn_stage answers S (§5.3 Commit in one round trip): T plus the lead,
// or, when an owed resolution the intents carry was committed at or above
// that, the least step above the highest of them (one microsecond of wall):
// each intent is stamped above the resolutions it carries, so an S at or
// below one of them would put every intent above S. While the leaseholder's
// HLC runs ahead of the wall clock (a new lease's floor), T's wall stays put
// and S would repeat the previous transaction's; a step, not another lead,
// keeps back-to-back commits from walking the clock ahead of real time.
fn jrn_txn_stage(ts GrpHlc, wall i64, owed []string) GrpHlc {
	// the lead is over the leaseholder's wall clock, not over T: T has taken
	// in every earlier S through the owed resolutions' stamps, and a lead
	// over T would walk S ahead by the lead per transaction
	w := if wall > 0 { wall } else { ts.wall }
	mut s := GrpHlc{
		wall: w + jrn_txn_stage_lead
	}
	if !ts.less(s) {
		s = GrpHlc{
			wall: ts.wall + 1000
		}
	}
	for o in owed {
		c := grp_hlc_parse(o.all_after(' ts="').all_before('"')) or { continue }
		if !c.less(s) {
			s = GrpHlc{
				wall: c.wall + 1000
			}
		}
	}
	return s
}

// JrnOwed — a resolution a committed transaction owes one group (§5.3 What
// the coordinator owes): `text` is the [owed …] item each request to the
// group carries until the resolution's own answer comes back
@[heap]
struct JrnOwed {
	text string
	// what must land first (a [forget …]: the anchor's resolution)
	after &JrnOwed = unsafe { nil }
	// carried only, else sent at the process's exit (a [forget …]); `req`
	// through `j` then
	lazy bool
	req  string
	j    &Journal = unsafe { nil }
mut:
	mu     &sync.Mutex = sync.new_mutex()
	done   bool // landed, or given up
	landed bool // its entry applied (the anchor: the record is committed)
	// the requests carrying it that are not yet answered (§5.3: while one
	// is, it is not also sent on its own)
	carriers int
}

// carry counts one more request carrying the item, from its send
fn (mut o JrnOwed) carry() {
	o.mu.@lock()
	o.carriers++
	o.mu.unlock()
}

// release counts a carrying request answered (or refused, or lost)
fn (mut o JrnOwed) release() {
	o.mu.@lock()
	if o.carriers > 0 {
		o.carriers--
	}
	o.mu.unlock()
}

// carried answers whether a request carrying the item is in flight
fn (mut o JrnOwed) carried() bool {
	o.mu.@lock()
	c := o.carriers > 0
	o.mu.unlock()
	return c
}

fn (mut o JrnOwed) is_done() bool {
	o.mu.@lock()
	d := o.done
	o.mu.unlock()
	return d
}

fn (mut o JrnOwed) state() (bool, bool) {
	o.mu.@lock()
	d, l := o.done, o.landed
	o.mu.unlock()
	return d, l
}

fn (mut o JrnOwed) finish(landed bool) {
	o.mu.@lock()
	o.done = true
	o.landed = o.landed || landed
	o.mu.unlock()
}

// may_go answers whether the item may be sent or carried now: once what it
// waits for has landed
fn (o &JrnOwed) may_go() bool {
	if o.after == unsafe { nil } {
		return true
	}
	mut a := unsafe { o.after }
	_, l := a.state()
	return l
}

// blocked answers whether the item can never go: what it waits for gave up
// without landing (a recovery then resolves the transaction, dropping the note)
fn (o &JrnOwed) blocked() bool {
	if o.after == unsafe { nil } {
		return false
	}
	mut a := unsafe { o.after }
	d, l := a.state()
	return d && !l
}

// the wait before an owed resolution is sent on its own: a request to its
// group within it carries it instead, and saves the group an entry (sent on
// its own, it goes through a session of its own: jrn_group_own)
const jrn_owed_delay = 10 * time.millisecond

// jrn_owed_settle marks the owed resolutions a request carried as landed,
// once that request was answered (its entry applied them first); a refused
// or lost request leaves them owed, carried by it no more
fn jrn_owed_settle(carried []&JrnOwed, r cx.Node) {
	if is_err_value(r) || !r.is_element() {
		jrn_owed_release(carried)
		return
	}
	for o in carried {
		mut m := unsafe { o }
		m.finish(true)
		m.release()
	}
}

// jrn_owed_release: the request that carried these is answered without
// landing them (refused, or lost); they stay owed
fn jrn_owed_release(carried []&JrnOwed) {
	for o in carried {
		mut m := unsafe { o }
		m.release()
	}
}

// jrn_owed_alone waits while a request carrying the item is in flight and
// answers whether it must be sent on its own: false once it landed (a
// carrier's answer), true once nothing carries it and it has not landed
// (none did within the owed delay, or its carrier was refused or lost), or
// at the deadline (a resolution sent twice applies once)
fn jrn_owed_alone(o &JrnOwed, deadline time.Time) bool {
	mut w := unsafe { o }
	for {
		if w.is_done() {
			return false
		}
		if !w.carried() || time.now() > deadline {
			return true
		}
		time.sleep(500 * time.microsecond)
	}
	return true
}

// jrn_txn_owe sends an owed resolution that no request carried within the
// owed delay; answered, it is owed no more
fn jrn_txn_owe(j &Journal, req string, o &JrnOwed) {
	time.sleep(jrn_owed_delay)
	mut w := unsafe { o }
	deadline := time.now().add(grp_client_deadline)
	for !w.may_go() {
		if w.blocked() || time.now() > deadline {
			w.finish(false)
			return
		}
		time.sleep(500 * time.microsecond)
	}
	// carried by a request in flight, it waits for that request's answer: a
	// copy sent alone as well is one more entry and one more flush on every
	// voter, ahead of the next transaction's intents (§5.3)
	if !jrn_owed_alone(w, deadline) {
		return
	}
	// answered or refused within the client deadline, it is owed no more: a
	// resolution that never landed leaves a staging record whose intents are
	// all held, which the next pusher resolves (Recovery)
	mut jm := unsafe { j }
	r := jrn_group_send_on(mut jm, 'txn-resolve', req, true)
	w.finish((!is_err_value(r) && r.is_element()) || render_canonical(r).contains('already committed'))
}

fn jrn_owed_track(o &JrnOwed) {
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	mut reg := jrn_txn_reg()
	mut keep := []&JrnOwed{}
	for x in reg.owed {
		mut m := unsafe { x }
		if !m.is_done() {
			keep << x
		}
	}
	keep << o
	reg.owed = keep
	if !reg.hooked {
		reg.hooked = true
		at_exit(jrn_owed_drain) or {}
	}
	l.unlock()
}

// jrn_owed_drain waits, at the process's exit, for its owed resolutions
// (within the client deadline)
fn jrn_owed_drain() {
	deadline := time.now().add(grp_client_deadline)
	for time.now() < deadline {
		// a [forget …] no request carried goes on its own once it may
		mut l0 := unsafe { g_jrn_txn_lock }
		l0.@lock()
		mut lazy := []&JrnOwed{}
		for x in jrn_txn_reg().owed {
			mut m := unsafe { x }
			if m.lazy && !m.is_done() {
				if m.blocked() {
					m.finish(false)
				} else if m.may_go() {
					lazy << x
				}
			}
		}
		l0.unlock()
		for x in lazy {
			mut m := unsafe { x }
			r := jrn_txn_send(m.j, 'txn-resolve', m.req)
			m.finish(!is_err_value(r))
		}
		mut l := unsafe { g_jrn_txn_lock }
		l.@lock()
		reg := jrn_txn_reg()
		mut open := false
		for x in reg.owed {
			mut m := unsafe { x }
			if !m.is_done() {
				open = true
				break
			}
		}
		l.unlock()
		if !open {
			return
		}
		time.sleep(500 * time.microsecond)
	}
}

// jrn_owed_carry answers the [owed …] items a request to the handle's group
// carries (a trailing space after them) and the owed resolutions they are
fn jrn_owed_carry(mut j Journal) (string, []&JrnOwed) {
	if j.owed.len == 0 {
		return '', []&JrnOwed{}
	}
	mut keep := []&JrnOwed{}
	mut ready := []&JrnOwed{}
	for o in j.owed {
		mut m := unsafe { o }
		if m.is_done() {
			continue
		}
		keep << o
		if m.may_go() {
			ready << o
		}
	}
	for o in ready {
		mut m := unsafe { o }
		m.carry()
	}
	j.owed = keep
	if ready.len == 0 {
		return '', ready
	}
	return ready.map(it.text).join(' ') + ' ', ready
}

// jrn_owed_open answers whether the handle still owes its group a
// resolution, dropping the answered ones
fn jrn_owed_open(mut j Journal) bool {
	mut keep := []&JrnOwed{}
	mut open := false
	for o in j.owed {
		mut m := unsafe { o }
		if !m.is_done() {
			keep << o
			if !m.lazy {
				open = true
			}
		}
	}
	j.owed = keep
	return open
}

// jrn_owed_wait waits (within the client deadline) until the resolutions the
// handle owes its group are answered: a read sees its own commits
fn jrn_owed_wait(mut j Journal) {
	if j.owed.len == 0 {
		return
	}
	deadline := time.now().add(grp_client_deadline)
	for jrn_owed_open(mut j) && time.now() < deadline {
		time.sleep(500 * time.microsecond)
	}
}

// jrn_txn_send sends `req` (a txn-* verb) through journal `j`.
fn jrn_txn_send(j &Journal, verb string, req string) cx.Node {
	mut m := unsafe { j }
	return jrn_group_send(mut m, verb, req)
}

// jrn_txn_push pushes the transaction a push refusal names (§5.3 Conflicts
// and Recovery), through the journals it can reach: at its anchor group,
// txn-push answers its record. A final record's intent on the refusing
// group (`origin`) is resolved with its status, with every other intent the
// record lists and the anchor's last. An expired staging record is
// recovered: committed when every intent it lists is held at a stamp no
// higher than its timestamp (txn-check at each intent's group), else
// aborted; then the intents of every group it can reach are resolved, the
// anchor's (with the record) last.
pub fn jrn_txn_push(js []&Journal, origin &Journal, refusal cx.Node) {
	msg := render_canonical(refusal)
	txn := jrn_txn_field(msg, 'txn')
	anchor_group := jrn_txn_field(msg, 'anchor')
	if txn == '' || anchor_group == '' {
		return
	}
	anchor := jrn_txn_journal_of(js, anchor_group) or { return }
	r := jrn_txn_send(anchor, 'txn-push', '[txn-push group="${anchor.group}" tenant="${anchor.tenant}" txn="${txn}" intent-ts="${jrn_txn_field(msg,
		'ts')}"]')
	if is_err_value(r) || !r.is_element() {
		return
	}
	re := r.element()
	mut status := re.attr('status')
	ts := re.attr('ts')
	if status == 'staging' && re.attr('expired') == 'true' {
		mut held := true
		for it in re.items {
			if !it.is_element() {
				continue
			}
			ie := it.element()
			ij := jrn_txn_journal_of(js, ie.attr('group')) or {
				return // a group it cannot ask: the next pusher decides
			}
			c := jrn_txn_send(ij, 'txn-check', '[txn-check group="${ij.group}" tenant="${ij.tenant}" txn="${txn}" stream="${ie.attr('stream')}" ts="${ts}"]')
			if is_err_value(c) || !c.is_element() {
				return
			}
			if c.element().attr('held') != 'true' {
				held = false
				break
			}
		}
		decided := if held { 'committed' } else { 'aborted' }
		d := jrn_txn_send(anchor, 'txn-record', '[txn-record group="${anchor.group}" tenant="${anchor.tenant}" txn="${txn}" status=${decided} ts="${ts}"]')
		if is_err_value(d) {
			m := render_canonical(d)
			status = if m.contains('already committed') {
				'committed'
			} else if m.contains('already aborted') {
				'aborted'
			} else {
				return
			}
		} else {
			status = decided
		}
		for it in re.items {
			if it.is_element() {
				if ij := jrn_txn_journal_of(js, it.element().attr('group')) {
					if ij.group != anchor.group {
						jrn_txn_send(ij, 'txn-resolve', '[txn-resolve group="${ij.group}" tenant="${ij.tenant}" txn="${txn}" status=${status} ts="${ts}"]')
					}
				}
			}
		}
		jrn_txn_send(anchor, 'txn-resolve', '[txn-resolve group="${anchor.group}" tenant="${anchor.tenant}" txn="${txn}" status=${status} ts="${ts}"]')
		return
	}
	if status in ['committed', 'aborted'] {
		// a final record: its intents in every group this client reaches, the
		// one it met among them, the anchor's (with the record) last — so a
		// coordinator that died after its final write leaves no intent behind
		// in a group no one meets again (§5.3)
		mut done := []string{}
		for it in re.items {
			if it.is_element() {
				if ij := jrn_txn_journal_of(js, it.element().attr('group')) {
					if ij.group != anchor.group && ij.group !in done {
						jrn_txn_send(ij, 'txn-resolve', '[txn-resolve group="${ij.group}" tenant="${ij.tenant}" txn="${txn}" status=${status} ts="${ts}"]')
						done << ij.group
					}
				}
			}
		}
		if origin.group != anchor.group && origin.group !in done {
			jrn_txn_send(origin, 'txn-resolve', '[txn-resolve group="${origin.group}" tenant="${origin.tenant}" txn="${txn}" status=${status} ts="${ts}"]')
		}
		jrn_txn_send(anchor, 'txn-resolve', '[txn-resolve group="${anchor.group}" tenant="${anchor.tenant}" txn="${txn}" status=${status} ts="${ts}"]')
	}
}
