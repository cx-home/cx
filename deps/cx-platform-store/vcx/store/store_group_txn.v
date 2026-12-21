module store

import code { is_err_value, mk_err, render_canonical }
import cx
import encoding.hex
import time

// store_group_txn.v — multi-partition transactions on a daemon's groups
// (cx-platform-store#18 window 9 slice 2; distributed_store.md §5.3, T-1 =
// (a)): what a group applies for a transaction's intents, record and
// resolution, the txn-* verbs its leaseholder answers, and the leaseholder's
// timestamp cache.
//
// Voter-local state, under `cx-group/` (off the store's lineage, as the
// request ids and the timestamp index are):
//   intent/<group>/<stream hex>  '<txn> <stamp> <anchor> <payload> …', one
//                                payload '<n>=<event hex>:<attribution hex>'
//                                per append, n its ordinal in the
//                                transaction (a resent intent is applied
//                                once)
//   txnint/<group>/<txn>         '<stream hex> …' the streams it holds
//   txn/<group>/<txn>            '<status> <ts> <heartbeat> <intent> …' — the
//                                heartbeat the stamp of its latest write; the
//                                record, in its anchor group; each intent
//                                '<group>/<stream hex>@<ts>'
// A resolution applies a committed transaction's appends through the
// single-node append, stamped with its commit timestamp, and drops the
// intents (and the record, in the anchor group).

const sx_err_txn_retry = 'cx-err:CXER5064' // E_XSP_STORE_TXN_RETRY
const sx_err_txn_aborted = 'cx-err:CXER5065' // E_XSP_STORE_TXN_ABORTED
const grp_intent_alias = grp_local_alias_prefix + 'intent/'
const grp_txnint_alias = grp_local_alias_prefix + 'txnint/'
const grp_txn_alias = grp_local_alias_prefix + 'txn/'
// txnres/<group>/<txn> '<stream hex>@<stamp> …': the intents this group
// resolved as committed before the transaction's record was final (§5.3 What
// the coordinator owes), which a recovery's check still counts held
const grp_txnres_alias = grp_local_alias_prefix + 'txnres/'
const grp_txn_verbs = ['txn-begin', 'txn-read', 'txn-intent', 'txn-record', 'txn-resolve', 'txn-push',
	'txn-check']

// a transaction whose heartbeat is older than this is abandoned (§5.3)
const grp_txn_expiry = i64(2_000) * 1_000_000

// grp_txn_push_refusal — another transaction's intent holds the stream: the
// refusal names it, its anchor group and its stamp, so the refused one can
// push it (§5.3 Conflicts).
fn grp_txn_push_refusal(held string, msg string) cx.Node {
	f := held.fields()
	return mk_err(sx_err_txn_retry, 'E_XSP_STORE_TXN_RETRY: reason=push ts=${if f.len > 1 {
		f[1]
	} else {
		''
	}} txn=${if f.len > 0 { f[0] } else { '' }} anchor=${if f.len > 2 { f[2] } else { '' }}: ${msg}')
}

fn grp_txn_retry(reason string, ts string, msg string) cx.Node {
	return mk_err(sx_err_txn_retry, 'E_XSP_STORE_TXN_RETRY: reason=${reason} ts=${ts}: ${msg}')
}

fn grp_txn_aborted(reason string, msg string) cx.Node {
	return mk_err(sx_err_txn_aborted, 'E_XSP_STORE_TXN_ABORTED: reason=${reason}: ${msg}')
}

// ── the apply (every voter, in log order) ──────────────────────────────────

// apply_txn applies one transaction entry inside one store batch with the
// group's applied index, moving the request-id and timestamp windows as
// every entry does.
fn (mut gs GroupServe) apply_txn(group string, e GrpEntry, stamp GrpHlc, req cx.Element, h cx.Node) string {
	j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	store_flush_hold(mut ms)
	mut appended := []string{}
	mut at := stamp
	res := match req.name {
		'txn-intent' {
			// the resolutions the coordinator owes this group first (§5.3)
			gs.apply_owed(mut ms, group, h, req, mut appended)
			gs.apply_intent(mut ms, group, stamp, req, h)
		}
		'txn-record' {
			gs.apply_record(mut ms, group, stamp, req)
		}
		'txn-resolve' {
			if req.attr('early') == 'true' && req.attr('status') == 'committed' {
				// an owed resolution ahead of the anchor's (§5.3)
				grp_early_mark(mut ms, group, req.attr('txn'))
			} else {
				grp_early_forget(mut ms, group, req.attr('txn'))
			}
			ts := grp_hlc_parse(req.attr('ts')) or { stamp }
			if req.attr('status') == 'committed' {
				// the appends carry the commit timestamp, and every voter's
				// HLC moves past it
				at = ts
				if gs.host != unsafe { nil } {
					mut host := gs.host
					host.hlc_observe(ts)
				}
			}
			gs.apply_resolve(mut ms, group, h, req, stamp, mut appended)
		}
		else {
			mk_err(sx_err_body, 'E_XSP_STORE_BODY: unknown transaction entry ${req.name}')
		}
	}
	gs.rid_slot(mut ms, group, e.index, '')
	gs.stamp_slot(mut ms, group, e.index, appended, at)
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: store flush failed: ${err.msg()}'))
	}
	return render_canonical(res)
}

