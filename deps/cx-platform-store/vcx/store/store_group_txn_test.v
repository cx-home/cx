module store

import code { caps_set_all, render_canonical }
import cx
import time
import os
import cxstore

// store_group_txn_test.v — what a group applies for a transaction
// (cx-platform-store#18 window 9 slice 2; distributed_store.md §5.3): intents,
// the record, the resolution, the stamps, and the leaseholder's read at T;
// and the steps of an ownership move (window 10 slice 2, §5.4).
// The entries go through GroupServe.apply as the drainer applies them, on a
// mem:// journal; the wire and the client run in the three-daemon test.

struct TxNull {}

fn (mut n TxNull) send(to u32, payload []u8) {}

@[heap]
struct TxDisk {
mut:
	data []u8
}

fn (mut d TxDisk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d TxDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d TxDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d TxDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d TxDisk) close() {}

struct TxRig {
mut:
	gs    &GroupServe = unsafe { nil }
	index u64
}

fn tx_rig() TxRig {
	return tx_rig_of(['g'])
}

// tx_rig_of — a daemon voting in `groups`, each replicating tenant t on the
// daemon's one store
fn tx_rig_of(groups []string) TxRig {
	mut h := group_host_open_on(1, &TxDisk{}, GrpCfg{}, TxNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('mem://', '', '', false, true, map[string]string{})
	mut gs := &GroupServe{
		host: h
	}
	for g in groups {
		h.add_group_at(g, [u32(1)], 0, 0)
		gs.journals[g] = &GroupJournal{
			group:  g
			tenant: 't'
			local:  local
		}
	}
	return TxRig{
		gs: gs
	}
}

fn tx_ts(w i64) GrpHlc {
	return GrpHlc{
		wall: w
	}
}

fn tx_attr(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
		cx.mk_entry('authority', cx.mk_string('test')), cx.mk_entry('stream', cx.mk_string(stream))])
}

fn tx_event(text string) cx.Node {
	d := cx.parse(text) or { panic('parse') }
	return d.elements[0]
}

// apply runs one entry stamped `st` through the group's apply
fn (mut r TxRig) apply(st GrpHlc, text string) string {
	return r.apply_in('g', st, text)
}

fn (mut r TxRig) apply_in(group string, st GrpHlc, text string) string {
	r.index++
	mut gs := r.gs
	return gs.apply(group, GrpEntry{
		term:  1
		index: r.index
		kind:  .data
		data:  grp_stamp_data(st, text.bytes())
	})
}

fn tx_append(stream string, ev string) string {
	return '[journal-append group=g tenant=t [event::bytes 0x${sxj_image(tx_event(ev))}] [attribution::bytes 0x${sxj_image(tx_attr(stream))}]]'
}

fn tx_intent(txn string, stream string, ev string) string {
	return '[txn-intent group=g txn=${txn} anchor=g n=${u64((ev + stream).hash()) % 1000000} [event::bytes 0x${sxj_image(tx_event(ev))}] [attribution::bytes 0x${sxj_image(tx_attr(stream))}]]'
}

fn (mut r TxRig) ms() &MemStore {
	mut gs := r.gs
	mut gj := gs.journals['g'] or { panic('no g') }
	h := gj.attach() or { panic(err) }
	j, _, _ := jrn_get_open(h)
	return store_lookup(j.store_id) or { panic('no store') }
}

fn (mut r TxRig) head(stream string) i64 {
	mut gs := r.gs
	return gs.stream_head('g', stream)
}

fn (mut r TxRig) read(stream string, txn string, t GrpHlc) string {
	return r.read_in('g', stream, txn, t)
}

fn (mut r TxRig) read_in(group string, stream string, txn string, t GrpHlc) string {
	mut gs := r.gs
	gs.host.set_max_offset(100)
	return render_canonical(gs.txn_read(group, cx.Element{
		name:  'txn-read'
		attrs: [cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}, cx.Attribute{
			name:  'txn'
			value: cx.sv_of(txn)
		}, cx.Attribute{
			name:  'ts'
			value: cx.sv_of(t.str())
		}]
	}))
}

// §5.3 Intents, the record and the resolution: an intent holds its stream
// (no plain append, no other transaction's intent); a committed resolution
// applies the appends at the commit timestamp and drops the intents and the
// record; an aborted one drops them and appends nothing.
fn test_a_transaction_commits_its_intents_at_its_timestamp() {
	mut r := tx_rig()
	assert r.apply(tx_ts(10), tx_append('a', '[open]')).contains('[entry'), 'a plain append'
	i1 := r.apply(tx_ts(20), tx_intent('T1', 'a', '[debit amount=5]'))
	assert i1.contains('txn-intent-ok') && i1.contains('20.0'), i1
	i2 := r.apply(tx_ts(21), tx_intent('T1', 'b', '[credit amount=5]'))
	assert i2.contains('txn-intent-ok'), i2
	// an intent resent (its answer lost) is applied once
	i3 := r.apply(tx_ts(21), tx_intent('T1', 'b', '[credit amount=5]'))
	assert i3.contains('txn-intent-ok'), i3
	assert r.apply(tx_ts(22), tx_intent('T2', 'a', '[debit amount=1]')).contains('reason=push'), 'another transaction waits'
	assert r.apply(tx_ts(23), tx_append('a', '[late]')).contains('CXER5064'), 'a plain append waits'
	assert r.head('a') == 1 && r.head('b') == 0, 'nothing applied yet'
	rec := r.apply(tx_ts(24), '[txn-record group=g txn=T1 status=staging ts="21.0" [intent group=g stream=a ts="20.0"] [intent group=g stream=b ts="21.0"]]')
	assert rec.contains('txn-record-ok') && rec.contains('staging'), rec
	assert r.apply(tx_ts(25), '[txn-record group=g txn=T1 status=committed ts="21.0"]').contains('committed')
	assert r.apply(tx_ts(26), '[txn-record group=g txn=T1 status=aborted ts="21.0"]').contains('CXER5065'), 'a final record stays'
	res := r.apply(tx_ts(27), '[txn-resolve group=g txn=T1 status=committed ts="21.0"]')
	assert res.contains('txn-resolve-ok') && res.contains('debit') && res.contains('credit'), res
	assert r.head('a') == 2 && r.head('b') == 1, 'both appends applied'
	ms := r.ms()
	sa := 'a'.bytes().hex()
	assert (store_alias(ms, '${grp_hlcs_alias}g/${sa}/2') or { '' }) == '21.0', 'the append carries the commit timestamp'
	assert !store_has_alias(ms, '${grp_intent_alias}g/${sa}'), 'the intents dropped'
	// the record keeps its final status, its intent list gone
	assert (store_alias(ms, '${grp_txn_alias}g/T1') or { '' }).fields().len == 3
		&& (store_alias(ms, '${grp_txn_alias}g/T1') or { '' }).starts_with('committed 21.0 '), 'the record keeps its final status'
	assert r.apply(tx_ts(28), tx_append('a', '[after]')).contains('[entry'), 'the stream takes appends again'
	// an aborted transaction appends nothing
	assert r.apply(tx_ts(30), tx_intent('T3', 'c', '[x]')).contains('txn-intent-ok')
	ab := r.apply(tx_ts(31), '[txn-resolve group=g txn=T3 status=aborted ts="30.0"]')
	assert ab.contains('txn-resolve-ok') && ab.contains('aborted'), ab
	assert r.head('c') == 0 && !store_has_alias(r.ms(), '${grp_intent_alias}g/${'c'.bytes().hex()}')
	assert r.apply(tx_ts(32), tx_intent('T3b', 'c', '[y]')).contains('txn-intent-ok'), 'the stream is free'
}

