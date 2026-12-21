module store

import code { is_err_value, mk_err, render_canonical }
import cx
import sync
import time

// store_group_rebalance.v — replica moves, splits and the rebalancer
// (distributed_store.md §5.4; cx-private#784 S5 and §4.6; cx-platform-store#18
// window 10 slice 3): a group's status with its size and rates, a learner
// added on the wire, `$store:group-replica-move`, `$store:placement-split`
// and `$store:rebalance`.

// the bytes of the log entries a voter has applied for a group: its size
const grp_size_alias = grp_local_alias_prefix + 'size/' // + group

// GrpRate counts events per second over the last minute
@[heap]
struct GrpRate {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	buckets []i64       = []i64{len: 60}
	secs    []i64       = []i64{len: 60}
}

fn (mut r GrpRate) add(n i64) {
	now := time.now().unix()
	i := int(now % 60)
	r.mu.@lock()
	if r.secs[i] != now {
		r.secs[i] = now
		r.buckets[i] = 0
	}
	r.buckets[i] += n
	r.mu.unlock()
}

// per_min — the events of the last 60 seconds
fn (mut r GrpRate) per_min() i64 {
	now := time.now().unix()
	r.mu.@lock()
	defer {
		r.mu.unlock()
	}
	mut t := i64(0)
	for i in 0 .. 60 {
		if now - r.secs[i] < 60 {
			t += r.buckets[i]
		}
	}
	return t
}

fn (mut gs GroupServe) rate(reads bool, group string) &GrpRate {
	gs.rmu.@lock()
	defer {
		gs.rmu.unlock()
	}
	m := if reads { gs.reads } else { gs.writes }
	if r := m[group] {
		return r
	}
	r := &GrpRate{}
	if reads {
		gs.reads[group] = r
	} else {
		gs.writes[group] = r
	}
	return r
}

// group_store — the store a group's journal lives on, at this daemon
fn (mut gs GroupServe) group_store(group string) ?&MemStore {
	gj := gs.journals[group] or { return none }
	ms, _, ok := store_get_open(gj.local)
	if !ok {
		return none
	}
	return ms
}

// note_apply counts an applied log entry of `n` bytes: the group's write
// rate, and its size (kept as a voter-local alias, an estimate a restart
// may count one entry twice in)
fn (mut gs GroupServe) note_apply(group string, n int) {
	mut r := gs.rate(false, group)
	r.add(1)
	mut ms := gs.group_store(group) or { return }
	gs.rmu.@lock()
	mut size := gs.sizes[group] or { (store_alias(ms, grp_size_alias + group) or { '0' }).i64() }
	size += n
	gs.sizes[group] = size
	gs.rmu.unlock()
	store_alias_set_local(mut ms, grp_size_alias + group, '${size}')
}

fn (mut gs GroupServe) group_size(group string) i64 {
	gs.rmu.@lock()
	if s := gs.sizes[group] {
		gs.rmu.unlock()
		return s
	}
	gs.rmu.unlock()
	ms := gs.group_store(group) or { return 0 }
	return (store_alias(ms, grp_size_alias + group) or { '0' }).i64()
}

// sx_group_status_locked serves `[group-status group=]` (class read, any
// daemon holding the group): [group-status group= node= leader= leaseholder=
// term= commit= applied= settled= voters= learners= survive= size= writes=
// reads= [voter id= url= did= zone= region=]…] — size the bytes of the log
// entries applied here, writes and reads those of the last minute here, and
// each voter this daemon knows by its address
fn sx_group_status_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	mut wr := gs.rate(false, group)
	mut rr := gs.rate(true, group)
	mut el := grp_el('group-status', {
		'group':       group
		'node':        '${gs.node}'
		'leader':      '${st.leader}'
		'leaseholder': '${st.leaseholder}'
		'term':        '${st.term}'
		'commit':      '${st.commit}'
		'applied':     '${st.applied}'
		'settled':     '${st.settled}'
		'voters':      st.voters.map(it.str()).join(' ')
		'learners':    st.learners.map(it.str()).join(' ')
		'survive':     g.survive
		'size':        '${gs.group_size(group)}'
		'writes':      '${wr.per_min()}'
		'reads':       '${rr.per_min()}'
	}).element()
	for v in g.voters {
		el.items << grp_el('voter', {
			'id':     '${v.id}'
			'url':    v.url
			'did':    v.did
			'zone':   v.zone
			'region': v.region
		})
	}
	sx_reply_locked(mut srv, c.id, stream, render_canonical(cx.mk_element(el)))
}