// apply_intent writes an append of transaction txn= as an intent on its
// stream: refused while another transaction's intent holds the stream, once
// the transaction's record here is final, and — so that a committed
// transaction's resolution can never be refused — whenever the append itself
// would be (no actor or authority, the `:all` key, another principal than the
// stream's declared writer).
fn (mut gs GroupServe) apply_intent(mut ms MemStore, group string, stamp GrpHlc, req cx.Element, h cx.Node) cx.Node {
	mut j, _, jok := jrn_get_open(h)
	if !jok {
		return mk_err(sx_err_group, 'group ${group}: journal closed')
	}
	txn := req.attr('txn')
	anchor := req.attr('anchor')
	n := req.attr('n')
	if txn == '' || anchor == '' || n == '' || !n.bytes().all(it.is_digit()) {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-intent needs txn=, anchor= and n= (the append\'s ordinal in the transaction)')
	}
	if rec := store_alias(ms, '${grp_txn_alias}${group}/${txn}') {
		status := rec.all_before(' ')
		if status in ['committed', 'aborted'] {
			return grp_txn_aborted('recovered', 'transaction ${txn} is ${status}; it takes no intent')
		}
	}
	ev := sx_bytes_child(req, 'event') or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-intent needs [event::bytes …]')
	}
	at := sx_bytes_child(req, 'attribution') or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-intent needs [attribution::bytes …]')
	}
	attribution := sxj_decode_value(req, 'attribution') or { cx.mk_empty_map() }
	actor := jrn_map_get(attribution, 'actor') or { '' }
	if actor == '' || (jrn_map_get(attribution, 'authority') or { '' }) == '' {
		return grp_txn_aborted('refused', 'an append requires non-empty actor + authority')
	}
	sname := grp_stream_key(jrn_map_get(attribution, 'stream') or { '' })
	if sname == jrn_all_streams {
		return grp_txn_aborted('refused', '`:all` names every stream, never one stream to write')
	}
	if w := jrn_declared_writer(j, sname) {
		if actor != w {
			return grp_txn_aborted('refused', 'stream `${sname}` has declared writer `${w}`; append by `${actor}` refused')
		}
	}
	// an aggregate frozen for its move (§5.4) takes no intent in this group
	if to := store_alias(ms, grp_frozen_key(group, sname)) {
		return grp_frozen_refusal(sname, to)
	}
	stage := req.attr('stage')
	mut sts := GrpHlc{}
	if stage != '' {
		sts = grp_hlc_parse(stage) or {
			return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-intent stage= needs <wall>.<logical>')
		}
		if anchor != group {
			return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-intent stage= stages the record at its anchor group only')
		}
	}
	sh := sname.bytes().hex()
	key := '${grp_intent_alias}${group}/${sh}'
	payload := '${n}=${ev.hex()}:${at.hex()}'
	mut held_now := ''
	if held := store_alias(ms, key) {
		owner := held.all_before(' ')
		if owner != txn {
			return grp_txn_push_refusal(held, 'another transaction\'s intent holds the stream')
		}
		// a resent intent (its answer lost) is applied once
		held_now = held
		if !held.fields().any(it.starts_with('${n}=')) {
			held_now = '${held} ${payload}'
			store_alias_set_local(mut ms, key, held_now)
		}
	} else {
		held_now = '${txn} ${stamp.str()} ${anchor} ${payload}'
		store_alias_set_local(mut ms, key, held_now)
		ikey := '${grp_txnint_alias}${group}/${txn}'
		streams := store_alias(ms, ikey) or { '' }
		store_alias_set_local(mut ms, ikey, if streams == '' { sh } else { '${streams} ${sh}' })
	}
	// Commit in one round trip (§5.3): the anchor's intent writes the record
	// staging at S in the same entry, listing every group's intent
	if stage != '' {
		mut listed := []string{}
		for it in req.items {
			if it.is_element() && it.element().name == 'intent' {
				ie := it.element()
				listed << '${ie.attr('group')}/${grp_stream_key(ie.attr('stream')).bytes().hex()}@${sts.str()}'
			}
		}
		rkey := '${grp_txn_alias}${group}/${txn}'
		prev := store_alias(ms, rkey) or { '' }
		if prev == '' || prev.all_before(' ') in ['pending', 'staging'] {
			store_alias_set_local(mut ms, rkey, 'staging ${sts.str()} ${stamp.str()}${if listed.len > 0 {
				' ' + listed.join(' ')
			} else {
				''
			}}')
		}
	}
	// the entry the intent's resolution will apply: nothing else appends to
	// a stream an intent holds, so the intent fixes the stream's next entry
	// (one append of the transaction on the stream, the stream not lagging a
	// move: otherwise the coordinator waits for the resolution's receipt)
	mut items := []cx.Node{}
	if held_now.fields().len == 4 && !store_has_alias(ms, grp_lag_key(group, sname)) {
		evn := sxj_decode_value(req, 'event') or { cx.mk_string('') }
		sp := jrn_speculate(mut j, mut ms, jrn_map_stream(attribution) or { '' }, evn, actor,
			jrn_map_get(attribution, 'authority') or { '' }, cx.mk_element(cx.Element{
			name: 'map'
		}), false, PutPrep{})
		if (sp.ok || sp.run) && sp.entry.is_element() {
			mut ret := *sp.entry.element()
			ret.items << cx.mk_element(cx.Element{
				name:  'event'
				items: [evn]
			})
			items << cx.mk_element(ret)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'txn-intent-ok'
		attrs: [cx.Attribute{
			name:  'ts'
			value: cx.sv_of(stamp.str())
		}]
		items: items
	})
}