// §5.3 Reads at T: the last seq stamped at or below T; another transaction's
// intent within T + max-offset pushes; an entry in (T, T + max-offset] is
// uncertain and restarts the read at its stamp; the read marks the timestamp
// cache, so a later write is stamped above it.
fn test_a_read_at_t_sees_its_prefix_and_refuses_the_uncertain() {
	mut r := tx_rig()
	r.apply(tx_ts(1000), tx_append('s', '[e1]'))
	r.apply(tx_ts(2000), tx_append('s', '[e2]'))
	r.apply(tx_ts(3000), tx_append('s', '[e3]'))
	assert r.read('s', 'R', tx_ts(5000)).contains('seq=3'), 'all of it'
	assert r.read('s', 'R', tx_ts(2500)).contains('seq=2')
	u := r.read('s', 'R', tx_ts(2950))
	assert u.contains('reason=uncertainty') && u.contains('3000.0'), u
	assert r.read('s', 'R', tx_ts(500)).contains('seq=0'), 'before every entry'
	r.apply(tx_ts(4000), tx_intent('W', 's', '[e4]'))
	assert r.read('s', 'R', tx_ts(3950)).contains('reason=push'), 'an intent within the uncertainty limit'
	assert r.read('s', 'W', tx_ts(3950)).contains('seq=3'), 'its own intent does not push it'
	assert r.read('s', 'R', tx_ts(3800)).contains('seq=3'), 'an intent above the limit is in the future'
	gs := r.gs
	assert (gs.tsc['g/${'s'.bytes().hex()}'] or { GrpHlc{} }) == tx_ts(5000), 'the timestamp cache holds the highest read'
}

@[heap]
struct TxOff {
mut:
	v i64
}

// a wall clock the test moves: the system's plus `o.v`
struct TxClock {
	o &TxOff
}

fn (c TxClock) wall() i64 {
	return time.now().unix_nano() + c.o.v
}

// tx_live — a one-voter group whose host runs (its threads), applying
// through the GroupServe: proposals commit and apply as on a daemon
fn tx_live() (&GroupServe, &TxOff) {
	mut gs := &GroupServe{}
	local := store_open_impl('mem://', '', '', false, true, map[string]string{})
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	mut gsr := gs
	apply := fn [mut gsr] (group string, e GrpEntry) string {
		return gsr.apply(group, e)
	}
	mut h := group_host_open_on(1, &TxDisk{}, GrpCfg{}, TxNull{}, apply, 1) or { panic(err) }
	off := &TxOff{}
	h.set_clock(TxClock{
		o: off
	})
	h.add_group('g', [u32(1)], 0)
	gs.host = h
	h.quiet = true
	h.start()
	for _ in 0 .. 300 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	return gs, off
}

fn tx_el(name string, attrs map[string]string) cx.Element {
	mut a := []cx.Attribute{}
	for k, v in attrs {
		a << cx.Attribute{
			name:  k
			value: cx.sv_of(v)
		}
	}
	return cx.Element{
		name:  name
		attrs: a
	}
}

fn tx_propose(mut gs GroupServe, text string) string {
	return gs.host.propose_stamped('g', text.bytes(), 5 * time.second, GrpHlc{}) or {
		panic('propose: ${err}')
	}
}

// §5.3 Conflicts and Recovery at the anchor: a live pending record is
// waited out; once its heartbeat is older than two seconds a push aborts it,
// as it does a transaction with no record whose intent is that old; an
// expired staging record answers with its intents for the pusher to check;
// a final record answers itself.
fn test_a_push_aborts_an_abandoned_transaction_and_hands_over_a_staging_one() {
	mut gs, mut off := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	tx_propose(mut gs, '[txn-record group=g txn=P status=pending ts="1.0"]')
	live := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'P'
	})))
	assert live.contains('pending') && live.contains("expired='false'"), live
	off.v = 5_000_000_000 // five seconds on: the heartbeat has expired
	gone := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'P'
	})))
	assert gone.contains('aborted'), gone
	assert render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'P'
	}))).contains('aborted'), 'the abort stands'
	stale := gs.host.hlc_now()
	off.v = 10_000_000_000
	none_yet := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn':       'N'
		'intent-ts': stale.str()
	})))
	assert none_yet.contains('aborted'), 'no record and an old intent: aborted (${none_yet})'
	r := tx_propose(mut gs, '[txn-record group=g txn=N status=pending ts="1.0"]')
	assert r.contains('CXER5065'), 'the aborted transaction cannot start its record: ${r}'
	tx_propose(mut gs, '[txn-record group=g txn=S status=pending ts="1.0"]')
	tx_propose(mut gs, '[txn-record group=g txn=S status=staging ts="9.0" [intent group=g stream=a ts="8.0"] [intent group=h stream=b ts="9.0"]]')
	off.v = 20_000_000_000
	stg := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'S'
	})))
	assert stg.contains('staging') && stg.contains("expired='true'") && stg.contains('group=h'), stg
	tx_propose(mut gs, '[txn-record group=g txn=S status=committed ts="9.0"]')
	fin := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'S'
	})))
	// the final record keeps the staging record's intents, so a pusher that
	// meets one resolves every group's
	assert fin.contains('committed') && fin.contains('group=h') && fin.contains('group=g'), fin
}

// §5.3 Commit: an aborted transaction's record, resolved at its anchor, keeps
// its final status: its coordinator, back after a pusher aborted it, cannot
// write it staging (and then committed) again
fn test_a_resolved_record_keeps_its_final_status() {
	mut gs, mut off := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	tx_propose(mut gs, '[txn-record group=g txn=Q status=pending ts="1.0"]')
	off.v = 5_000_000_000
	gone := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'Q'
	})))
	assert gone.contains('aborted'), gone
	tx_propose(mut gs, '[txn-resolve group=g txn=Q status=aborted ts="1.0"]')
	again := tx_propose(mut gs, '[txn-record group=g txn=Q status=staging ts="9.0" [intent group=g stream=a ts="8.0"]]')
	assert again.contains('CXER5065') && again.contains('already aborted'), 'a resolved abort stands: ${again}'
	still := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'Q'
	})))
	assert still.contains('aborted') && !still.contains('[intent'), still
}

// §5.3 Recovery at an intent's group: txn-check answers whether the
// transaction's intent is held at a stamp at or below ts=, after raising the
// stream's timestamp cache above it.
fn test_a_check_answers_whether_an_intent_is_held_below_the_record() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	r := tx_propose(mut gs, tx_intent('C', 'acct', '[debit n=1]'))
	assert r.contains('txn-intent-ok'), r
	st := grp_hlc_parse(r.all_after('ts=').trim('"\' ]').all_before(']').all_before('"').all_before("'")) or {
		panic('no stamp in ${r}')
	}
	above := GrpHlc{
		wall: st.wall + 1
	}
	below := GrpHlc{
		wall: st.wall - 1
	}
	yes := render_canonical(gs.txn_check('g', tx_el('txn-check', {
		'txn':    'C'
		'stream': 'acct'
		'ts':     above.str()
	})))
	assert yes.contains("held='true'"), yes
	no := render_canonical(gs.txn_check('g', tx_el('txn-check', {
		'txn':    'C'
		'stream': 'acct'
		'ts':     below.str()
	})))
	assert no.contains("held='false'"), no
	other := render_canonical(gs.txn_check('g', tx_el('txn-check', {
		'txn':    'D'
		'stream': 'acct'
		'ts':     above.str()
	})))
	assert other.contains("held='false'"), 'another transaction holds nothing here'
	assert !(gs.tsc['g/${'acct'.bytes().hex()}'] or { GrpHlc{} }).less(above), 'the timestamp cache is above the check'
}

