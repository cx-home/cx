module store

import code { crypto_random_octets, is_err_value, mk_err, new_env, render_canonical }
import cx
import os
import time

// store_shred_reach.v — shred reach (cx-private#2035 row D3; the design §4.9,
// cx-private#784 issuecomment-6171102024): an erasure of a subject in an
// aggregate reaches every substrate the aggregate touched — the nodes of its
// group, a moved-from node, a cold object, a registered offline replica — and
// each substrate's shred is a [shred-report … status=destroyed|held] entry of
// the placement journal (cx:placement, tenant system), next to the
// [substrate …] entries that name the reach (row D2).
//
//   [shred-start tenant= stream= erasure= at=]   the erasure; its reach is the
//       aggregate's substrates at that position of the placement
//   [shred-report tenant= stream= erasure= kind= id= status=]   one per substrate
//   [shred-overdue tenant= stream= erasure= kind= id=]   the loud alert: no
//       report 24 h after the erasure (written once; the pass answers it until
//       the report lands)
//
// A legal hold (CXER4621) blocks every step: the erasure answers the hold's
// refusal, nothing is destroyed, and every substrate reports `held`.

// the reach bound: a substrate with no report this long after the erasure is overdue
pub const grp_shred_reach_bound = i64(24 * 3600)

// how long a live voter that has not applied the walk yet is asked again
const grp_shred_status_wait = 5 * time.second

// ShredReach — one erasure of `subject` in aggregate `tenant`/`stream`
pub struct ShredReach {
pub:
	tenant  string
	stream  string
	subject string
	erasure string // the erase request token every substrate's walk carries
	actor   string
	auth    string
	at      i64 // unix seconds
}

// ShredCustody — how this process reaches each substrate's copy:
// '<kind> <id>' -> the journal of the store holding it (node, moved-from,
// replica, cold); a cold object's directory, deleted once it is shredded; the
// registered replicas that pulled since the erasure (an offline replica is
// shredded when it next pulls); and the substrate whose journal carries the
// aggregate's legal holds (the leaseholder; the first node when '')
pub struct ShredCustody {
pub mut:
	journals map[string]cx.Node
	roots    map[string]string
	pulled   map[string]bool
	origin   string
	// erasure -> subject: the journaled erase record's, on the origin (the
	// placement never names a subject)
	subjects map[string]string
}

fn (c ShredCustody) subject_of(erasure string) string {
	return c.subjects[erasure] or { '' }
}

fn grp_shred_key(ev cx.Element) string {
	return '${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}\x00${ev.attr('erasure')}'
}

fn grp_shred_el(name string, r ShredReach, kind string, id string, status string) cx.Node {
	mut a := {
		'tenant':  r.tenant
		'stream':  r.stream
		'erasure': r.erasure
	}
	if name == 'shred-start' {
		a['at'] = '${r.at}'
	} else {
		a['kind'] = kind
		a['id'] = id
	}
	if status != '' {
		a['status'] = status
	}
	return grp_el(name, a)
}

// shred_reports — erasure `erasure` of aggregate `tenant`/`stream`: each
// substrate that reported, as '<kind> <id> <status>', sorted
pub fn (mut p GrpPlacement) shred_reports(tenant string, stream string, erasure string) []string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	pre := '${tenant}\x00${grp_stream_key(stream)}\x00${erasure}\x00'
	mut out := []string{}
	for k, st in p.reports {
		if k.starts_with(pre) {
			out << '${k[pre.len..].replace('\x00', ' ')} ${st}'
		}
	}
	out.sort()
	return out
}

// shred_pending — the erasure's reach (each '<kind> <id>') with no report yet;
// false when the placement records no such erasure
fn (mut p GrpPlacement) shred_pending(key string) ([]string, i64, bool) {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	at := p.shreds[key] or { return []string{}, 0, false }
	sc := p.scope[key] or { []string{} }
	return sc.filter('${key}\x00${it}' !in p.reports).map(it.replace('\x00', ' ')), at, true
}

fn (mut p GrpPlacement) shred_keys() []string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut ks := p.shreds.keys()
	ks.sort()
	return ks
}

fn (mut p GrpPlacement) shred_overdue(key string) bool {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return key in p.overdue
}

// grp_place_note appends one entry to the placement journal at the
// placement's position, read again on a stale one
fn grp_place_note(ph cx.Node, mut place GrpPlacement, ev cx.Node) ! {
	grp_move_done(ph, mut place, ev)!
	grp_placement_fold_journal(mut place, ph)
}

// grp_shred_one runs the erasure on one substrate: 'destroyed', 'held', or
// '' while the substrate cannot be reached yet (no custody, an offline
// replica, a walk that failed — the next pass re-drives it)
fn grp_shred_one(r ShredReach, sub string, mut c ShredCustody) string {
	kind := sub.all_before(' ')
	id := sub.all_after(' ')
	jh := c.journals[sub] or { return '' }
	if kind == 'replica' && !(c.pulled[id] or { false }) {
		return ''
	}
	mut env := new_env()
	res := journal_stdlib_builtin_env('journal-erase-subject', [jh, store_str(r.subject),
		cx.mk_map([cx.mk_entry('actor', cx.mk_string(r.actor)),
			cx.mk_entry('authority', cx.mk_string(r.auth))]),
		cx.mk_map([cx.mk_entry('request', cx.mk_string(r.erasure))])], mut env) or { return '' }
	code_ := grp_err_code(res)
	if code_ == jrn_err_held {
		return 'held'
	}
	if code_ != '' {
		return ''
	}
	if kind == 'cold' {
		// the last custody is gone: the shredded cold object is deleted
		if dir := c.roots[sub] {
			os.rmdir_all(dir) or { return '' }
		}
	}
	return 'destroyed'
}