// apply_owed applies, ahead of the request that carries them, the
// resolutions its sender owes this group (`[owed txn= status= ts=]`, §5.3
// What the coordinator owes): each one whose intents this group still holds,
// or whose record it holds staging (the anchor: the record is written
// committed, its listed intents kept). Its appends go to `appended` at the
// owed commit timestamp. One already applied applies nothing.
fn (mut gs GroupServe) apply_owed(mut ms MemStore, group string, h cx.Node, req cx.Element, mut appended []string) {
	for it in req.items {
		if it.is_element() && it.element().name == 'forget' {
			// the anchor's record is final: the note of early resolutions goes
			grp_early_forget(mut ms, group, it.element().attr('txn'))
			continue
		}
		if !it.is_element() || it.element().name != 'owed' {
			continue
		}
		o := it.element()
		txn := o.attr('txn')
		status := o.attr('status')
		ts := grp_hlc_parse(o.attr('ts')) or { continue }
		if txn == '' || status !in ['committed', 'aborted'] {
			continue
		}
		rec := store_alias(ms, '${grp_txn_alias}${group}/${txn}') or { '' }
		staged := rec.starts_with('staging ')
		if !staged && !store_has_alias(ms, '${grp_txnint_alias}${group}/${txn}') {
			continue
		}
		mut attrs := [cx.Attribute{
			name:  'txn'
			value: cx.sv_of(txn)
		}, cx.Attribute{
			name:  'status'
			value: cx.sv_of(status)
		}, cx.Attribute{
			name:  'ts'
			value: cx.sv_of(ts.str())
		}]
		mut items := []cx.Node{}
		if staged && status == 'committed' {
			attrs << cx.Attribute{
				name:  'commit'
				value: cx.sv_of('true')
			}
			for f in rec.fields()[3..] {
				items << cx.mk_element(cx.Element{
					name:  'intent'
					attrs: [cx.Attribute{
						name:  'group'
						value: cx.sv_of(f.all_before('/'))
					}, cx.Attribute{
						name:  'stream'
						value: cx.sv_of((hex.decode(f.all_after('/').all_before('@')) or { []u8{} }).bytestr())
					}, cx.Attribute{
						name:  'ts'
						value: cx.sv_of(f.all_after('@'))
					}]
				})
			}
		}
		if status == 'committed' && gs.host != unsafe { nil } {
			mut host := gs.host
			host.hlc_observe(ts)
		}
		if !staged && status == 'committed' {
			// another group than the anchor: it may land before the anchor's
			grp_early_mark(mut ms, group, txn)
		}
		mut got := []string{}
		gs.apply_resolve(mut ms, group, h, cx.Element{
			name:  'txn-resolve'
			attrs: attrs
			items: items
		}, ts, mut got)
		for a in got {
			appended << '${a}@${ts.str()}'
		}
	}
}

// stage_refusal answers the refusal of a txn-intent whose staging timestamp
// (`stage=`, §5.3 Commit in one round trip) is more than 0.2 x max-offset
// above this leaseholder's clock, none otherwise: a read that starts after
// the coordinator's answer has S within its uncertainty interval only while
// S leads the clocks by at most that much. The coordinator sends the intent
// again without `stage=` and commits once per group.
fn (mut gs GroupServe) stage_refusal(req cx.Element) ?cx.Node {
	stage := req.attr('stage')
	if stage == '' {
		return none
	}
	// a malformed stage= is the apply's refusal
	s := grp_hlc_parse(stage) or { return none }
	now := gs.host.hlc_now()
	lead := gs.host.max_offset() / 5
	if s.wall > now.wall + lead {
		return grp_txn_retry('stage', now.str(), 'the staging timestamp is more than 0.2 x max-offset (${lead / 1_000_000} ms) above this leaseholder\'s clock')
	}
	return none
}