// tx_has — whether the rendering carries attribute k=v, however quoted
fn tx_has(s string, k string, v string) bool {
	return s.contains('${k}=${v} ') || s.contains('${k}=${v}]') || s.contains("${k}='${v}'")
		|| s.contains('${k}="${v}"')
}

// an append to `group` with request id `rid` and, when `pos` is not '', an
// expect-pos
fn tx_append_in(group string, stream string, ev string, rid string, pos string) string {
	mut at := [cx.mk_entry('actor', cx.mk_string('alice')), cx.mk_entry('authority', cx.mk_string('test')),
		cx.mk_entry('stream', cx.mk_string(stream))]
	if pos != '' {
		at << cx.mk_entry('expect-pos', cx.mk_string(pos))
	}
	return '[journal-append group=${group} tenant=t rid=${rid} [event::bytes 0x${sxj_image(tx_event(ev))}] [attribution::bytes 0x${sxj_image(cx.mk_map(at))}]]'
}

// the stream's entries as `group`'s journal on this daemon reads them
fn (mut r TxRig) entries_in(group string, stream string) []cx.Node {
	mut gs := r.gs
	mut gj := gs.journals[group] or { panic('no ${group}') }
	h := gj.attach() or { panic(err) }
	res := journal_stdlib_builtin_op('journal-since', [h, cx.mk_int(1), store_str(stream)]) or {
		panic('since')
	}
	return grp_seq_items(res).filter(it.is_element() && it.element().name == 'entry')
}

fn tx_hashes(es []cx.Node) []string {
	return es.map(jrn_entry_attr(it.element(), 'seq') + ' ' + jrn_entry_attr(it.element(), 'hash'))
}

fn tx_ingest(from string, stream string, es []cx.Node, tail string) string {
	return '[move-ingest tenant=t stream=${stream} from=${from}${tail.all_before('|')} ${es.map(render_canonical(it)).join(' ')} ${tail.all_after('|')}]'
}

// distributed_store.md §5.4 Ownership move, as the groups apply it. The
// source daemon (group g alone) takes four appends to `a`: the second with
// expect-pos 1, the third with expect-pos 1 again (refused, the head being
// 2). A daemon voting in g and the target g2 over one store has applied only
// the first when g2's ingest lands all three entries there: g's apply then
// goes on from its own head — the same entries, hash for hash, and the same
// refusal — while the stream's head stays at 3. The freeze answers the head,
// the newest stamp and the request ids of the three entries; after it g
// refuses the aggregate's appends and intents CXER5066 naming g2, answers a
// retry of an applied request id with its entry, and takes other streams.
// The tail carries the ids and the stamp to g2: a retry there answers the
// entry, a new append continues the chain, a read below the stamp is too
// old. A freeze waits out a transaction's intent (CXER5064 reason=push). A
// move back ingests into g, whose thaw lets it append again; an ingest that
// differs from the chain refuses CXER5050.
fn test_a_move_keeps_each_group_on_its_own_chain_and_carries_ids_and_stamps() {
	mut src := tx_rig_of(['g'])
	r1 := src.apply_in('g', tx_ts(100), tx_append_in('g', 'a', '[e1]', 'r1', ''))
	r2 := src.apply_in('g', tx_ts(200), tx_append_in('g', 'a', '[e2]', 'r2', '1'))
	r3 := src.apply_in('g', tx_ts(300), tx_append_in('g', 'a', '[e3]', 'r3', '1'))
	r4 := src.apply_in('g', tx_ts(400), tx_append_in('g', 'a', '[e4]', 'r4', ''))
	assert r1.contains('[entry') && r2.contains('[entry') && r4.contains('[entry'), '${r1}\n${r2}\n${r4}'
	assert !r3.contains('[entry'), 'expect-pos 1 at head 2 refuses: ${r3}'
	es := src.entries_in('g', 'a')
	assert es.len == 3
	// the daemon voting in both groups: g has applied the first append only
	mut d := tx_rig_of(['g', 'g2'])
	assert d.apply_in('g', tx_ts(100), tx_append_in('g', 'a', '[e1]', 'r1', '')) == r1
	ing := d.apply_in('g2', tx_ts(150), tx_ingest('g', 'a', es, '|'))
	assert !ing.contains('cx-err'), ing
	assert tx_hashes(d.entries_in('g2', 'a')) == tx_hashes(es), 'the ingest lands the chain byte for byte'
	// g goes on from its own head: the same answers as on the source
	assert d.apply_in('g', tx_ts(200), tx_append_in('g', 'a', '[e2]', 'r2', '1')) == r2
	assert d.apply_in('g', tx_ts(300), tx_append_in('g', 'a', '[e3]', 'r3', '1')) == r3
	assert d.apply_in('g', tx_ts(400), tx_append_in('g', 'a', '[e4]', 'r4', '')) == r4
	assert tx_hashes(d.entries_in('g', 'a')) == tx_hashes(es), 'one chain, head 3'
	assert !store_has_alias(d.ms(), grp_lag_key('g', 'a')), 'g has caught up'
	// the freeze, in g's log
	fr := d.apply_in('g', tx_ts(500), '[move-freeze tenant=t stream=a to=g2]')
	assert fr.contains('move-frozen') && tx_has(fr, 'seq', '3') && fr.contains(jrn_entry_attr(es[2].element(),
		'hash')), fr
	assert tx_has(fr, 'stamp', '400.0'), fr
	for rid in ['r1', 'r2', 'r4'] {
		assert tx_has(fr, 'id', rid), 'the freeze answers request id ${rid}: ${fr}'
	}
	assert !tx_has(fr, 'id', 'r3'), 'a refused append has no request id'
	x := d.apply_in('g', tx_ts(510), tx_append_in('g', 'a', '[e5]', 'r5', ''))
	assert x.contains('CXER5066') && x.contains('g2'), x
	assert d.apply_in('g', tx_ts(520), tx_intent('T9', 'a', '[e5]')).contains('CXER5066'), 'no intent on a frozen aggregate'
	h2 := jrn_entry_attr(es[1].element(), 'hash')
	again := d.apply_in('g', tx_ts(530), tx_append_in('g', 'a', '[e2]', 'r2', '1'))
	assert tx_has(again, 'seq', '2') && again.contains(h2), 'a retry of an applied request id answers its entry: ${again}'
	assert d.apply_in('g', tx_ts(540), tx_append_in('g', 'b', '[b1]', 'b1', '')).contains('[entry'), 'other streams append'
	// the tail carries the ids and the stamp
	frd := (cx.parse(fr) or { panic('frozen') }).elements[0].element()
	mut items := ''
	for it in frd.items {
		items += ' ' + render_canonical(it)
	}
	tl := d.apply_in('g2', tx_ts(600), tx_ingest('g', 'a', []cx.Node{}, ' stamp="${frd.attr('stamp')}"|${items}'))
	assert !tl.contains('cx-err'), tl
	at2 := d.apply_in('g2', tx_ts(610), tx_append_in('g2', 'a', '[e2]', 'r2', '1'))
	assert tx_has(at2, 'seq', '2') && at2.contains(h2), 'the retry answers its entry at the target: ${at2}'
	n5 := d.apply_in('g2', tx_ts(620), tx_append_in('g2', 'a', '[e5]', 'r5', ''))
	assert n5.contains('[entry') && tx_has(n5, 'seq', '4') && n5.contains(jrn_entry_attr(es[2].element(),
		'hash')), 'the chain continues at the target: ${n5}'
	old := d.read_in('g2', 'a', 'R', tx_ts(350))
	assert old.contains('reason=too-old'), 'a read below the source\'s stamp is too old: ${old}'
	// a freeze waits out an intent
	assert d.apply_in('g', tx_ts(700), tx_intent('T1', 'c', '[c1]')).contains('txn-intent-ok')
	assert d.apply_in('g', tx_ts(710), '[move-freeze tenant=t stream=c to=g2]').contains('reason=push')
	assert d.apply_in('g', tx_ts(720), '[txn-resolve group=g txn=T1 status=aborted ts="700.0"]').contains('txn-resolve-ok')
	assert d.apply_in('g', tx_ts(730), '[move-freeze tenant=t stream=c to=g2]').contains('move-frozen')
	// the move back: g ingests g2's chain, its thaw lets it append
	back := d.entries_in('g2', 'a')
	assert back.len == 4
	assert !d.apply_in('g', tx_ts(800), tx_ingest('g2', 'a', back, '|')).contains('cx-err')
	assert d.apply_in('g', tx_ts(810), '[move-thaw tenant=t stream=a]').contains('move-thawed')
	b6 := d.apply_in('g', tx_ts(820), tx_append_in('g', 'a', '[e6]', 'r6', ''))
	assert b6.contains('[entry') && tx_has(b6, 'seq', '5'), b6
	// an ingest that differs from the chain held refuses
	mut other := tx_rig_of(['g2'])
	other.apply_in('g2', tx_ts(100), tx_append_in('g2', 'a', '[not-e1]', 'z1', ''))
	dv := other.apply_in('g2', tx_ts(200), tx_ingest('g', 'a', es, '|'))
	assert dv.contains('CXER5050'), dv
}