fn grp_err_code(n cx.Node) string {
	if n.is_element() && n.element().name == 'error' {
		return n.element().attr('code')
	}
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'code' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// grp_shred_drive runs the erasure on every substrate in its reach with no
// report yet and records each one reached
fn grp_shred_drive(ph cx.Node, mut place GrpPlacement, r ShredReach, mut c ShredCustody) ! {
	key := '${r.tenant}\x00${grp_stream_key(r.stream)}\x00${r.erasure}'
	pending, _, _ := place.shred_pending(key)
	for sub in pending {
		st := grp_shred_one(r, sub, mut c)
		if st != '' {
			grp_place_note(ph, mut place, grp_shred_el('shred-report', r, sub.all_before(' '),
				sub.all_after(' '), st))!
		}
	}
}

// grp_shred_reach_start — `erase-subject` across the aggregate's reach: the
// legal holds on the origin are checked first (a binding hold: every substrate
// reports held and the answer is the CXER4621 refusal); then the erasure is
// recorded in the placement and driven to every substrate. A re-run of a
// recorded erasure only re-drives the substrates with no report.
pub fn grp_shred_reach_start(ph cx.Node, mut place GrpPlacement, r ShredReach, mut c ShredCustody) cx.Node {
	grp_placement_fold_journal(mut place, ph)
	c.subjects[r.erasure] = r.subject
	key := '${r.tenant}\x00${grp_stream_key(r.stream)}\x00${r.erasure}'
	_, _, started := place.shred_pending(key)
	if !started {
		grp_place_note(ph, mut place, grp_shred_el('shred-start', r, '', '', '')) or {
			return mk_err('cx-err:CXER1120',
				'shred reach: the placement journal refused the erasure: ${err.msg()}')
		}
	}
	mut origin := c.origin
	if origin == '' {
		subs := place.substrates_of(r.tenant, r.stream).filter(it.starts_with('node '))
		origin = if subs.len > 0 { subs[0] } else { '' }
	}
	if oh := c.journals[origin] {
		mut j, errn, ok := jrn_get_open(oh)
		if !ok {
			return errn
		}
		_, hold, found := jrn_erase_binding_hold(mut j, r.subject, []string{}) or {
			return mk_err('cx-err:CXER4620', 'E_ERASURE_HOLD_INVALID: ${err.msg()}')
		}
		if found {
			pending, _, _ := place.shred_pending(key)
			for sub in pending {
				grp_place_note(ph, mut place, grp_shred_el('shred-report', r, sub.all_before(' '),
					sub.all_after(' '), 'held')) or {
					return mk_err('cx-err:CXER1120', 'shred reach: ${err.msg()}')
				}
			}
			return jrn_erase_held_err(hold, r.subject)
		}
	}
	grp_shred_drive(ph, mut place, r, mut c) or {
		return mk_err('cx-err:CXER1120', 'shred reach: ${err.msg()}')
	}
	return cx.mk_element(cx.Element{
		name:  'shred-reach'
		attrs: [cx.Attribute{
			name:  'erasure'
			value: cx.sv_of(r.erasure)
		}]
	})
}

// grp_shred_reach_check — the scheduled shred-reach pass at `now` (unix
// seconds): every recorded erasure re-drives its substrates with no report;
// one still with no report 24 h after the erasure is overdue — a
// [shred-overdue] entry once, and in the answer ('<tenant> <stream>
// <erasure> <kind> <id>') at every pass until its report lands
pub fn grp_shred_reach_check(ph cx.Node, mut place GrpPlacement, now i64, mut c ShredCustody) []string {
	grp_placement_fold_journal(mut place, ph)
	mut out := []string{}
	for key in place.shred_keys() {
		f := key.split('\x00')
		if f.len != 3 {
			continue
		}
		pending0, at, _ := place.shred_pending(key)
		if pending0.len == 0 {
			continue
		}
		r := ShredReach{
			tenant:  f[0]
			stream:  f[1]
			subject: c.subject_of(f[2])
			erasure: f[2]
			actor:   'store:shred-reach'
			auth:    'cx:erasure'
			at:      at
		}
		if r.subject != '' {
			grp_shred_drive(ph, mut place, r, mut c) or {}
		}
		pending, _, _ := place.shred_pending(key)
		if now - at < grp_shred_reach_bound {
			continue
		}
		for sub in pending {
			okey := '${key}\x00${sub.replace(' ', '\x00')}'
			if !place.shred_overdue(okey) {
				grp_place_note(ph, mut place, grp_shred_el('shred-overdue', r, sub.all_before(' '),
					sub.all_after(' '), '')) or {}
			}
			out << '${f[0]} ${f[1]} ${f[2]} ${sub}'
		}
	}
	return out
}

// ── the substrate writers (row D2's entries, written where the aggregate
//    first touches a substrate) ──

fn grp_substrate_note(ph cx.Node, mut place GrpPlacement, name string, tenant string, stream string, kind string, id string) ! {
	grp_place_note(ph, mut place, grp_substrate_el(name, tenant, stream, kind, id))!
}

// grp_substrates_note_group — the aggregate is placed in `group`: each voter
// not yet named is a `node` substrate
pub fn grp_substrates_note_group(ph cx.Node, mut place GrpPlacement, tenant string, stream string, group string) ! {
	grp_placement_fold_journal(mut place, ph)
	have := place.substrates_of(tenant, stream)
	for v in place.group_voters(group) {
		if 'node ${v}' !in have {
			grp_substrate_note(ph, mut place, 'substrate', tenant, stream, 'node', v)!
		}
	}
}

// grp_substrates_note_move — a move of the aggregate from `from` to `to` is
// done: a voter of `from` outside `to` keeps a moved-from copy until its
// cleanup (its `node` entry gone, a `moved-from` one written); each voter of
// `to` is a `node`
pub fn grp_substrates_note_move(ph cx.Node, mut place GrpPlacement, tenant string, stream string, from string, to string) ! {
	grp_placement_fold_journal(mut place, ph)
	have := place.substrates_of(tenant, stream)
	tv := place.group_voters(to)
	for v in place.group_voters(from) {
		if v in tv {
			continue
		}
		if 'node ${v}' in have {
			grp_substrate_note(ph, mut place, 'substrate-gone', tenant, stream, 'node', v)!
		}
		if 'moved-from ${v}' !in have {
			grp_substrate_note(ph, mut place, 'substrate', tenant, stream, 'moved-from', v)!
		}
	}
	for v in tv {
		if 'node ${v}' !in have {
			grp_substrate_note(ph, mut place, 'substrate', tenant, stream, 'node', v)!
		}
	}
}

// ── shred reach on daemons (the design §4.9 steps 1–3) ──
//
// [$store:shred-reach $store $tenant $stream $subject $opts] (a cx-store+xsp://
// handle) runs the erasure in each group holding a copy of the aggregate —
// the group holding the tenant's legal holds first (a hold binds there before
// anything is destroyed), then its group, then the group a move left
// moved-from copies in — as a [group-erase …] the
// leaseholder proposes into the group's log: every voter applies the
// [shred-walk …] entry by running the erase walk on its own store (a voter
// down at the time applies it from its log when it is back; a walk is
// idempotent per request). Each substrate's daemon is then asked whether its
// store records the erasure ([group-shred-status …]), and each one that does
// gets its [shred-report status=destroyed]. A substrate that does not answer
// stays pending; running the same request again re-drives it.

fn (mut p GrpPlacement) last_move(tenant string, stream string) ?GrpMove {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.moves['${tenant}\x00${grp_stream_key(stream)}'] or { return none }
}

fn (mut p GrpPlacement) shred_count(key string, status string) int {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut n := 0
	for k, st in p.reports {
		if k.starts_with('${key}\x00') && st == status {
			n++
		}
	}
	return n
}

// apply_shred — a voter applies [shred-walk tenant= stream= subject= request=
// actor= authority=]: the erase walk on its own store, the group's applied
// index with it; it answers the walk's report (or its refusal: CXER4621 under
// a legal hold this voter holds)
fn (mut gs GroupServe) apply_shred(group string, e GrpEntry, req cx.Element, h cx.Node) string {
	mut env := new_env()
	res := jrn_erase_subject([h, store_str(req.attr('subject')),
		cx.mk_map([cx.mk_entry('actor', cx.mk_string(req.attr('actor'))),
			cx.mk_entry('authority', cx.mk_string(req.attr('authority')))]),
		cx.mk_map([cx.mk_entry('request', cx.mk_string(req.attr('request')))])], mut env) or {
		mk_err(sx_err_group, 'group ${group}: the erase walk answered nothing')
	}
	j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	store_flush_hold(mut ms)
	gs.rid_slot(mut ms, group, e.index, '')
	gs.stamp_slot(mut ms, group, e.index, []string{}, GrpHlc{})
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: store flush failed: ${err.msg()}'))
	}
	return render_canonical(res)
}