// grp_early_mark notes, before a committed resolution that may land ahead of
// the anchor's applies, the intents of `txn` this group holds (stream and
// stamp): until the record is final, a recovery that finds the intent gone
// could not tell it from one never written, and the note answers for it
fn grp_early_mark(mut ms MemStore, group string, txn string) {
	streams := store_alias(ms, '${grp_txnint_alias}${group}/${txn}') or { return }
	mut marks := []string{}
	for sh in streams.fields() {
		held := store_alias(ms, '${grp_intent_alias}${group}/${sh}') or { continue }
		f := held.fields()
		if f.len >= 2 && f[0] == txn {
			marks << '${sh}@${f[1]}'
		}
	}
	if marks.len == 0 {
		return
	}
	key := '${grp_txnres_alias}${group}/${txn}'
	prev := store_alias(ms, key) or { '' }
	store_alias_set_local(mut ms, key, if prev == '' { marks.join(' ') } else { '${prev} ${marks.join(' ')}' })
}

// grp_early_forget drops the note once the record is final
fn grp_early_forget(mut ms MemStore, group string, txn string) {
	key := '${grp_txnres_alias}${group}/${txn}'
	if store_has_alias(ms, key) {
		store_alias_delete_local(mut ms, key)
	}
}

// grp_owed_floor raises a request's proposal floor above the commit
// timestamps of the resolutions it carries: they apply first in its entry,
// and the entry's own stamp goes above them (§5.3)
// grp_append_floor answers the floor a journal-append is stamped above: the
// stream's write floor (§5.3), the stamps its owed resolutions carry, and the
// newest stamp the writing handle has seen (`seen=`; distributed_store.md
// §5.5 Insertion order: the leaseholder raises its HLC past it before it
// stamps, so one handle's puts are ordered as they were made, whichever
// groups take them)
fn grp_append_floor(mut gs GroupServe, group string, akey string, term u64, req cx.Element) GrpHlc {
	mut f := grp_owed_floor(req, gs.write_floor(group, akey.bytes().hex(), term))
	if seen := grp_hlc_parse(req.attr('seen')) {
		if f.less(seen) {
			f = seen
		}
	}
	return f
}

fn grp_owed_floor(req cx.Element, floor GrpHlc) GrpHlc {
	mut f := floor
	for it in req.items {
		if it.is_element() && it.element().name == 'owed' {
			if ts := grp_hlc_parse(it.element().attr('ts')) {
				if f.less(ts) {
					f = ts
				}
			}
		}
	}
	return f
}

// apply_record writes the transaction's record in its anchor group. A record
// moves pending → staging → committed, any of the first two → aborted; a
// final record changes no more (a repeat of it answers it).
fn (mut gs GroupServe) apply_record(mut ms MemStore, group string, stamp GrpHlc, req cx.Element) cx.Node {
	txn := req.attr('txn')
	status := req.attr('status')
	ts := grp_hlc_parse(req.attr('ts')) or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-record needs ts=<wall>.<logical>')
	}
	if txn == '' || status !in ['pending', 'staging', 'committed', 'aborted'] {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-record needs txn= and status= pending, staging, committed or aborted')
	}
	key := '${grp_txn_alias}${group}/${txn}'
	if prev := store_alias(ms, key) {
		was := prev.all_before(' ')
		if was in ['committed', 'aborted'] {
			if was != status {
				return grp_txn_aborted(if was == 'aborted' { 'recovered' } else { 'refused' },
					'transaction ${txn} is already ${was}')
			}
			return grp_record_ok(prev)
		}
		if was == 'staging' && status == 'pending' {
			return grp_txn_aborted('refused', 'transaction ${txn} is staging; it does not go back to pending')
		}
	}
	mut intents := []string{}
	for it in req.items {
		if it.is_element() && it.element().name == 'intent' {
			ie := it.element()
			intents << '${ie.attr('group')}/${grp_stream_key(ie.attr('stream')).bytes().hex()}@${ie.attr('ts')}'
		}
	}
	// a final status written without the list keeps the staging record's
	// intents: a pusher that meets one of them resolves them all (§5.3 every
	// party resolves the intents by the status the record holds)
	if intents.len == 0 && status in ['committed', 'aborted'] {
		if prev := store_alias(ms, key) {
			intents = prev.fields()[3..]
		}
	}
	rec := '${status} ${ts.str()} ${stamp.str()}${if intents.len > 0 {
		' ' + intents.join(' ')
	} else {
		''
	}}'
	store_alias_set_local(mut ms, key, rec)
	return grp_record_ok(rec)
}