// distributed_store.md §5.3 "Applying them" (and §5.2): a transaction's
// intents, records and resolutions, and an entry whose request id was applied
// before, apply as an append does: the entry's store writes and the group's
// applied index land in one store batch at durability none — the group log is
// their write-ahead log — so a commit's step costs no store flush.
fn test_every_applied_entry_flushes_its_store_batch_at_durability_none() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_txn_apply_none_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut r := tx_rig_on('file://${root}', ['g'])
	// the store's first write creates its files (their own flushes)
	assert r.apply(tx_ts(19), tx_append('w', '[warm]')).contains('[entry')
	steps := [
		tx_append('a', '[open]'),
		'[txn-record group=g txn=T1 status=pending ts="20.0"]',
		tx_intent('T1', 'a', '[debit amount=5]'),
		tx_intent('T1', 'b', '[credit amount=5]'),
		'[txn-record group=g txn=T1 status=staging ts="21.0" [intent group=g stream=a ts="21.0"] [intent group=g stream=b ts="21.0"]]',
		'[txn-record group=g txn=T1 status=committed ts="21.0"]',
		'[txn-resolve group=g txn=T1 status=committed ts="21.0"]',
		tx_intent('T2', 'c', '[x]'),
		'[txn-resolve group=g txn=T2 status=aborted ts="30.0"]',
	]
	for i, s in steps {
		n0 := tx_syncs()
		res := r.apply(tx_ts(20 + i), s)
		assert !res.contains('CXER'), 'step ${i} applies: ${res}'
		assert tx_syncs() == n0, 'step ${i} (${s.all_before(' ')}) made ${tx_syncs() - n0} device flushes, not none'
	}
	// a request id applied before answers its first entry; its batch (the
	// slots and the applied index) is at none as well
	rid := '[journal-append group=g tenant=t rid=R1 [event::bytes 0x${sxj_image(tx_event('[once]'))}] [attribution::bytes 0x${sxj_image(tx_attr('a'))}]]'
	first := r.apply(tx_ts(40), rid)
	assert first.contains('[entry'), first
	n0 := tx_syncs()
	again := r.apply(tx_ts(41), rid)
	assert again.contains('[entry'), again
	assert tx_syncs() == n0, 'a replayed request id made ${tx_syncs() - n0} device flushes, not none'
}

// tx_syncs — the device flushes this process has made (every level)
fn tx_syncs() u64 {
	return cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
}

// tx_rig_on — tx_rig_of on a store at `url` (a file:// root: a real flush)
fn tx_rig_on(url string, groups []string) TxRig {
	mut h := group_host_open_on(1, &TxDisk{}, GrpCfg{}, TxNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open ${url}') }
	mut gs := &GroupServe{
		host: h
	}
	for g in groups {
		h.add_group_at(g, [u32(1)], 0, 0)
		gs.journals[g] = &GroupJournal{
			group:  g
			tenant: 't'
			local:  local
		}
	}
	return TxRig{
		gs: gs
	}
}

// §5.3 Commit, a transaction that appends once in each group: no record
// before the intents; the commit at the anchor is one entry that writes the
// record committed at the commit timestamp and resolves the anchor's intent,
// the record listing the other groups' intents (a pusher that meets one
// resolves it); a record a pusher aborted first refuses the commit.
fn test_a_commit_at_the_anchor_writes_the_record_and_resolves_its_intent() {
	mut gs, mut off := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	i := tx_propose(mut gs, tx_intent('C', 'a', '[debit amount=3]'))
	assert i.contains('txn-intent-ok'), i
	its := (cx.parse(i) or { panic(err) }).elements[0].element().attr('ts')
	pre := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn':       'C'
		'intent-ts': its
	})))
	assert pre.contains('absent') || pre.contains('pending'), 'no record before the commit, and a live intent is not aborted: ${pre}'
	assert !pre.contains('aborted'), pre
	commit := '[txn-resolve group=g txn=C status=committed ts="${its}" commit=true [intent group=g stream=a ts="${its}"] [intent group=h stream=b ts="${its}"]]'
	c := tx_propose(mut gs, commit)
	assert c.contains('txn-resolve-ok') && c.contains('debit') && c.contains('[entry'), 'the anchor\'s append is answered with the commit: ${c}'
	assert gs.stream_head('g', 'a') == 1, 'the anchor\'s intent applied'
	ms := tx_live_ms(mut gs)
	assert !store_has_alias(ms, '${grp_intent_alias}g/${'a'.bytes().hex()}'), 'the anchor\'s intent dropped'
	fin := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'C'
	})))
	assert fin.contains('committed') && fin.contains('group=h') && !fin.contains('group=g'), 'the record is committed and lists the other group\'s intent: ${fin}'
	// sent again (its answer lost), it applies nothing twice
	again := tx_propose(mut gs, commit)
	assert again.contains('txn-resolve-ok') && !again.contains('debit'), again
	assert gs.stream_head('g', 'a') == 1
	// a commit only commits
	bad := tx_propose(mut gs, '[txn-resolve group=g txn=C status=aborted ts="${its}" commit=true]')
	assert bad.contains('CXER'), bad
	// a transaction a pusher aborted first: its commit is refused
	d := tx_propose(mut gs, tx_intent('D', 'c', '[x]'))
	assert d.contains('txn-intent-ok'), d
	off.v = 5_000_000_000
	ab := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn':       'D'
		'intent-ts': (cx.parse(d) or { panic(err) }).elements[0].element().attr('ts')
	})))
	assert ab.contains('aborted'), 'no record and an intent two seconds old: aborted (${ab})'
	late := tx_propose(mut gs, '[txn-resolve group=g txn=D status=committed ts="9.0" commit=true [intent group=g stream=c ts="9.0"]]')
	assert late.contains('CXER5065') && late.contains('already aborted'), 'the abort stands: ${late}'
	assert gs.stream_head('g', 'c') == 0, 'nothing applied'
}