// sx_group_learner_locked serves `[group-change group= learner=<id> [voter
// id= url= did= zone=? region=?]]` at the leaseholder: the learner added by
// one configuration entry carrying its address; it answers [group-conf
// group= voters= learners=] once that entry has committed
fn sx_group_learner_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, g XspGroup) {
	mut gs := srv.groups
	id := req.attr('learner').u32()
	mut desc := ''
	for item in req.items {
		if !item.is_element() || item.element().name != 'voter' {
			continue
		}
		e := item.element()
		if e.attr('id').u32() != id || e.attr('did') == '' || (!e.attr('url').starts_with('xsp://')
			&& !e.attr('url').starts_with('xsps://')) {
			continue
		}
		desc = '[voters [voter id=${id} url="${e.attr('url')}" did="${e.attr('did')}"${if e.attr('zone') != ''
			|| e.attr('region') != '' {
			' zone="${e.attr('zone')}" region="${e.attr('region')}"'
		} else {
			''
		}}]]'
	}
	if id == 0 || desc == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: group-change learner=<id> needs [voter id=<id> url=xsp://host:port did=]'))
		return
	}
	st := gs.host.status(g.name) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	conn_id := c.id
	spawn grp_learner_wait(mut srv, mut gs, g, id, desc.bytes(), conn_id, stream)
}

fn grp_learner_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, id u32, data []u8, conn_id int, stream i64) {
	gs.host.add_learner(g.name, id, data, grp_change_timeout) or {
		msg := err.msg()
		srv.mu.lock()
		if msg.starts_with('not-leaseholder') {
			sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(g, msg.all_after('not-leaseholder ').u32()))
		} else {
			sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${msg}'))
		}
		srv.mu.unlock()
		return
	}
	st := gs.host.status(g.name) or { GroupStatus{} }
	srv.mu.lock()
	sx_reply_locked(mut srv, conn_id, stream, '[group-conf group="${g.name}" voters="${st.voters.map(it.str()).join(' ')}" learners="${st.learners.map(it.str()).join(' ')}"]')
	srv.mu.unlock()
}

// grp_status_at asks the daemons at `urls` (the handle's own daemon when
// none) in turn for `group`'s status, and answers the leaseholder's when the
// first answer names another leader it knows the address of
fn grp_status_at(ms &MemStore, urls []string, group string) !cx.Element {
	req := '[group-status group="${group}"]'
	mut tries := urls.map(grp_lease_peer(ms.remote, it))
	if tries.len == 0 {
		tries << ms.remote
	}
	for rb in tries {
		r, ok := xcl_exchange(rb, 'group-status', req)
		if !ok || is_err_value(r) || !r.is_element() {
			continue
		}
		st := *r.element()
		if st.attr('leaseholder') != 'true' && st.attr('leader') != '0' {
			if lv := grp_voter_in(st, st.attr('leader').u32()) {
				lr, lok := xcl_exchange(grp_lease_peer(ms.remote, lv.attr('url')), 'group-status',
					req)
				if lok && !is_err_value(lr) && lr.is_element() {
					return *lr.element()
				}
			}
		}
		return st
	}
	return error('no daemon answered the status of group ${group}')
}

// grp_voter_in — the [voter] a status names by `id`
fn grp_voter_in(st cx.Element, id u32) ?cx.Element {
	for it in st.items {
		if it.is_element() && it.element().name == 'voter' && it.element().attr('id').u32() == id {
			return *it.element()
		}
	}
	return none
}

fn grp_ids(s string) []u32 {
	return s.fields().map(it.u32())
}

fn grp_ids_text(ids []u32) string {
	return ids.map(it.str()).join(' ')
}