fn grp_record_ok(rec string) cx.Node {
	return grp_record_node('txn-record-ok', rec)
}

// grp_record_node renders a record: its status, timestamp and heartbeat,
// and its intents as [intent group= stream= ts=].
fn grp_record_node(name string, rec string) cx.Node {
	f := rec.fields()
	mut items := []cx.Node{}
	for i in 3 .. f.len {
		it := f[i]
		g := it.all_before('/')
		sh := it.all_after('/').all_before('@')
		items << cx.mk_element(cx.Element{
			name:  'intent'
			attrs: [
				cx.Attribute{
					name:  'group'
					value: cx.sv_of(g)
				},
				cx.Attribute{
					name:  'stream'
					value: cx.sv_of((hex.decode(sh) or { []u8{} }).bytestr())
				},
				cx.Attribute{
					name:  'ts'
					value: cx.sv_of(it.all_after('@'))
				},
			]
		})
	}
	status := if f.len > 0 { f[0] } else { 'absent' }
	ts := if f.len > 1 { f[1] } else { '' }
	beat := if f.len > 2 { f[2] } else { '' }
	return cx.mk_element(cx.Element{
		name:  name
		attrs: [
			cx.Attribute{
				name:  'status'
				value: cx.sv_of(status)
			},
			cx.Attribute{
				name:  'ts'
				value: cx.sv_of(ts)
			},
			cx.Attribute{
				name:  'heartbeat'
				value: cx.sv_of(beat)
			},
		]
		items: items
	})
}

// apply_resolve applies (committed) or drops (aborted) every intent of the
// transaction this group holds, then drops the transaction's record here.
// `appended` collects the entries for the timestamp index.
//
// With commit=true (the coordinator's commit at the anchor, §5.3 Commit) the
// same entry first writes the record committed at ts — refused while it is
// aborted, as a final record changes no more — and the record keeps the
// other groups' intents listed (the request's [intent] items): a pusher that
// meets one of them resolves it.
fn (mut gs GroupServe) apply_resolve(mut ms MemStore, group string, h cx.Node, req cx.Element, stamp GrpHlc, mut appended []string) cx.Node {
	txn := req.attr('txn')
	status := req.attr('status')
	if txn == '' || status !in ['committed', 'aborted'] {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-resolve needs txn= and status= committed or aborted')
	}
	commit := req.attr('commit') == 'true'
	mut others := []string{}
	if commit {
		if status != 'committed' {
			return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-resolve commit=true resolves status=committed')
		}
		cts := grp_hlc_parse(req.attr('ts')) or {
			return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-resolve commit=true needs ts=<wall>.<logical>')
		}
		if prev := store_alias(ms, '${grp_txn_alias}${group}/${txn}') {
			if prev.all_before(' ') == 'aborted' {
				return grp_txn_aborted('recovered', 'transaction ${txn} is already aborted')
			}
		}
		for it in req.items {
			if it.is_element() && it.element().name == 'intent' {
				ie := it.element()
				if ie.attr('group') != group {
					others << '${ie.attr('group')}/${grp_stream_key(ie.attr('stream')).bytes().hex()}@${ie.attr('ts')}'
				}
			}
		}
		store_alias_set_local(mut ms, '${grp_txn_alias}${group}/${txn}', 'committed ${cts.str()} ${stamp.str()}')
	}
	ikey := '${grp_txnint_alias}${group}/${txn}'
	mut entries := []cx.Node{}
	for sh in (store_alias(ms, ikey) or { '' }).fields() {
		key := '${grp_intent_alias}${group}/${sh}'
		held := store_alias(ms, key) or { continue }
		f := held.fields()
		if f.len < 3 || f[0] != txn {
			continue
		}
		if status == 'committed' {
			for p0 in f[3..] {
				p := p0.all_after('=')
				ev := cx.bin_to_doc(hex.decode(p.all_before(':')) or { []u8{} }) or { continue }
				at := cx.bin_to_doc(hex.decode(p.all_after(':')) or { []u8{} }) or { continue }
				if ev.elements.len == 0 || at.elements.len == 0 {
					continue
				}
				r := grp_lag_append(mut ms, group, h, jrn_map_get(at.elements[0], 'stream') or { '' },
					[h, ev.elements[0], grp_with_durability_none(at.elements[0])])
				if r.is_element() && r.element().name == 'entry' {
					appended << grp_appended(r.element())
				}
				entries << r
			}
		}
		store_alias_delete_local(mut ms, key)
	}
	store_alias_delete_local(mut ms, ikey)
	// the record keeps its final status and drops its intents: a coordinator
	// that comes back after a pusher aborted it cannot write it pending or
	// staging again (its record gone, a staging write took, and the commit
	// that followed resolved a credit whose debit the abort had dropped:
	// host-txn-bank seed 4211)
	rkey := '${grp_txn_alias}${group}/${txn}'
	if rec := store_alias(ms, rkey) {
		f := rec.fields()
		if f.len >= 3 {
			store_alias_set_local(mut ms, rkey, '${status} ${f[1]} ${f[2]}${if others.len > 0 {
				' ' + others.join(' ')
			} else {
				''
			}}')
		}
	}
	return cx.mk_element(cx.Element{
		name:  'txn-resolve-ok'
		attrs: [
			cx.Attribute{
				name:  'status'
				value: cx.sv_of(status)
			},
		]
		items: entries
	})
}