fn tx_live_ms(mut gs GroupServe) &MemStore {
	mut gj := gs.journals['g'] or { panic('no g') }
	h := gj.attach() or { panic(err) }
	j, _, _ := jrn_get_open(h)
	return store_lookup(j.store_id) or { panic('no store') }
}

fn tx_intent_x(txn string, stream string, ev string, n int, extra string) string {
	return '[txn-intent group=g txn=${txn} anchor=g n=${n} ${extra} [event::bytes 0x${sxj_image(tx_event(ev))}] [attribution::bytes 0x${sxj_image(tx_attr(stream))}]]'
}

// the [entry …] items of an answer, each rendered
fn tx_entries(answer string) []string {
	d := cx.parse(answer) or { return [] }
	mut out := []string{}
	for it in d.elements[0].element().items {
		if it.is_element() && it.element().name == 'entry' {
			out << render_canonical(it)
		}
	}
	return out
}

fn tx_stage_at(mut gs GroupServe) GrpHlc {
	mut h := gs.host
	now := h.hlc_now()
	return GrpHlc{
		wall: now.wall + 20_000_000
	}
}

// §5.3 Commit in one round trip: the anchor's intent writes the record
// `staging` at S listing every group's intent, in the same entry; each
// intent's answer carries the entry its resolution will apply (no other
// append reaches a stream an intent holds, so the intent fixes the stream's
// next entry), at a stamp at or below S; a record a pusher aborted first
// refuses the anchor's intent.
fn test_an_anchor_intent_stages_the_record_and_answers_the_entry_its_resolution_applies() {
	mut gs, mut off := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	first := tx_propose(mut gs, tx_append('a', '[open]'))
	assert first.contains('[entry'), first
	s := tx_stage_at(mut gs)
	i := tx_propose(mut gs, tx_intent_x('S1', 'a', '[debit amount=3]', 0, 'stage="${s.str()}" [intent group=g stream=a] [intent group=h stream=b]'))
	assert i.contains('txn-intent-ok'), i
	ie := (cx.parse(i) or { panic(err) }).elements[0].element()
	its := grp_hlc_parse(ie.attr('ts')) or { panic('no ts: ${i}') }
	assert !s.less(its), 'the intent is held at or below S: ${its.str()} vs ${s.str()}'
	fixed := tx_entries(i)
	assert fixed.len == 1 && fixed[0].contains('debit') && fixed[0].contains('seq=2 '), 'the intent answers the entry it fixes, after the stream\'s first: ${i}'
	assert gs.stream_head('g', 'a') == 1, 'the intent is not applied'
	rec := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'S1'
	})))
	assert rec.contains('staging') && rec.contains(s.str()) && rec.contains('group=g stream=a')
		&& rec.contains('group=h stream=b'), 'the same entry staged the record at S listing every intent: ${rec}'
	// resolved (committed at S), the stream applies exactly the entry the
	// intent answered
	c := tx_propose(mut gs, '[txn-resolve group=g txn=S1 status=committed ts="${s.str()}" commit=true [intent group=g stream=a ts="${its.str()}"] [intent group=h stream=b ts="${its.str()}"]]')
	assert tx_entries(c) == fixed, 'the resolution applies the entry the intent fixed: ${c} vs ${fixed}'
	assert gs.stream_head('g', 'a') == 2
	// a transaction a pusher aborted first: its staging intent is refused
	d := tx_propose(mut gs, tx_intent('D', 'c', '[x]'))
	assert d.contains('txn-intent-ok'), d
	off.v = 5_000_000_000
	ab := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn':       'D'
		'intent-ts': (cx.parse(d) or { panic(err) }).elements[0].element().attr('ts')
	})))
	assert ab.contains('aborted'), ab
	late := tx_propose(mut gs, tx_intent_x('D', 'e', '[y]', 1, 'stage="${tx_stage_at(mut gs).str()}" [intent group=g stream=e]'))
	assert late.contains('CXER5065'), 'the abort stands: ${late}'
	ms := tx_live_ms(mut gs)
	assert !store_has_alias(ms, '${grp_intent_alias}g/${'e'.bytes().hex()}'), 'no intent left'
}

// §5.3 What the coordinator owes after the answer: a request that carries an
// owed resolution has it applied in the same entry, ahead of the request,
// when the intent it resolves is still held — so the next transaction's
// intent never meets its own coordinator's committed one; at the anchor the
// owed resolution writes the staging record committed; once applied, an
// owed resolution sent again applies nothing.
fn test_an_owed_resolution_rides_the_next_request_to_its_group() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	s := tx_stage_at(mut gs)
	c := tx_propose(mut gs, tx_intent_x('C', 'a', '[debit amount=1]', 0, 'stage="${s.str()}" [intent group=g stream=a]'))
	assert c.contains('txn-intent-ok'), c
	fixed := tx_entries(c)
	// without it, the next transaction meets C's intent (not vacuous)
	refused := tx_propose(mut gs, tx_intent('D', 'a', '[debit amount=2]'))
	assert refused.contains('CXER5064') && refused.contains('push'), refused
	owed := '[owed txn=C status=committed ts="${s.str()}"]'
	d := tx_propose(mut gs, tx_intent_x('D', 'a', '[debit amount=2]', 0, owed))
	assert d.contains('txn-intent-ok'), 'the owed resolution applied first: ${d}'
	assert gs.stream_head('g', 'a') == 1, 'C\'s append applied'
	ms := tx_live_ms(mut gs)
	held := store_alias(ms, '${grp_intent_alias}g/${'a'.bytes().hex()}') or { '' }
	assert held.starts_with('D '), 'D holds the stream now: ${held}'
	rec := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'C'
	})))
	assert rec.contains('committed') && rec.contains(s.str()), 'at the anchor the owed resolution wrote the record committed at S: ${rec}'
	dn := tx_entries(d)
	assert dn.len == 1 && dn[0].contains('seq=2 '), 'D\'s intent fixes the entry after C\'s: ${d}'
	assert fixed.len == 1 && fixed[0].contains('seq=1 '), fixed.str()
	// sent again once applied, it applies nothing
	again := tx_propose(mut gs, '[journal-append group=g tenant=t ${owed} [event::bytes 0x${sxj_image(tx_event('[z]'))}] [attribution::bytes 0x${sxj_image(tx_attr('q'))}]]')
	assert again.contains('[entry'), again
	assert gs.stream_head('g', 'a') == 1
}