// sx_group_erase_locked serves [group-erase group= tenant= stream= subject=
// request= actor= authority=] (class admin) at the group's leaseholder: the
// [shred-walk …] proposed into the group's log, the answer once it applied here
fn sx_group_erase_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	for a in ['subject', 'request', 'actor', 'authority'] {
		if req.attr(a) == '' {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
				'E_XSP_STORE_BODY: group-erase needs ${a}='))
			return
		}
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	step := cx.Element{
		name:  'shred-walk'
		attrs: req.attrs.filter(it.name != 'group')
	}
	data := render_canonical(cx.mk_element(step)).bytes()
	conn_id := c.id
	spawn grp_append_wait(mut srv, mut gs, group, data, GrpHlc{}, conn_id, stream)
}

// sx_group_shred_status_locked serves [group-shred-status group= subject=
// request=] (class admin) at any voter: [group-shred-status group= node=
// status=destroyed|none] — whether this daemon's store of `group` records the
// erasure `request` of `subject`
fn sx_group_shred_status_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	if gs == unsafe { nil } {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	mut gj := gs.journals[group] or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	gj.mu.@lock()
	h := gj.attach() or {
		gj.mu.unlock()
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, err.msg()))
		return
	}
	mut j, _, ok := jrn_get_open(h)
	mut found := false
	if ok {
		_, _, found = jrn_erasure_record_for(mut j, req.attr('subject'), req.attr('request'))
	}
	gj.mu.unlock()
	sx_reply_locked(mut srv, c.id, stream, render_canonical(grp_el('group-shred-status', {
		'group':  group
		'node':   '${gs.node}'
		'status': if found { 'destroyed' } else { 'none' }
	})))
}