// grp_replica_step — a [move id= kind=replica group= from= to= step=] record
fn grp_replica_step(id string, group string, from u32, to u32, step string) cx.Node {
	return grp_el('move', {
		'id':    id
		'kind':  'replica'
		'group': group
		'from':  '${from}'
		'to':    '${to}'
		'step':  step
	})
}

// grp_change_until sends a voter change to `group`'s leaseholder until it is
// taken: a learner not yet caught up, or another change in flight, is waited
// out for up to a minute
fn grp_change_until(ms &MemStore, urls []string, req string) ! {
	deadline := time.now().add(60 * time.second)
	for {
		r := grp_send_lease(ms, urls, 'group-change', req)
		if !is_err_value(r) {
			return
		}
		msg := render_canonical(r)
		if (msg.contains('not-caught-up') || msg.contains('in progress')) && time.now() < deadline {
			time.sleep(100 * time.millisecond)
			continue
		}
		return error(msg)
	}
}

// grp_replica_move moves `group`'s replica on node `from` to node `to`
// (§5.4 Replica move): a learner on `to`, the lease moved off `from` to a
// voter that stays, `from` replaced by `to` in one joint change once `to` has
// caught up (a group whose only voter leaves: `to` promoted, the lease moved
// to it, `from` removed), the slot map naming the new voters — each step recorded in the placement journal, each run
// again when the move is
fn grp_replica_move(ms &MemStore, ph cx.Node, mut place GrpPlacement, group string, from u32, to cx.Element) !cx.Node {
	tid := to.attr('id').u32()
	mut id := ''
	for attempt := 0; true; attempt++ {
		grp_placement_fold_journal(mut place, ph)
		if place.group_voters(group).len == 0 {
			return error('group ${group} is not in the slot map')
		}
		if mv := place.replica_in_flight(group) {
			if mv.from != '${from}' || mv.to != '${tid}' {
				return error('a replica move of group ${group} from ${mv.from} to ${mv.to} is in flight; run it again to finish it first')
			}
			id = mv.id
			break
		}
		id = '${place.position() + 1}'
		grp_move_note(ph, grp_replica_step(id, group, from, tid, 'learner'), place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return err
		}
		break
	}
	urls := place.group_voters(group)
	mut lead_urls := urls.clone()
	if to.attr('url') !in lead_urls {
		lead_urls << to.attr('url')
	}
	mut st := grp_status_at(ms, urls, group)!
	fv := grp_voter_in(st, from) or {
		if tid in grp_ids(st.attr('voters')) {
			// replaced already: the move stopped after its replacement (or its removal)
			cx.Element{}
		} else {
			return error('voter ${from} is not in group ${group}')
		}
	}
	vt := '[voter id=${tid} url="${to.attr('url')}" did="${to.attr('did')}"${if to.attr('zone') != ''
		|| to.attr('region') != '' {
		' zone="${to.attr('zone')}" region="${to.attr('region')}"'
	} else {
		''
	}}]'
	// 1. the learner
	if tid !in grp_ids(st.attr('voters')) && tid !in grp_ids(st.attr('learners')) {
		r := grp_send_lease(ms, urls, 'group-change', '[group-change group="${group}" learner="${tid}" ${vt}]')
		if is_err_value(r) {
			return error('the learner refused: ${render_canonical(r)}')
		}
	}
	st = grp_status_at(ms, lead_urls, group)!
	mut vs := grp_ids(st.attr('voters'))
	stay := vs.filter(it != from && it != tid)
	if stay.len > 0 {
		// 2. the lease off the leaving voter, to a voter that stays: never to
		// the added one, which has only just caught up and to which no client
		// holds a session (cx-platform-store#18)
		if st.attr('leader').u32() == from {
			r := grp_send_lease(ms, lead_urls, 'group-transfer', '[group-transfer group="${group}" to="${stay[0]}"]')
			if is_err_value(r) {
				return error('the lease transfer refused: ${render_canonical(r)}')
			}
		}
		grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'lease'))!
		// 3. the leaving voter replaced by the added one in ONE joint
		// change (the old voters and the new): a quorum of each is the
		// leaseholder and one voter that stays, so no append waits on a
		// quorum of four voters, as it did between a promotion and a removal
		// (cx-platform-store#18)
		st = grp_status_at(ms, lead_urls, group)!
		vs = grp_ids(st.attr('voters'))
		if from in vs || tid !in vs {
			mut nv := vs.filter(it != from)
			if tid !in nv {
				nv << tid
			}
			grp_change_until(ms, lead_urls, '[group-change group="${group}" voters="${grp_ids_text(nv)}" ${vt}]')!
		}
		grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'replace'))!
	} else {
		// a group whose only voter leaves: the added voter promoted, the
		// lease moved to it, the leaving voter removed
		if tid !in vs {
			vs << tid
			grp_change_until(ms, lead_urls, '[group-change group="${group}" voters="${grp_ids_text(vs)}" ${vt}]')!
		}
		grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'promote'))!
		st = grp_status_at(ms, lead_urls, group)!
		if st.attr('leader').u32() == from {
			r := grp_send_lease(ms, lead_urls, 'group-transfer', '[group-transfer group="${group}" to="${tid}"]')
			if is_err_value(r) {
				return error('the lease transfer refused: ${render_canonical(r)}')
			}
		}
		grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'lease'))!
		st = grp_status_at(ms, lead_urls, group)!
		vs = grp_ids(st.attr('voters'))
		if from in vs {
			grp_change_until(ms, lead_urls, '[group-change group="${group}" voters="${grp_ids_text(vs.filter(it != from))}"]')!
		}
		grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'remove'))!
	}
	// 5. the slot map names the new voters
	for attempt := 0; true; attempt++ {
		grp_placement_fold_journal(mut place, ph)
		mut nv := place.group_voters(group).filter(it != fv.attr('url') || fv.name == '')
		if to.attr('url') !in nv {
			nv << to.attr('url')
		}
		if nv == place.group_voters(group) {
			break
		}
		b, ranges, _ := place.map_of()
		doc := cx.parse(place.slot_map_text(b, ranges, group, nv)) or {
			return error('the slot map does not render')
		}
		grp_move_note(ph, doc.elements[0], place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return err
		}
		break
	}
	grp_move_done(ph, mut place, grp_replica_step(id, group, from, tid, 'done'))!
	return grp_el('group-replica-moved', {
		'group': group
		'from':  '${from}'
		'to':    '${tid}'
	})
}