// §5.3 Commit in one round trip: the anchor's leaseholder refuses a staging
// timestamp more than 0.2 x max-offset above its own clock (reason=stage,
// naming its clock), and takes one within that lead; an intent with no
// stage= is never refused for it
fn test_a_leaseholder_refuses_a_staging_timestamp_more_than_a_fifth_of_max_offset_ahead() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	mut h := gs.host
	lead := h.max_offset() / 5
	now := h.hlc_now()
	intent_el := fn (text string) cx.Element {
		return *(cx.parse(text) or { panic(err) }).elements[0].element()
	}
	far := GrpHlc{
		wall: now.wall + lead + 50_000_000
	}
	r := gs.stage_refusal(intent_el(tx_intent_x('F', 'a', '[x]', 0, 'stage="${far.str()}" [intent group=g stream=a]'))) or {
		panic('a staging timestamp ${(far.wall - now.wall) / 1_000_000} ms ahead is taken')
	}
	msg := render_canonical(r)
	assert msg.contains('CXER5064') && msg.contains('reason=stage'), msg
	clock := grp_hlc_parse(jrn_txn_field(msg, 'ts')) or { panic('no clock in ${msg}') }
	assert !clock.less(now), 'the refusal names the leaseholder\'s clock: ${msg}'
	near := GrpHlc{
		wall: h.hlc_now().wall + 20_000_000
	}
	if x := gs.stage_refusal(intent_el(tx_intent_x('N', 'a', '[x]', 0, 'stage="${near.str()}" [intent group=g stream=a]'))) {
		assert false, 'a staging timestamp 20 ms ahead is refused: ${render_canonical(x)}'
	}
	if x := gs.stage_refusal(intent_el(tx_intent('P', 'b', '[y]'))) {
		assert false, 'an intent with no stage= is refused: ${render_canonical(x)}'
	}
	// not vacuous: the apply alone takes the far one (the bound is the
	// leaseholder's, before it proposes)
	took := tx_propose(mut gs, tx_intent_x('F', 'a', '[x]', 0, 'stage="${far.str()}" [intent group=g stream=a]'))
	assert took.contains('txn-intent-ok'), took
}

// §5.3 Reads that meet an intent: a linearizable read of a stream a
// transaction's intent holds is refused reason=push, naming the holder, its
// stamp and its anchor group, as an append is; a stream no intent holds is
// read; the reader's push finds the record staging and live; once the owed
// resolution lands the read is served, the stream holding the append
fn test_a_linearizable_read_of_a_stream_an_intent_holds_is_refused_until_it_is_resolved() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	s := tx_stage_at(mut gs)
	i := tx_propose(mut gs, tx_intent_x('R', 'a', '[debit amount=4]', 0, 'stage="${s.str()}" [intent group=g stream=a]'))
	assert i.contains('txn-intent-ok'), i
	its := (cx.parse(i) or { panic(err) }).elements[0].element().attr('ts')
	r := gs.read_refusal('g', 'a') or { panic('a stream an intent holds is read') }
	msg := render_canonical(r)
	assert msg.contains('CXER5064') && msg.contains('reason=push'), msg
	assert jrn_txn_field(msg, 'txn') == 'R' && jrn_txn_field(msg, 'anchor') == 'g'
		&& jrn_txn_field(msg, 'ts') == its, 'the refusal names the holder, its anchor and its stamp: ${msg}'
	if x := gs.read_refusal('g', 'b') {
		assert false, 'a stream no intent holds is refused: ${render_canonical(x)}'
	}
	p := render_canonical(gs.txn_push('g', tx_el('txn-push', {
		'txn': 'R'
	})))
	assert p.contains('staging') && p.contains("expired='false'"), 'the reader waits out a live record: ${p}'
	d := tx_propose(mut gs, '[journal-append group=g tenant=t [owed txn=R status=committed ts="${s.str()}"] [event::bytes 0x${sxj_image(tx_event('[z]'))}] [attribution::bytes 0x${sxj_image(tx_attr('q'))}]]')
	assert d.contains('[entry'), d
	if x := gs.read_refusal('g', 'a') {
		assert false, 'a resolved stream is refused: ${render_canonical(x)}'
	}
	assert gs.stream_head('g', 'a') == 1, 'the read finds the transaction\'s append'
}

// §5.3 What the coordinator owes: the [forget …] that drops another group's
// note of an early resolution goes — carried by a request, or at exit —
// only once the anchor's resolution has landed (until then the record may be
// staging, and a recovery needs the note); one whose anchor's gave up without
// landing never goes; a read never waits on it
fn test_a_forget_waits_for_the_anchors_resolution() {
	anchor := &JrnOwed{
		text: '[owed txn=A status=committed ts="5.0"]'
	}
	forget := &JrnOwed{
		text:  '[forget txn=A]'
		after: anchor
		lazy:  true
	}
	mut j := &Journal{}
	j.owed << forget
	text, carry := jrn_owed_carry(mut j)
	assert text == '' && carry.len == 0, 'carried before the anchor\'s landed: ${text}'
	assert !forget.may_go() && !forget.blocked()
	assert !jrn_owed_open(mut j), 'a read does not wait on a forget'
	mut a := unsafe { anchor }
	a.finish(true)
	text2, carry2 := jrn_owed_carry(mut j)
	assert text2.contains('[forget txn=A]') && carry2.len == 1, 'carried once the anchor\'s landed: ${text2}'
	jrn_owed_settle(carry2, cx.mk_element(cx.Element{
		name: 'txn-intent-ok'
	}))
	assert j.owed.len == 1 && forget.may_go()
	_, carry3 := jrn_owed_carry(mut j)
	assert carry3.len == 0, 'landed with the request that carried it'
	gave_up := &JrnOwed{
		text: 'x'
	}
	stuck := &JrnOwed{
		text:  'y'
		after: gave_up
		lazy:  true
	}
	mut g := unsafe { gave_up }
	g.finish(false)
	assert !stuck.may_go() && stuck.blocked(), 'an anchor\'s that never landed holds the forget back for good'
}

// §5.3 What the coordinator owes / Recovery: a group that applies a
// committed resolution ahead of the anchor's record (an owed one carried, or
// sent alone with early=true) notes the intent it resolves, and txn-check
// still answers held for it at or above its stamp — a recovery of the
// staging record commits the transaction, not aborts it; [forget …] or a
// later resolution of the transaction drops the note
fn test_a_resolution_ahead_of_the_anchors_record_still_counts_for_the_recovery() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	s := tx_stage_at(mut gs)
	intent_in_h := fn (txn string, stream string) string {
		return '[txn-intent group=g txn=${txn} anchor=h n=1 [event::bytes 0x${sxj_image(tx_event('[credit amount=2]'))}] [attribution::bytes 0x${sxj_image(tx_attr(stream))}]]'
	}
	i := tx_propose(mut gs, intent_in_h('E', 'a'))
	assert i.contains('txn-intent-ok'), i
	assert tx_held(mut gs, 'E', 'a', s), 'held while the intent is'
	// carried ahead of the anchor's record
	c := tx_propose(mut gs, '[journal-append group=g tenant=t [owed txn=E status=committed ts="${s.str()}"] [event::bytes 0x${sxj_image(tx_event('[z]'))}] [attribution::bytes 0x${sxj_image(tx_attr('q'))}]]')
	assert c.contains('[entry'), c
	assert gs.stream_head('g', 'a') == 1, 'resolved: the append applied'
	assert tx_held(mut gs, 'E', 'a', s), 'the note answers for the resolved intent'
	assert !tx_held(mut gs, 'E', 'b', s) && !tx_held(mut gs, 'F', 'a', s), 'only its own stream and transaction'
	f := tx_propose(mut gs, '[journal-append group=g tenant=t [forget txn=E] [event::bytes 0x${sxj_image(tx_event('[z2]'))}] [attribution::bytes 0x${sxj_image(tx_attr('q'))}]]')
	assert f.contains('[entry'), f
	assert !tx_held(mut gs, 'E', 'a', s), 'forgotten once the record is final'
	// sent alone with early=true, then a recovery's resolution
	j := tx_propose(mut gs, intent_in_h('E2', 'b'))
	assert j.contains('txn-intent-ok'), j
	s2 := tx_stage_at(mut gs)
	e := tx_propose(mut gs, '[txn-resolve group=g txn=E2 status=committed ts="${s2.str()}" early=true]')
	assert !e.contains('CXER'), e
	assert gs.stream_head('g', 'b') == 1
	assert tx_held(mut gs, 'E2', 'b', s2), 'an early resolution sent alone is noted too'
	tx_propose(mut gs, '[txn-resolve group=g txn=E2 status=committed ts="${s2.str()}"]')
	assert !tx_held(mut gs, 'E2', 'b', s2), 'a later resolution drops the note'
}