// store_shred_reach — [$store:shred-reach $store $tenant $stream $subject $opts]
// ($opts: request (minted when absent), actor, authority): answers
// [shred-reach erasure= destroyed= held= pending=], or the CXER4621 refusal
// of a legal hold (every substrate then reports held)
fn store_shred_reach(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: shred-reach expects ($store $tenant $stream $subject {request: actor: authority:})'
	if args.len < 5 || !args[1].is_scalar_node() || !args[2].is_scalar_node()
		|| !args[3].is_scalar_node() {
		return mk_err('cx-err:CXER0108', usage)
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: shred-reach is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	tenant := args[1].string_value()
	stream := args[2].string_value()
	subject := args[3].string_value()
	actor := jrn_map_get(args[4], 'actor') or { '' }
	auth := jrn_map_get(args[4], 'authority') or { '' }
	if subject == '' || actor == '' || auth == '' {
		return mk_err('cx-err:CXER0108', usage)
	}
	mut request := jrn_map_get(args[4], 'request') or { '' }
	if request == '' {
		rb := crypto_random_octets(16) or { []u8{} }
		if rb.len < 16 {
			return mk_err('cx-err:CXER0108', 'shred-reach could not mint the request token')
		}
		request = 'shred-${rb.hex()}'
	}
	fail := fn (m string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: shred-reach: ${m}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	// the placement is read at its leaseholder: one that just died answers
	// nothing until the next one leads
	group := grp_place_group_of(ph, mut place, tenant, stream)
	if group == '' {
		return fail('the placement routes `${stream}` of tenant ${tenant} to no group')
	}
	grp_substrates_note_group(ph, mut place, tenant, stream, group) or { return fail(err.msg()) }
	r := ShredReach{
		tenant:  tenant
		stream:  stream
		subject: subject
		erasure: request
		actor:   actor
		auth:    auth
		at:      time.now().unix()
	}
	key := '${tenant}\x00${grp_stream_key(stream)}\x00${request}'
	_, _, started := place.shred_pending(key)
	if !started {
		grp_place_note(ph, mut place, grp_shred_el('shred-start', r, '', '', '')) or {
			return fail(err.msg())
		}
	}
	mut from := ''
	if mv := place.last_move(tenant, stream) {
		if mv.from != group {
			from = mv.from
		}
	}
	// the group the placement routes the tenant's legal holds to goes first:
	// its voters hold the hold stream, so a hold binds there before any
	// group destroys a copy; then the aggregate's group, then the group a
	// move left moved-from copies in
	mut groups := []string{}
	for g in [place.group_for(tenant, jrn_hold_stream), group, from] {
		if g != '' && g !in groups {
			groups << g
		}
	}
	body := 'tenant="${tenant}" stream="${stream}" subject="${subject}" request="${request}" actor="${actor}" authority="${auth}"'
	for g in groups {
		ans := grp_send_lease(ms, place.group_voters(g), 'group-erase',
			'[group-erase group="${g}" ${body}]')
		if is_err_value(ans) && grp_err_code(ans) == jrn_err_held {
			// a hold binds: nothing past this group is erased, every substrate reports held
			pending, _, _ := place.shred_pending(key)
			for sub in pending {
				grp_place_note(ph, mut place, grp_shred_el('shred-report', r, sub.all_before(' '),
					sub.all_after(' '), 'held')) or { return fail(err.msg()) }
			}
			return ans
		}
	}
	grp_shred_ask_daemons(ms, ph, mut place, r, group, from) or { return fail(err.msg()) }
	grp_shred_cold(ph, mut place, r) or { return fail(err.msg()) }
	left, _, _ := place.shred_pending(key)
	return grp_el('shred-reach', {
		'erasure':   request
		'destroyed': '${place.shred_count(key, 'destroyed')}'
		'held':      '${place.shred_count(key, 'held')}'
		'pending':   '${left.len}'
	})
}

// ── a registered offline replica (the design §4.8 and §4.9 step 4) ──
//
// [$store:register-replica $store $tenant $stream $id] (a cx-store+xsp://
// handle, at any daemon): a replica holding its own copy of the aggregate is
// a [substrate kind=replica id=] of the placement, written through the
// placement group, so every shred of the aggregate from then on names it.
// A shred while it is offline leaves it pending (and overdue at 24 h).
// [$store:replica-pull $store $tenant $stream $replica {id:}] is its pull:
// the erasures the aggregate's group recorded (its cx:erasure stream, read at
// the leaseholder) run on the replica's own journal, each under its request
// token (a record applied before answers deduped), and for each erasure of
// the aggregate that names the replica with no report yet, its
// [shred-report kind=replica status=destroyed|held] is written to the
// placement through the daemon it pulled from.

// grp_place_group_of folds the placement read at its leaseholder (waiting
// out one that just died) and answers the group `stream` of `tenant` is
// routed to ('' when none)
fn grp_place_group_of(ph cx.Node, mut place GrpPlacement, tenant string, stream string) string {
	mut group := ''
	read_until := time.now().add(grp_send_lease_budget)
	for {
		grp_placement_fold_journal(mut place, ph)
		group = place.group_for(tenant, stream)
		if group != '' || time.now() > read_until {
			break
		}
		time.sleep(200 * time.millisecond)
	}
	return group
}

// grp_erase_record_of — an entry of a cx:erasure stream: its erase-subject's
// subject, request, actor and authority
fn grp_erase_record_of(entry cx.Node) ?(string, string, string, string) {
	if !entry.is_element() {
		return none
	}
	ee := entry.element()
	for ch in ee.items {
		if ch.is_element() && ch.element().name == 'event' && ch.element().items.len > 0 {
			p := ch.element().items[0]
			if p.is_element() && p.element().name == 'erase-subject' {
				pe := p.element()
				return jrn_erase_child_text(pe, 'subject'), jrn_erase_child_text(pe, 'request'), jrn_entry_attr(ee,
					'actor'), jrn_entry_attr(ee, 'authority')
			}
		}
	}
	return none
}

// store_shred_remote — a refusal unless `h` is a cx-store+xsp:// handle
fn store_shred_remote(h cx.Node, verb string) ?cx.Node {
	ms, errn, ok := store_get_open(h)
	if !ok {
		return errn
	}
	if !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: ${verb} is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	return none
}

// store_register_replica — [$store:register-replica $store $tenant $stream $id]:
// answers [replica-registered tenant= stream= id=]
fn store_register_replica(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: register-replica expects ($store $tenant $stream $id)'
	if args.len < 4 || !args[1].is_scalar_node() || !args[2].is_scalar_node()
		|| !args[3].is_scalar_node() {
		return mk_err('cx-err:CXER0108', usage)
	}
	if e := store_shred_remote(args[0], 'register-replica') {
		return e
	}
	tenant := args[1].string_value()
	stream := args[2].string_value()
	id := args[3].string_value()
	if tenant == '' || stream == '' || id == '' || id.contains(' ') || id.contains('/') {
		return mk_err('cx-err:CXER0108',
			'${usage}: the replica id is a non-empty name without a space or `/`')
	}
	fail := fn (m string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: register-replica: ${m}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	group := grp_place_group_of(ph, mut place, tenant, stream)
	if group == '' {
		return fail('the placement routes `${stream}` of tenant ${tenant} to no group')
	}
	// the aggregate's nodes are named first: a shred's reach is every substrate
	grp_substrates_note_group(ph, mut place, tenant, stream, group) or { return fail(err.msg()) }
	if 'replica ${id}' !in place.substrates_of(tenant, stream) {
		grp_substrate_note(ph, mut place, 'substrate', tenant, stream, 'replica', id) or {
			return fail(err.msg())
		}
	}
	return grp_el('replica-registered', {
		'tenant': tenant
		'stream': stream
		'id':     id
	})
}

// store_replica_pull — [$store:replica-pull $store $tenant $stream $replica {id:}]:
// answers [replica-pull id= erasures= applied= held= reported=]
fn store_replica_pull(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: replica-pull expects ($store $tenant $stream $replica {id:})'
	if args.len < 5 || !args[1].is_scalar_node() || !args[2].is_scalar_node() {
		return mk_err('cx-err:CXER0108', usage)
	}
	if e := store_shred_remote(args[0], 'replica-pull') {
		return e
	}
	tenant := args[1].string_value()
	stream := args[2].string_value()
	id := jrn_map_get(args[4], 'id') or { '' }
	if tenant == '' || stream == '' || id == '' {
		return mk_err('cx-err:CXER0108', usage)
	}
	rj, rerr, rok := jrn_get_open(args[3])
	if !rok {
		return rerr
	}
	if rj.tenant != tenant {
		return mk_err('cx-err:CXER0108',
			'${usage}: the replica journal is tenant `${rj.tenant}`, not `${tenant}`')
	}
	fail := fn (m string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: replica-pull: ${m}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	group := grp_place_group_of(ph, mut place, tenant, stream)
	if group == '' {
		return fail('the placement routes `${stream}` of tenant ${tenant} to no group')
	}
	if 'replica ${id}' !in place.substrates_of(tenant, stream) {
		return fail('replica `${id}` is not registered for `${stream}` of tenant ${tenant}')
	}
	gh := grp_move_journal(args[0], tenant, group, place.group_voters(group)) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([gh]) or {}
	}
	ents := grp_move_read(gh, jrn_erase_stream, 1) or { []cx.Node{} }
	mut status := map[string]string{} // request -> destroyed | held
	mut applied := 0
	mut held := 0
	mut records := 0
	for ent in ents {
		subject, request, actor, auth := grp_erase_record_of(ent) or { continue }
		if subject == '' || request == '' || request in status {
			continue
		}
		records++
		mut env := new_env()
		res := journal_stdlib_builtin_env('journal-erase-subject', [args[3], store_str(subject),
			cx.mk_map([cx.mk_entry('actor', cx.mk_string(actor)),
				cx.mk_entry('authority', cx.mk_string(auth))]),
			cx.mk_map([cx.mk_entry('request', cx.mk_string(request))])], mut env) or {
			return fail('the erase walk on the replica answered nothing')
		}
		code_ := grp_err_code(res)
		if code_ == jrn_err_held {
			held++
			status[request] = 'held'
			continue
		}
		if is_err_value(res) {
			return res
		}
		if res.is_element() && res.element().name != 'deduped' {
			applied++
		}
		status[request] = 'destroyed'
	}
	mut reported := 0
	mut reqs := status.keys()
	reqs.sort()
	for request in reqs {
		key := '${tenant}\x00${grp_stream_key(stream)}\x00${request}'
		pending, _, started := place.shred_pending(key)
		if !started || 'replica ${id}' !in pending {
			continue
		}
		r := ShredReach{
			tenant:  tenant
			stream:  stream
			erasure: request
		}
		grp_place_note(ph, mut place, grp_shred_el('shred-report', r, 'replica', id,
			status[request])) or { return fail(err.msg()) }
		reported++
	}
	return grp_el('replica-pull', {
		'id':       id
		'erasures': '${records}'
		'applied':  '${applied}'
		'held':     '${held}'
		'reported': '${reported}'
	})
}

// grp_shred_ask_daemons asks each pending node / moved-from substrate of
// erasure `r` whether its store records the erasure ([group-shred-status …]
// at that daemon) and writes its [shred-report status=destroyed] when it
// does; it answers how many it reported. A voter applies the walk when its
// log reaches it: a live voter that does not record it yet is asked again
// for a while; one that does not answer stays pending. A cold object and a
// replica are reached their own way.
fn grp_shred_ask_daemons(ms &MemStore, ph cx.Node, mut place GrpPlacement, r ShredReach, group string, from string) !int {
	key := '${r.tenant}\x00${grp_stream_key(r.stream)}\x00${r.erasure}'
	pending, _, _ := place.shred_pending(key)
	mut reported := 0
	for sub in pending {
		kind := sub.all_before(' ')
		id := sub.all_after(' ')
		g := match kind {
			'node' { group }
			'moved-from' { from }
			else { '' }
		}

		if g == '' {
			continue
		}
		mut done := false
		deadline := time.now().add(grp_shred_status_wait)
		for !done && time.now() < deadline {
			st, sok := xcl_exchange(grp_lease_peer(ms.remote, id), 'group-shred-status',
				'[group-shred-status group="${g}" subject="${r.subject}" request="${r.erasure}"]')
			if !sok || is_err_value(st) || !st.is_element() {
				break
			}
			if st.element().attr('status') == 'destroyed' {
				done = true
			} else {
				time.sleep(100 * time.millisecond)
			}
		}
		if done {
			grp_place_note(ph, mut place, grp_shred_el('shred-report', r, kind, id, 'destroyed'))!
			reported++
		}
	}
	return reported
}

// grp_group_erasures — the erasures `group`'s cx:erasure stream records, read
// at its leaseholder: request -> [subject, actor, authority]
fn grp_group_erasures(sh cx.Node, tenant string, group string, voters []string) map[string][]string {
	mut out := map[string][]string{}
	gh := grp_move_journal(sh, tenant, group, voters) or { return out }
	defer {
		jrn_close([gh]) or {}
	}
	for ent in grp_move_read(gh, jrn_erase_stream, 1) or { []cx.Node{} } {
		subject, request, actor, auth := grp_erase_record_of(ent) or { continue }
		if subject != '' && request != '' && request !in out {
			out[request] = [subject, actor, auth]
		}
	}
	return out
}

// ── the 24 h bound across daemons (the design §4.9 step 6) ──
//
// [$store:shred-reach-check $store {now:}] is the scheduled pass over the
// placement: for every erasure with a substrate not reported, the subject
// is read from the cx:erasure stream of the group that holds the aggregate
// (or of the group a move left a moved-from copy in), and each pending node
// or moved-from daemon is asked again (a voter that was down applied the
// walk from its log once back); a substrate still unreported 24 h after the
// erasure gets one [shred-overdue] entry — the loud alert — and is named in
// the answer at every pass until its report lands (a replica's when it
// pulls). `now` (unix seconds) defaults to the wall clock. It answers
// [shred-reach-check erasures= reported= overdue= [overdue tenant= stream=
// erasure= kind= id=]…].
fn store_shred_reach_check(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: shred-reach-check expects ($store {now:})'
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', usage)
	}
	if e := store_shred_remote(args[0], 'shred-reach-check') {
		return e
	}
	ms, _, _ := store_get_open(args[0])
	mut now := time.now().unix()
	if args.len > 1 {
		if v := jrn_map_get(args[1], 'now') {
			if v.len == 0 || !v.bytes().all(it.is_digit()) {
				return mk_err('cx-err:CXER0108', '${usage}: now is unix seconds')
			}
			now = v.i64()
		}
	}
	fail := fn (m string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: shred-reach-check: ${m}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	grp_placement_fold_journal(mut place, ph)
	mut seen := map[string]map[string][]string{} // tenant\0group -> its erasures
	mut erasures := 0
	mut reported := 0
	mut overdue := []cx.Node{}
	for key in place.shred_keys() {
		f := key.split('\x00')
		if f.len != 3 {
			continue
		}
		pending0, at, _ := place.shred_pending(key)
		if pending0.len == 0 {
			continue
		}
		erasures++
		group := place.group_for(f[0], f[1])
		mut from := ''
		if mv := place.last_move(f[0], f[1]) {
			if mv.from != group {
				from = mv.from
			}
		}
		mut rec := []string{}
		for g in [group, from] {
			if g == '' || rec.len > 0 {
				continue
			}
			sk := '${f[0]}\x00${g}'
			if sk !in seen {
				seen[sk] = grp_group_erasures(args[0], f[0], g, place.group_voters(g))
			}
			rec = seen[sk][f[2]] or { []string{} }
		}
		r := ShredReach{
			tenant:  f[0]
			stream:  f[1]
			subject: if rec.len > 0 { rec[0] } else { '' }
			erasure: f[2]
			actor:   if rec.len > 0 { rec[1] } else { '' }
			auth:    if rec.len > 0 { rec[2] } else { '' }
			at:      at
		}
		if r.subject != '' {
			reported += grp_shred_ask_daemons(ms, ph, mut place, r, group, from) or {
				return fail(err.msg())
			}
			reported += grp_shred_cold(ph, mut place, r) or { return fail(err.msg()) }
		}
		if now - at < grp_shred_reach_bound {
			continue
		}
		pending, _, _ := place.shred_pending(key)
		for sub in pending {
			okey := '${key}\x00${sub.replace(' ', '\x00')}'
			if !place.shred_overdue(okey) {
				grp_place_note(ph, mut place, grp_shred_el('shred-overdue', r, sub.all_before(' '),
					sub.all_after(' '), '')) or { return fail(err.msg()) }
			}
			overdue << grp_el('overdue', {
				'tenant':  f[0]
				'stream':  f[1]
				'erasure': f[2]
				'kind':    sub.all_before(' ')
				'id':      sub.all_after(' ')
			})
		}
	}
	head := grp_el('shred-reach-check', {
		'erasures': '${erasures}'
		'reported': '${reported}'
		'overdue':  '${overdue.len}'
	})
	mut el := *head.element()
	el.items = overdue
	return cx.mk_element(el)
}

// ── a cold copy (the design §4.7 and §4.9 step 3) ──
//
// [$store:cold-copy $store $tenant $stream $object {encrypt-key-id:}] reads
// the aggregate at its group's leaseholder and writes its entries to a cold
// object — a file:// store sealed under the tenant's key `encrypt-key-id`
// (each subject's payloads under that subject's key, so the object holds no
// payload in plain text) — and names it in the placement:
// [substrate kind=cold id=<key id>@<object url>] (the key id names the key,
// it is not the key). A shred of the aggregate crypto-shreds the object (the
// erase walk there destroys the subject's key) and then deletes it, the last
// custody being gone; a legal hold blocks it as everywhere. Object storage
// other than file:// is the cold tier's own slice.

// grp_cold_open opens cold object `id` ('<key id>@file://<dir>') and attaches
// `tenant`: the store handle, the journal handle and the object's directory
fn grp_cold_open(id string, tenant string, create bool) !(cx.Node, cx.Node, string) {
	kid := id.all_before('@')
	url := id.all_after('@')
	if kid == '' || kid == id || !url.starts_with('file://') {
		return error('cold object `${id}` is not <key id>@file://<dir>')
	}
	dir := url['file://'.len..]
	if !create && !os.exists(dir) {
		return error('cold object ${url} is gone')
	}
	sh := store_open_impl(url, '', '', false, true, {
		'encrypt-key-id': kid
	})
	if is_err_value(sh) {
		return error('cannot open cold object ${url}: ${render_canonical(sh)}')
	}
	jh := journal_stdlib_builtin('journal-attach', [sh, store_str(tenant)]) or {
		return error('cannot attach tenant ${tenant} in ${url}')
	}
	if is_err_value(jh) {
		return error('cannot attach tenant ${tenant} in ${url}: ${render_canonical(jh)}')
	}
	return sh, jh, dir
}

fn grp_cold_close(sh cx.Node, jh cx.Node) {
	jrn_close([jh]) or {}
	store_stdlib_builtin_inner('store-close', [sh]) or { cx.mk_string('') }
}

// grp_shred_cold crypto-shreds and deletes each pending cold object of
// erasure `r`, writing its report; it answers how many it reported. An
// object that cannot be reached stays pending (the check re-drives it).
fn grp_shred_cold(ph cx.Node, mut place GrpPlacement, r ShredReach) !int {
	key := '${r.tenant}\x00${grp_stream_key(r.stream)}\x00${r.erasure}'
	pending, _, _ := place.shred_pending(key)
	mut reported := 0
	for sub in pending {
		if sub.all_before(' ') != 'cold' {
			continue
		}
		id := sub.all_after(' ')
		sh, jh, dir := grp_cold_open(id, r.tenant, false) or { continue }
		mut env := new_env()
		res := journal_stdlib_builtin_env('journal-erase-subject', [jh, store_str(r.subject),
			cx.mk_map([cx.mk_entry('actor', cx.mk_string(r.actor)),
				cx.mk_entry('authority', cx.mk_string(r.auth))]),
			cx.mk_map([cx.mk_entry('request', cx.mk_string(r.erasure))])], mut env) or {
			cx.mk_string('')
		}
		grp_cold_close(sh, jh)
		code_ := grp_err_code(res)
		mut status := ''
		if code_ == jrn_err_held {
			status = 'held'
		} else if code_ == '' && res.is_element() {
			// the subject's key is destroyed: the last custody is gone, the object goes
			os.rmdir_all(dir) or { continue }
			status = 'destroyed'
		}
		if status != '' {
			grp_place_note(ph, mut place, grp_shred_el('shred-report', r, 'cold', id, status))!
			reported++
		}
	}
	return reported
}

// store_cold_copy — [$store:cold-copy $store $tenant $stream $object {encrypt-key-id:}]:
// answers [cold-copied tenant= stream= id= entries=]
fn store_cold_copy(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: cold-copy expects ($store $tenant $stream $object {encrypt-key-id:})'
	if args.len < 5 || !args[1].is_scalar_node() || !args[2].is_scalar_node()
		|| !args[3].is_scalar_node() {
		return mk_err('cx-err:CXER0108', usage)
	}
	if e := store_shred_remote(args[0], 'cold-copy') {
		return e
	}
	tenant := args[1].string_value()
	stream := args[2].string_value()
	url := args[3].string_value()
	kid := jrn_map_get(args[4], 'encrypt-key-id') or { '' }
	if tenant == '' || stream == '' || kid == '' || kid.contains('@') || kid.contains(' ') {
		return mk_err('cx-err:CXER0108',
			'${usage}: a cold copy is sealed under the tenant key encrypt-key-id (a name without `@` or a space)')
	}
	if !url.starts_with('file://') || url.len <= 'file://'.len || url.contains(' ') {
		return mk_err('cx-err:CXER0108',
			'${usage}: the cold object is a file:// directory (object storage is the cold tier slice)')
	}
	if os.exists(url['file://'.len..]) {
		return mk_err('cx-err:CXER0108', '${usage}: cold object ${url} already exists')
	}
	fail := fn (m string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: cold-copy: ${m}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	group := grp_place_group_of(ph, mut place, tenant, stream)
	if group == '' {
		return fail('the placement routes `${stream}` of tenant ${tenant} to no group')
	}
	gh := grp_move_journal(args[0], tenant, group, place.group_voters(group)) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([gh]) or {}
	}
	ents := grp_move_read(gh, stream, 1) or { return fail(err.msg()) }
	id := '${kid}@${url}'
	sh, jh, _ := grp_cold_open(id, tenant, true) or { return fail(err.msg()) }
	mut n := 0
	for ent in ents {
		if !ent.is_element() {
			continue
		}
		ee := ent.element()
		payload := grp_entry_payload(ee) or { continue }
		res := journal_stdlib_builtin('journal-append', [jh, payload,
			cx.mk_map([cx.mk_entry('actor', cx.mk_string(jrn_entry_attr(ee, 'actor'))),
				cx.mk_entry('authority', cx.mk_string(jrn_entry_attr(ee, 'authority'))),
				cx.mk_entry('stream', cx.mk_string(stream))])]) or {
			cx.mk_string('')
		}
		if is_err_value(res) {
			grp_cold_close(sh, jh)
			return fail('the cold object refused an entry: ${render_canonical(res)}')
		}
		n++
	}
	grp_cold_close(sh, jh)
	grp_substrates_note_group(ph, mut place, tenant, stream, group) or { return fail(err.msg()) }
	if 'cold ${id}' !in place.substrates_of(tenant, stream) {
		grp_substrate_note(ph, mut place, 'substrate', tenant, stream, 'cold', id) or {
			return fail(err.msg())
		}
	}
	return grp_el('cold-copied', {
		'tenant':  tenant
		'stream':  stream
		'id':      id
		'entries': '${n}'
	})
}

// grp_entry_payload — a journal entry's event payload
fn grp_entry_payload(ee cx.Element) ?cx.Node {
	for ch in ee.items {
		if ch.is_element() && ch.element().name == 'event' && ch.element().items.len > 0 {
			return ch.element().items[0]
		}
	}
	return none
}