fn grp_daemon_op(args []cx.Node, op string) !&MemStore {
	ms, _, ok := store_get_open(args[0])
	if !ok || !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return error('${op} is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	return ms
}

// store_group_replica_move — `[$store:group-replica-move $store $group $from
// $to]`, $to the target node's [voter id= url= did= zone=? region=?]
fn store_group_replica_move(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: group-replica-move expects ($store $group $from $to), $to a [voter id= url= did=]'
	if args.len < 4 || !args[1].is_scalar_node() || !args[2].is_scalar_node() || !args[3].is_element() {
		return mk_err('cx-err:CXER0108', usage)
	}
	_, errn, opened := store_get_open(args[0])
	if !opened {
		return errn
	}
	ms := grp_daemon_op(args, 'group-replica-move') or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${err.msg()}')
	}
	group := args[1].string_value()
	from := args[2].string_value().u32()
	to := *args[3].element()
	if group == '' || from == 0 || to.attr('id').u32() == 0 || to.attr('did') == ''
		|| (!to.attr('url').starts_with('xsp://') && !to.attr('url').starts_with('xsps://')) {
		return mk_err('cx-err:CXER0108', usage)
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-replica-move: ${err.msg()}')
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	return grp_replica_move(ms, ph, mut place, group, from, to) or {
		mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-replica-move: ${err.msg()}')
	}
}

// store_placement_split — `[$store:placement-split $store]` (§5.4 Split):
// the slot map with `b` one higher, every slot's two children in its group
fn store_placement_split(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: placement-split expects ($store)')
	}
	_, errn, opened := store_get_open(args[0])
	if !opened {
		return errn
	}
	grp_daemon_op(args, 'placement-split') or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${err.msg()}')
	}
	fail := fn (msg string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: placement-split: ${msg}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	for attempt := 0; true; attempt++ {
		grp_placement_fold_journal(mut place, ph)
		b, ranges, _ := place.map_of()
		if ranges.len == 0 {
			return fail('the placement holds no slot map')
		}
		if b >= 63 {
			return fail('b is ${b}; a slot is at most 63 bits')
		}
		half := u64(1) << b
		mut nr := ranges.clone()
		for r in ranges {
			nr << GrpRange{
				from:  r.from + half
				to:    r.to + half
				group: r.group
			}
		}
		doc := cx.parse(place.slot_map_text(b + 1, nr, '', []string{})) or {
			return fail('the slot map does not render')
		}
		grp_move_note(ph, doc.elements[0], place.position()) or {
			if err.msg().contains('E_JOURNAL_STALE_TAIL') && attempt < 50 {
				continue
			}
			return fail(err.msg())
		}
		return doc.elements[0]
	}
	return fail('unreachable')
}