fn tx_held(mut gs GroupServe, txn string, stream string, s GrpHlc) bool {
	return render_canonical(gs.txn_check('g', tx_el('txn-check', {
		'txn':    txn
		'stream': stream
		'ts':     s.str()
	}))).contains("held='true'")
}

// ── the lease-clock start (cx-platform-store#18, decision 39) ─────────────

// tx_intent_live proposes a txn-intent as the daemon's handler does: above
// the stream's write floor (the lease's, the timestamp cache's) and the owed
// resolutions it carries; its stamp
fn tx_intent_live(mut gs GroupServe, text string) (string, GrpHlc) {
	el := *(cx.parse(text) or { panic(err) }).elements[0].element()
	st := gs.host.status('g') or { panic('no g') }
	floor := gs.intent_floor('g', el, st.term)
	ans := gs.host.propose_stamped('g', text.bytes(), 5 * time.second, floor) or {
		panic('propose: ${err}')
	}
	a := (cx.parse(ans) or { panic(err) }).elements[0].element()
	return ans, grp_hlc_parse(a.attr('ts')) or { GrpHlc{} }
}

// §5.3 the timestamp cache: a txn-begin at a leaseholder whose lease has not
// written yet answers at or above the floor its first write will take (its
// HLC plus max-offset), so the transaction's staging timestamp, 20 ms above
// it, holds the intent the floor stamps
fn test_a_txn_begin_at_a_new_leaseholder_answers_at_or_above_its_lease_floor() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	mut h := gs.host
	before := h.hlc_now()
	t := gs.txn_begin_ts('g')
	assert t.wall >= before.wall + h.max_offset(), 'T ${t.str()} is below the lease floor (HLC ${before.str()} + ${h.max_offset() / 1_000_000} ms)'
	s := jrn_txn_stage(t, h.wall_now(), [])
	ans, its := tx_intent_live(mut gs, tx_intent_x('L1', 'a', '[x]', 0, 'stage="${s.str()}" [intent group=g stream=a]'))
	assert ans.contains('txn-intent-ok'), ans
	assert !s.less(its), 'the first intent of the lease is held at or below S: ${its.str()} vs ${s.str()}'
}

// §5.3 Commit in one round trip: S is above every owed resolution the
// intents carry (their stamps go above those), and otherwise T + the lead
fn test_the_staging_timestamp_rises_above_the_resolutions_its_intents_carry() {
	t := GrpHlc{
		wall: 1_000_000_000
	}
	assert jrn_txn_stage(t, 0, []).wall == 1_020_000_000
	old := '[owed txn=A status=committed ts="1010000000.0"]'
	assert jrn_txn_stage(t, 0, [old]).wall == 1_020_000_000, 'an owed resolution below T + lead leaves S at T + lead'
	ahead := '[owed txn=B status=committed ts="1020000000.7"]'
	s := jrn_txn_stage(t, 0, [old, ahead])
	assert (GrpHlc{
		wall:    1_020_000_000
		logical: 7
	}).less(s), 'S above the owed resolution at the same wall: ${s.str()}'
	assert s.wall - 1_020_000_000 <= 1000, 'by the least step, not another lead: ${s.str()}'
}

// tx_step — one transaction of the drift test: T from txn-begin, S from T
// and the owed resolution it carries, the intent at S; S, whether the intent
// was held above S, and the resolution it owes next
fn tx_step(mut gs GroupServe, k int, owed []string) (GrpHlc, bool, string) {
	t := gs.txn_begin_ts('g')
	mut h := gs.host
	s := jrn_txn_stage(t, h.wall_now(), owed)
	carried := if owed.len > 0 { owed[0] + ' ' } else { '' }
	ans, its := tx_intent_live(mut gs, tx_intent_x('D${k}', 'a', '[debit n=${k}]', 0,
		'stage="${s.str()}" ${carried}[intent group=g stream=a]'))
	assert ans.contains('txn-intent-ok'), ans
	return s, s.less(its), '[owed txn=D${k} status=committed ts="${s.str()}"]'
}

// §5.3 the drift bound: transactions back to back on one stream, each
// carrying the previous one's owed resolution, every round trip far under
// the 20 ms lead (the rig answers in microseconds): from a new lease on,
// every intent is held at or below its S (no fallback), and S never leads
// the wall clock by more than the lease floor plus the lead while the floor
// is ahead, nor by more than the lead once the wall clock has passed it
fn test_back_to_back_commits_from_a_new_lease_stay_at_s_without_clock_drift() {
	mut gs, _ := tx_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	mut h := gs.host
	lead := i64(20_000_000)
	mut owed := []string{}
	mut fell := 0
	mut worst_early := i64(0)
	mut worst_late := i64(0)
	for k in 0 .. 300 {
		s, above, next := tx_step(mut gs, k, owed)
		owed = [next]
		if above {
			fell++
		}
		d := s.wall - time.now().unix_nano()
		if d > worst_early {
			worst_early = d
		}
	}
	assert fell == 0, '${fell} of 300 intents from the new lease on were held above their S'
	assert worst_early <= h.max_offset() + lead + 300 * 1000 + 50_000_000, 'S led the wall clock by ${worst_early / 1_000_000} ms under the lease floor'
	// past the floor: the lead alone
	time.sleep(h.max_offset() * time.nanosecond + 100 * time.millisecond)
	for k in 300 .. 600 {
		s, above, next := tx_step(mut gs, k, owed)
		owed = [next]
		if above {
			fell++
		}
		d := s.wall - time.now().unix_nano()
		if d > worst_late {
			worst_late = d
		}
	}
	assert fell == 0, '${fell} intents held above their S'
	assert worst_late <= lead + 5_000_000, 'S drifted ahead of the wall clock: ${worst_late / 1_000_000} ms past the floor (the lead is 20 ms)'
}

// distributed_store.md §5.2 "A group stream bounded by its tail"
// (cx-platform-fabric#5): a stream created with keep "newest" keeps one entry
// on every voter — two voters applying the same log hold the same entry, hash
// for hash, and nothing older — and a request id whose entry a later one
// dropped appends nothing and answers CXER1114 (the append did commit).
fn tx_keep_append(stream string, ev string, rid string, keep bool) string {
	mut at := [cx.mk_entry('actor', cx.mk_string('alice')), cx.mk_entry('authority', cx.mk_string('test')),
		cx.mk_entry('stream', cx.mk_string(stream))]
	if keep {
		at << cx.mk_entry('keep', cx.mk_string('newest'))
	}
	return '[journal-append group=g tenant=t rid=${rid} [event::bytes 0x${sxj_image(tx_event(ev))}] [attribution::bytes 0x${sxj_image(cx.mk_map(at))}]]'
}