// ── the timestamp cache (the leaseholder's, in memory) ────────────────────

// write_floor answers the timestamp an append to stream `sh` of `group` must
// be stamped above: the highest read the leaseholder served on the stream,
// and the floor of its lease — a new lease (term) knows nothing of the reads
// an earlier leaseholder served, so it writes above its own HLC plus
// max-offset, which no such read's timestamp can pass.
fn (mut gs GroupServe) write_floor(group string, sh string, term u64) GrpHlc {
	gs.tmu.@lock()
	defer {
		gs.tmu.unlock()
	}
	if (gs.lease_term[group] or { 0 }) != term {
		gs.lease_term[group] = term
		now := gs.host.hlc_now()
		gs.lease_floor[group] = GrpHlc{
			wall: now.wall + gs.host.max_offset()
		}
	}
	lf := gs.lease_floor[group] or { GrpHlc{} }
	rf := gs.tsc['${group}/${sh}'] or { GrpHlc{} }
	return if lf.less(rf) { rf } else { lf }
}

// txn_begin_ts answers a transaction's timestamp T (§5.3 `txn-begin`): the
// daemon's HLC, and at the group's leaseholder at or above its lease floor —
// a new lease writes above its HLC plus max-offset, and a T below that floor
// would put the staging timestamp under the stamp of the lease's first
// intents, so every transaction of the lease's first max-offset would fall
// back to committing once per group (cx-platform-store#18)
fn (mut gs GroupServe) txn_begin_ts(group string) GrpHlc {
	if st := gs.host.status(group) {
		if st.leaseholder {
			gs.host.hlc_observe(gs.write_floor(group, '', st.term))
		}
	}
	return gs.host.hlc_now()
}

// intent_floor answers the stamp a txn-intent of `group` goes above: its
// stream's write floor and the commit timestamps of the owed resolutions it
// carries
fn (mut gs GroupServe) intent_floor(group string, req cx.Element, term u64) GrpHlc {
	attribution := sxj_decode_value(req, 'attribution') or { cx.mk_empty_map() }
	return grp_owed_floor(req, gs.write_floor(group, grp_stream_key(jrn_map_get(attribution,
		'stream') or { '' }).bytes().hex(), term))
}

// read_mark records a read of stream `sh` of `group` at T.
fn (mut gs GroupServe) read_mark(group string, sh string, t GrpHlc) {
	gs.tmu.@lock()
	defer {
		gs.tmu.unlock()
	}
	k := '${group}/${sh}'
	if (gs.tsc[k] or { GrpHlc{} }).less(t) {
		gs.tsc[k] = t
	}
}

// ── the verbs ─────────────────────────────────────────────────────────────

// sx_txn_locked answers a txn-* verb (§5.3): txn-begin at any voter;
// txn-read and the logged verbs (txn-intent, txn-record, txn-resolve) at the
// group's leaseholder only, `not-leaseholder` elsewhere.
fn sx_txn_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	if r := grp_clock_refusal(mut gs, g) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	if req.name == 'txn-begin' {
		t := gs.txn_begin_ts(group)
		sx_reply_locked(mut srv, c.id, stream, '[txn-begin-ok ts="${t.str()}" wall=${gs.host.wall_now()}]')
		return
	}
	st := gs.host.status(group) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	conn_id := c.id
	if req.name in ['txn-read', 'txn-push', 'txn-check'] {
		spawn grp_txn_read_wait(mut srv, mut gs, g, req, conn_id, stream)
		return
	}
	mut floor := GrpHlc{}
	if req.name == 'txn-intent' {
		if r := gs.stage_refusal(req) {
			sx_error_locked(mut srv, c.id, stream, r)
			return
		}
		floor = gs.intent_floor(group, req, st.term)
	} else if req.name == 'txn-resolve' && req.attr('status') == 'committed' {
		// the resolution's own stamp goes above the commit timestamp, and
		// with it every later entry of the group
		floor = grp_hlc_parse(req.attr('ts')) or { GrpHlc{} }
	}
	data := render_canonical(cx.mk_element(req)).bytes()
	spawn grp_append_wait(mut srv, mut gs, group, data, floor, conn_id, stream)
}