struct GrpPlanMove {
	group string
	from  u32
	to    u32
	bytes i64
}

// store_rebalance — `[$store:rebalance $store $opts]` (§5.4 The rebalancer):
// opts apply ("true" runs the plan), tolerance (a fraction of the mean,
// default 0.1), bytes, moves and time-s (the budget; 0 or absent: none)
fn store_rebalance(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: rebalance expects ($store $opts?)')
	}
	_, errn, opened := store_get_open(args[0])
	if !opened {
		return errn
	}
	ms := grp_daemon_op(args, 'rebalance') or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${err.msg()}')
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
	opt := fn [opts] (k string) string {
		return jrn_map_get(opts, k) or { '' }
	}
	apply := opt('apply') == 'true'
	tol := if opt('tolerance') == '' { 0.1 } else { opt('tolerance').f64() }
	budget_bytes := opt('bytes').i64()
	budget_moves := opt('moves').int()
	budget_s := opt('time-s').int()
	fail := fn (msg string) cx.Node {
		return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: rebalance: ${msg}')
	}
	ph := grp_move_journal(args[0], grp_placement_tenant, grp_placement_group, []string{}) or {
		return fail(err.msg())
	}
	defer {
		jrn_close([ph]) or {}
	}
	mut place := &GrpPlacement{}
	grp_placement_fold_journal(mut place, ph)
	started := time.now()
	mut done := []cx.Node{}
	// a run that stopped: its moves left in flight finish first
	if apply {
		for mv in place.replicas_in_flight() {
			pst := grp_status_at(ms, place.group_voters(mv.group), mv.group) or { return fail(err.msg()) }
			mut to := grp_voter_in(pst, mv.to.u32()) or {
				nst := grp_status_at(ms, []string{}, grp_placement_group) or { return fail(err.msg()) }
				grp_voter_in(nst, mv.to.u32()) or {
					return fail('node ${mv.to} of the move left in flight is unknown')
				}
			}
			r := grp_replica_move(ms, ph, mut place, mv.group, mv.from.u32(), to) or {
				return fail(err.msg())
			}
			done << r
		}
	}
	// the cluster's nodes: the placement group's voters, which every daemon is
	nst := grp_status_at(ms, []string{}, grp_placement_group) or { return fail(err.msg()) }
	mut nodes := map[u32]cx.Element{}
	for it in nst.items {
		if it.is_element() && it.element().name == 'voter' {
			nodes[it.element().attr('id').u32()] = *it.element()
		}
	}
	_, _, names := place.map_of()
	mut sizes := map[string]i64{}
	mut members := map[string][]u32{}
	mut survive := map[string]string{}
	mut load := map[u32]i64{}
	for n, _ in nodes {
		load[n] = 0
	}
	for g in names {
		st := grp_status_at(ms, place.group_voters(g), g) or { return fail(err.msg()) }
		sizes[g] = st.attr('size').i64()
		members[g] = grp_ids(st.attr('voters'))
		survive[g] = st.attr('survive')
		for v in members[g] {
			load[v] = (load[v] or { 0 }) + sizes[g]
		}
	}
	before := load.clone()
	mut zones := map[u32]string{}
	for n, v in nodes {
		zones[n] = '${v.attr('zone')}/${v.attr('region')}'
	}
	mean, plan := grp_rebalance_plan(mut load, zones, names, sizes, members, survive, tol, budget_bytes,
		budget_moves)
	mut moved := i64(0)
	for m in plan {
		moved += m.bytes
	}
	mut ids := load.keys()
	ids.sort()
	mut out := grp_el('rebalance-plan', {
		'mean':      '${i64(mean)}'
		'tolerance': '${tol}'
		'applied':   '${apply}'
		'bytes':     '${moved}'
		'moves':     '${plan.len}'
	}).element()
	for n in ids {
		out.items << grp_el('node', {
			'id':      '${n}'
			'load':    '${before[n]}'
			'planned': '${load[n]}'
		})
	}
	for m in plan {
		mut me := grp_el('move', {
			'group': m.group
			'from':  '${m.from}'
			'to':    '${m.to}'
			'bytes': '${m.bytes}'
		}).element()
		if apply {
			if budget_s > 0 && time.since(started) > time.Duration(i64(budget_s) * i64(time.second)) {
				me.attrs << cx.Attribute{
					name:  'result'
					value: cx.sv_of('over-budget')
				}
			} else {
				to := nodes[m.to] or { return fail('node ${m.to} is not one of the cluster') }
				grp_replica_move(ms, ph, mut place, m.group, m.from, to) or {
					return fail('moving group ${m.group} from ${m.from} to ${m.to}: ${err.msg()}')
				}
				me.attrs << cx.Attribute{
					name:  'result'
					value: cx.sv_of('done')
				}
			}
		}
		out.items << cx.mk_element(me)
	}
	out.items << done
	return cx.mk_element(out)
}