fn test_a_group_stream_created_to_keep_its_newest_entry_keeps_one_on_every_voter() {
	caps_set_all()
	mut rigs := []TxRig{}
	for _ in 0 .. 2 {
		rigs << tx_rig_of(['g'])
	}
	log := [
		tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=0]', 'R1', true),
		tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=0]', 'R2', false),
		tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=4]', 'R3', false),
		tx_keep_append('events', '[ev n=1]', 'R4', false),
	]
	for mut r in rigs {
		for i, s in log {
			res := r.apply(tx_ts(10 + i), s)
			assert res.contains('[entry'), 'entry ${i}: ${res}'
		}
	}
	a := rigs[0].entries_in('g', 'tenure')
	b := rigs[1].entries_in('g', 'tenure')
	assert a.len == 1 && b.len == 1, 'one entry on each voter: ${a.len} ${b.len}'
	assert tx_hashes(a) == tx_hashes(b), 'the same entry on every voter'
	assert jrn_entry_attr(a[0].element(), 'seq') == '3'
	assert rigs[0].entries_in('g', 'events').len == 1
	// a retry of R1 (seq 1, dropped by seq 2): nothing appended, CXER1114
	again := rigs[0].apply(tx_ts(20), log[0])
	assert again.contains('CXER1114'), 'a dropped entry\'s retry: ${again}'
	assert tx_hashes(rigs[0].entries_in('g', 'tenure')) == tx_hashes(a), 'the retry appended nothing'
	// a retry of R3 (seq 3, kept) answers its receipt
	kept := rigs[0].apply(tx_ts(21), log[2])
	assert kept.contains('[entry') && kept.contains('seq=3'), 'the kept entry\'s retry: ${kept}'
}

// distributed_store.md §5.2 with §5.4: a stream that keeps only its newest
// entry moves as that entry — the target ingests it (keep="newest" on the
// step), holds it hash for hash, keeps the kind (its next append drops it),
// and a pre-copy that landed seq 1 as a plain entry is replaced when the
// frozen tail's newest entry lands.
fn test_a_moved_stream_that_keeps_its_newest_entry_keeps_it_in_the_target() {
	caps_set_all()
	mut src := tx_rig_of(['g'])
	src.apply(tx_ts(10), tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=0]', 'R1', true))
	early := src.entries_in('g', 'tenure') // the pre-copy's read: seq 1
	src.apply(tx_ts(11), tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=2]', 'R2', false))
	src.apply(tx_ts(12), tx_keep_append('tenure', '[tenure node=1 epoch=1 offset=4]', 'R3', false))
	newest := src.entries_in('g', 'tenure')
	assert newest.len == 1 && jrn_entry_attr(newest[0].element(), 'seq') == '3'
	// a target that ingests the newest entry alone
	mut dst := tx_rig_of(['g'])
	r := dst.apply(tx_ts(20), tx_ingest('g', 'tenure', newest, ' keep="newest"|'))
	assert !r.contains('CXER'), 'the kept entry ingests: ${r}'
	assert tx_hashes(dst.entries_in('g', 'tenure')) == tx_hashes(newest), 'the target holds it hash for hash'
	n4 := dst.apply(tx_ts(21), tx_keep_append('tenure', '[tenure node=2 epoch=4 offset=4]', 'R4', false))
	assert n4.contains('[entry') && n4.contains('seq=4'), n4
	after := dst.entries_in('g', 'tenure')
	assert after.len == 1 && jrn_entry_attr(after[0].element(), 'seq') == '4', 'the target keeps the kind'
	// a target whose pre-copy landed seq 1 plain, then the frozen tail
	mut dst2 := tx_rig_of(['g'])
	r1 := dst2.apply(tx_ts(30), tx_ingest('g', 'tenure', early, '|'))
	assert !r1.contains('CXER'), r1
	r2 := dst2.apply(tx_ts(31), tx_ingest('g', 'tenure', newest, ' keep="newest"|'))
	assert !r2.contains('CXER'), r2
	assert tx_hashes(dst2.entries_in('g', 'tenure')) == tx_hashes(newest), 'seq 1 replaced by the newest'
	// a divergent entry at the held seq refuses
	mut other := tx_rig_of(['g'])
	other.apply(tx_ts(40), tx_keep_append('tenure', '[tenure node=9 epoch=1 offset=0]', 'R9', true))
	other.apply(tx_ts(41), tx_keep_append('tenure', '[tenure node=9 epoch=1 offset=1]', 'R10', false))
	other.apply(tx_ts(42), tx_keep_append('tenure', '[tenure node=9 epoch=1 offset=2]', 'R11', false))
	bad := dst2.apply(tx_ts(43), tx_ingest('g', 'tenure', other.entries_in('g', 'tenure'), ' keep="newest"|'))
	assert bad.contains('CXER5050'), 'a different entry at seq 3: ${bad}'
}

// cx-private#2033: the freeze's answer reads the request-id window back from
// the freeze's own entry and stops after the first slot holding one of the
// aggregate's ids at or below rids-after — an aggregate's ids rise with the log,
// so no older slot holds one above it. Reading the whole 131,072-slot window
// inside the freeze's apply held every writer of the group behind it: box-2's
// 300 k row read freeze-ms=977, and box-p-p2m2j's 10 M row a 1,400 ms stall
// against the M2 bound of 1,000 ms. Here every slot holds another aggregate's
// id, as at 300 k entries; slot 500, older than the aggregate's ids, holds a
// sentinel id of it above rids-after (a window never holds one there): an
// answer naming it read past the stop.
fn test_a_freeze_answers_from_the_windows_tail_not_the_whole_window() {
	mut d := tx_rig()
	mut ms := d.ms()
	w := u64(grp_rid_window_default)
	osh := grp_stream_key('o').bytes().hex()
	ash := grp_stream_key('a').bytes().hex()
	for k in u64(0) .. w {
		store_alias_set_local(mut ms, '${grp_rid_slot_alias}g/${k}', 'o${k}')
		store_alias_set_local(mut ms, '${grp_rid_alias}g/o${k}', '${k + 1} ${osh}')
	}
	store_alias_set_local(mut ms, '${grp_rid_slot_alias}g/500', 'o500 zz')
	store_alias_set_local(mut ms, '${grp_rid_alias}g/zz', '99 ${ash}')
	// the log is three windows and 1,000 entries in: a's 20 appends take slots 1,001-1,020
	d.index = 3 * w + 1000
	for i in 1 .. 21 {
		r := d.apply_in('g', tx_ts(100 + i), tx_append_in('g', 'a', '[e${i}]', 'r${i}', ''))
		assert !r.contains('cx-err'), 'append ${i}: ${r}'
	}
	t0 := time.now()
	fr := d.apply_in('g', tx_ts(500), '[move-freeze tenant=t stream=a to=g2 rids-after=10]')
	took := (time.now() - t0).milliseconds()
	println('the freeze answered in ${took} ms over a ${w}-slot window')
	assert fr.contains('move-frozen') && tx_has(fr, 'seq', '20'), fr.limit(300)
	for i in 11 .. 21 {
		assert tx_has(fr, 'id', 'r${i}'), 'the freeze answers request id r${i}: ${fr.limit(300)}'
	}
	for i in 1 .. 11 {
		assert !tx_has(fr, 'id', 'r${i}'), 'r${i} is at or below rids-after: ${fr.limit(300)}'
	}
	assert !tx_has(fr, 'id', 'zz'), 'the answer read the window past the aggregate\'s first id at or below rids-after (slot 500): ${fr.limit(300)}'
}