// grp_txn_read_wait serves a txn-read at T (§5.3): the read is marked in the
// timestamp cache first (no write proposed after it can be stamped at or
// below T), then waits until this leaseholder has applied every entry it
// proposed before it (none stamped at or below T is still in flight), then
// answers the stream's last seq at T, or a retry: another transaction's
// intent at or below T + max-offset (push), an entry in (T, T + max-offset]
// (uncertainty, at its stamp), a T below the timestamp window (too-old).
fn grp_txn_read_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, req cx.Element, conn_id int, stream i64) {
	r := match req.name {
		'txn-push' { gs.txn_push(g.name, req) }
		'txn-check' { gs.txn_check(g.name, req) }
		else { gs.txn_read(g.name, req) }
	}
	srv.mu.lock()
	if is_err_value(r) {
		sx_error_locked(mut srv, conn_id, stream, r)
	} else {
		sx_reply_locked(mut srv, conn_id, stream, render_canonical(r))
	}
	srv.mu.unlock()
}

fn (mut gs GroupServe) txn_read(group string, req cx.Element) cx.Node {
	t := grp_hlc_parse(req.attr('ts')) or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-read needs ts=<wall>.<logical>')
	}
	name := req.attr('stream')
	key := grp_stream_key(name)
	sh := key.bytes().hex()
	txn := req.attr('txn')
	gs.read_mark(group, sh, t)
	idx := gs.host.last_index(group)
	gs.host.wait_applied(group, idx, time.now().add(grp_append_timeout())) or {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}')
	}
	max := gs.host.max_offset()
	limit := GrpHlc{
		wall:    t.wall + max
		logical: t.logical
	}
	head := gs.stream_head(group, if key == '' { jrn_default_stream } else { key })
	mut gj := gs.journals[group] or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}') }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: journal closed')
	}
	ms := store_lookup(j.store_id) or {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: store gone')
	}
	if held := store_alias(ms, '${grp_intent_alias}${group}/${sh}') {
		f := held.fields()
		if f.len >= 2 && f[0] != txn {
			ist := grp_hlc_parse(f[1]) or { GrpHlc{} }
			if !limit.less(ist) {
				return grp_txn_push_refusal(held, 'another transaction\'s intent on the stream is within the read\'s uncertainty limit')
			}
		}
	}
	seq := grp_seq_at(ms, group, sh, head, t, grp_dropped_high(ms, group)) or {
		return grp_txn_retry('too-old', err.msg().all_after('too-old '), 'the read is below the timestamp window')
	}
	if seq < head {
		if next := grp_hlc_parse(store_alias(ms, '${grp_hlcs_alias}${group}/${sh}/${seq + 1}') or {
			''
		})
		{
			if !limit.less(next) {
				return grp_txn_retry('uncertainty', next.str(), 'an entry of the stream is stamped within max-offset above the read')
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'txn-read-ok'
		attrs: [
			cx.Attribute{
				name:  'seq'
				value: cx.sv_int(seq)
			},
			cx.Attribute{
				name:  'ts'
				value: cx.sv_of(t.str())
			},
		]
	})
}

// the group's store, read under its journal's lock: f(ms) answers
fn (mut gs GroupServe) with_store(group string, f fn (ms &MemStore) cx.Node) cx.Node {
	mut gj := gs.journals[group] or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}') }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: journal closed')
	}
	ms := store_lookup(j.store_id) or {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: store gone')
	}
	return f(ms)
}

// read_refusal answers the refusal of a linearizable read of stream `sname`
// of `group` while a transaction's intent holds it (§5.3 Reads that meet an
// intent), none when no intent does: refused as an append is, naming the
// holder, its stamp and its anchor group, so the reader pushes it and reads
// again — a read never answers without a committed transaction's append
fn (mut gs GroupServe) read_refusal(group string, sname string) ?cx.Node {
	held := gs.intent_held(group, sname)
	if held == '' {
		return none
	}
	return grp_txn_push_refusal(held, 'a transaction\'s intent holds the stream')
}

// intent_held answers the intent that holds stream `sname` of `group`
// (`<txn> <stamp> <anchor> …`), or '' when none does
fn (mut gs GroupServe) intent_held(group string, sname string) string {
	key := '${grp_intent_alias}${group}/${sname.bytes().hex()}'
	r := gs.with_store(group, fn [key] (ms &MemStore) cx.Node {
		return cx.mk_string(store_alias(ms, key) or { '' })
	})
	if is_err_value(r) || !r.is_scalar_node() {
		return ''
	}
	return r.string_value()
}

// txn_settle waits until this leaseholder has applied every entry it
// proposed: what it then reads is every write in flight before the call.
fn (mut gs GroupServe) txn_settle(group string) ! {
	idx := gs.host.last_index(group)
	gs.host.wait_applied(group, idx, time.now().add(grp_append_timeout()))!
}