fn abs_i64(v i64) i64 {
	return if v < 0 { -v } else { v }
}

// grp_rebalance_plan plans the replica moves (§5.4 The rebalancer): `load`
// each node's load (the sizes of the groups it holds a voter of), updated to
// the plan's; `zones` each node's zone/region; `members` each group's voters.
// While the heaviest node is above the mean by more than `tol` of it, the
// plan moves its group that leaves it nearest the mean to the lightest node
// not holding it (in its zone and region when the group names survive=),
// when that lowers the heavier of the two, within `budget_bytes` and
// `budget_moves` (0: none). It answers the mean and the moves.
fn grp_rebalance_plan(mut load map[u32]i64, zones map[u32]string, names []string, sizes map[string]i64, members_in map[string][]u32, survive map[string]string, tol f64, budget_bytes i64, budget_moves int) (f64, []GrpPlanMove) {
	mut members := members_in.clone()
	mut total := i64(0)
	for _, l in load {
		total += l
	}
	mean := if load.len > 0 { f64(total) / f64(load.len) } else { 0.0 }
	hi := mean * (1.0 + tol)
	mut ids := load.keys()
	ids.sort()
	mut plan := []GrpPlanMove{}
	mut moved := i64(0)
	for budget_moves == 0 || plan.len < budget_moves {
		mut h := u32(0)
		for n in ids {
			if h == 0 || load[n] > load[h] {
				h = n
			}
		}
		if h == 0 || f64(load[h]) <= hi {
			break
		}
		mut best := GrpPlanMove{}
		for g in names {
			if h !in members[g] || plan.any(it.group == g) {
				continue
			}
			for l in ids {
				if l == h || l in members[g] {
					continue
				}
				if survive[g] != '' && zones[l] != zones[h] {
					continue
				}
				if load[l] + sizes[g] >= load[h] {
					continue
				}
				if budget_bytes > 0 && moved + sizes[g] > budget_bytes {
					continue
				}
				// the lightest target, then the group leaving `h` nearest the mean
				if best.group == '' || load[l] < load[best.to] || (load[l] == load[best.to]
					&& abs_i64(load[h] - sizes[g] - i64(mean)) < abs_i64(load[h] - best.bytes - i64(mean))) {
					best = GrpPlanMove{
						group: g
						from:  h
						to:    l
						bytes: sizes[g]
					}
				}
			}
		}
		if best.group == '' {
			break
		}
		plan << best
		moved += best.bytes
		load[best.from] = load[best.from] - best.bytes
		load[best.to] = load[best.to] + best.bytes
		members[best.group] = members[best.group].filter(it != best.from)
		members[best.group] << best.to
	}
	return mean, plan
}