// txn_settled answers, without waiting, whether this leaseholder has applied
// every entry it proposed (a simulation steps the hosts itself).
fn (mut gs GroupServe) txn_settled(group string) bool {
	return gs.host.applied_index(group) >= gs.host.last_index(group)
}

// txn_push answers a push of transaction txn= at its anchor group (§5.3
// Conflicts): its record as it stands — after aborting it when it is
// pending, or has no record, and its heartbeat (with no record, the intent's
// stamp intent-ts=) is older than grp_txn_expiry by this leaseholder's HLC.
// An expired staging record answers with `expired=true`: the pusher
// recovers it.
fn (mut gs GroupServe) txn_push(group string, req cx.Element) cx.Node {
	gs.txn_settle(group) or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}') }
	answer, abort := gs.txn_push_decide(group, req)
	if abort.len == 0 {
		return answer
	}
	res := gs.host.propose_stamped(group, abort, grp_append_timeout(), GrpHlc{}) or {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}')
	}
	doc := cx.parse(res) or { cx.Document{} }
	if doc.elements.len == 1 && is_err_value(doc.elements[0]) {
		// a final status was written meanwhile: answer it
		return gs.txn_push(group, req)
	}
	return answer
}

// txn_push_decide reads the pushed transaction's record (the caller has
// settled the group) and answers the push's answer and, when the push
// aborts it, the record entry to propose first (empty otherwise).
fn (mut gs GroupServe) txn_push_decide(group string, req cx.Element) (cx.Node, []u8) {
	txn := req.attr('txn')
	if txn == '' {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-push needs txn='), []u8{}
	}
	key := '${grp_txn_alias}${group}/${txn}'
	rec := gs.with_store(group, fn [key] (ms &MemStore) cx.Node {
		return store_str(store_alias(ms, key) or { '' })
	})
	if is_err_value(rec) {
		return rec, []u8{}
	}
	text := rec.string_value()
	f := text.fields()
	now := gs.host.hlc_now()
	status := if f.len > 0 { f[0] } else { 'absent' }
	beat := if f.len > 2 {
		grp_hlc_parse(f[2]) or { GrpHlc{} }
	} else {
		grp_hlc_parse(req.attr('intent-ts')) or { GrpHlc{} }
	}
	expired := now.wall - beat.wall > grp_txn_expiry
	if status in ['pending', 'absent'] && expired {
		ts := if f.len > 1 { f[1] } else { beat.str() }
		return grp_record_node('txn-push-ok', 'aborted ${ts} ${now.str()}'), '[txn-record group="${group}" txn="${txn}" status=aborted ts="${ts}"]'.bytes()
	}
	mut out := grp_record_node('txn-push-ok', if text == '' { 'absent' } else { text })
	mut el := out.element()
	ex := if expired { 'true' } else { 'false' }
	el.attrs << cx.Attribute{
		name:  'expired'
		value: cx.sv_of(ex)
	}
	return cx.mk_element(el), []u8{}
}

// txn_check answers whether this group holds transaction txn='s intent on
// stream= at a stamp at or below ts= (§5.3 Recovery), after raising the
// stream's timestamp cache above ts=: an intent still in flight is stamped
// above it and can never count later.
fn (mut gs GroupServe) txn_check(group string, req cx.Element) cx.Node {
	txn := req.attr('txn')
	t := grp_hlc_parse(req.attr('ts')) or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: txn-check needs ts=<wall>.<logical>')
	}
	sh := grp_stream_key(req.attr('stream')).bytes().hex()
	gs.read_mark(group, sh, t)
	gs.txn_settle(group) or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}') }
	key := '${grp_intent_alias}${group}/${sh}'
	rkey := '${grp_txnres_alias}${group}/${txn}'
	return gs.with_store(group, fn [key, rkey, sh, txn, t] (ms &MemStore) cx.Node {
		held := store_alias(ms, key) or { '' }
		f := held.fields()
		mut ok := f.len >= 2 && f[0] == txn && !t.less(grp_hlc_parse(f[1]) or { GrpHlc{} })
		if !ok {
			// resolved as committed ahead of the anchor's record: held at its
			// stamp (§5.3 What the coordinator owes)
			for m in (store_alias(ms, rkey) or { '' }).fields() {
				if m.all_before('@') == sh {
					st := grp_hlc_parse(m.all_after('@')) or { continue }
					if !t.less(st) {
						ok = true
					}
				}
			}
		}
		held_s := if ok { 'true' } else { 'false' }
		return cx.mk_element(cx.Element{
			name:  'txn-check-ok'
			attrs: [cx.Attribute{
				name:  'held'
				value: cx.sv_of(held_s)
			}]
		})
	})
}
