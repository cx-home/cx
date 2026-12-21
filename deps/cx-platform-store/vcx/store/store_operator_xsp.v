module store

import code { is_err_value, render_canonical }
import cx
import encoding.hex
import os
import time

// store_operator_xsp.v — the operator's store side over the store wire
// (cx-private#2036 row O3, slice S7 piece 4): OpStoreIO for a self-joined
// cluster. A pod is a node through its DID (its capabilities) and the
// placement's [node] records; the status asks group-status at each pod; the
// effects are a drain (each group's lease moved off the node), a leave (the
// node out of every group's voters, then [node op=leave]) and a config reload
// at the node. Under the operator's own identity (an XSP principal).

// OpPodAddr — where a pod answers: its HTTP host:port and its xsp:// url
pub struct OpPodAddr {
pub:
	http string
	xsp  string
}

pub struct OpStoreXsp {
pub:
	did   string // the operator's principal
	seed  []u8
	mount string = 'm'
	// the chart's join Secret and the cluster it names: a daemon with a join
	// secret admits a voter change from a principal that is no voter (this
	// operator) only with a join token (grp_join_refusal)
	join_secret []u8
	cluster     string
	// cx-private#2036 S7 piece 7: the chart's mounted TLS Secret ('' = cleartext)
	tls_dir string
pub mut:
	addrs map[string]OpPodAddr // pod name -> where it answers
	// what the last status read: pod -> node id, pod -> its DID
	node_of map[string]string
	did_of  map[string]string
	// the placement's [node] records the last status read
	nodes map[string]PlaceNode
	// the pods the last status read as not caught up, and why
	behind map[string]string
}

// op_store_xsp_k8s — the addresses of a Helm release's pods
pub fn op_store_xsp_k8s(did string, seed []u8, release string, namespace string, replicas int, hport int, xport int, tls_dir string) OpStoreXsp {
	mut addrs := map[string]OpPodAddr{}
	sch := if tls_dir != '' { 'xsps' } else { 'xsp' }
	for i in 0 .. replicas + 1 {
		h := store_k8s_pod_host(release, namespace, i)
		addrs['${release}-${i}'] = OpPodAddr{
			http: '${h}:${hport}'
			xsp:  '${sch}://${h}:${xport}'
		}
	}
	return OpStoreXsp{
		did:     did
		seed:    seed
		addrs:   addrs
		tls_dir: tls_dir
	}
}

// op_journal_url — the store URL of a pod's mount for its xsp(s):// address
// (cx-store:// is the TLS store wire, cx-store+xsp:// the cleartext one)
pub fn op_journal_url(xsp_url string, mount string) string {
	if xsp_url.starts_with('xsps://') {
		return 'cx-store://${xsp_url.replace('xsps://', '')}/${mount}'
	}
	return 'cx-store+xsp://${xsp_url.replace('xsp://', '')}/${mount}'
}

// token — a join token valid for an hour from `now` (unix seconds); '' with no join secret
pub fn (s &OpStoreXsp) token(now i64) string {
	if s.join_secret.len == 0 {
		return ''
	}
	return store_join_token_mint(s.join_secret, s.cluster, now + 3600)
}

fn (s &OpStoreXsp) token_attr() string {
	t := s.token(time.now().unix())
	return if t == '' { '' } else { ' token="${t}"' }
}

fn (s &OpStoreXsp) peer(url string) &MemStore {
	return store_node_peer(XspConfig{
		identity_did:  s.did
		identity_seed: s.seed
	}, url, s.mount)
}

fn (s &OpStoreXsp) placement() !(cx.Node, GrpPlacement) {
	os.setenv(node_seed_env, hex.encode(s.seed), true)
	mut why := []string{}
	for _, a in s.addrs {
		opts := cx.mk_map([cx.mk_entry('group', cx.mk_string('placement')),
			cx.mk_entry('group-voters', cx.mk_string(a.xsp)),
			cx.mk_entry('xsp-did', cx.mk_string(s.did)),
			cx.mk_entry('xsp-seed-env',
				cx.mk_string(node_seed_env))])
		ph := journal_stdlib_builtin('journal-open', [
			store_str(op_journal_url(a.xsp, s.mount)),
			store_str('system'),
			opts,
		]) or {
			why << '${a.xsp}: ${err.msg()}'
			continue
		}
		if is_err_value(ph) {
			why << '${a.xsp}: ${render_canonical(ph)}'
			continue
		}
		mut place := GrpPlacement{}
		grp_placement_fold_journal(mut place, ph)
		if place.node_count() > 0 {
			return ph, place
		}
		dbg := journal_stdlib_builtin_op('journal-since', [ph, cx.mk_int(1),
			store_str(grp_placement_stream)]) or { cx.mk_string(err.msg()) }
		why << '${a.xsp}: no [node] entry (since: ${render_canonical(dbg).limit(300)})'
	}
	return error('E_OPERATOR: no pod answered with a placement that records a node (${why.join('; ')})')
}

fn op_group_status_at(ms &MemStore, group string) ?cx.Element {
	r, ok := xcl_exchange(ms.remote, 'group-status', '[group-status group="${group}"]')
	if !ok || is_err_value(r) || !r.is_element() {
		return none
	}
	return *r.element()
}

pub fn (mut s OpStoreXsp) status(pods []string, groups []string) !map[string]OpNodeStatus {
	_, place := s.placement()!
	mut dids := map[string]string{}
	mut seen := map[string][]GrpSeen{}
	mut unread := map[string]string{}
	for p in pods {
		a := s.addrs[p] or {
			unread[p] = 'no address'
			continue
		}
		host := a.http.all_before_last(':')
		did := k8s_peer_did(host, a.http.all_after_last(':').int(), s.tls_dir) or {
			unread[p] = err.msg()
			continue
		}
		dids[p] = did
		seen[p] = s.seen_at(a.xsp, groups)
	}
	// a pod read before the highest commit was read sits behind it by the
	// writes committed in between: asked again now, it is compared with a
	// commit read earlier (cx-private#2036 kind5l cert-rotation: ~155 s TLS
	// rounds under ~1,400 writes/s read a node behind every round, and the
	// step did nothing for 30 min)
	top := op_top(seen)
	for p in op_read_again(seen, groups) {
		seen[p] = op_cap_commits(s.seen_at(s.addrs[p].xsp, groups), top)
	}
	for l in s.note_round(pods, dids, place.nodes) {
		eprintln('cx store-operator: ${l}')
	}
	// why a node reads not caught up, logged when it changes: the step takes
	// no action while one is (kind5l cert-rotation was 30 min of silence; kind5m
	// scale-down 65 min, the pods that did not answer named nowhere)
	behind := op_wait_why(seen, groups, s.did_of, unread, place.nodes)
	if behind != s.behind {
		mut ps := behind.keys()
		ps.sort()
		said := if ps.len == 0 { 'none' } else { ps.map('${it} (${behind[it]})').join(', ') }
		eprintln('cx store-operator: not caught up: ${said}')
		s.behind = behind.clone()
	}
	return store_operator_node_status(s.did_of, seen, place.nodes, groups)
}

// op_behind_why — each answering pod that is not caught up on some group, and
// why: no answer for the group, or how far it applied of the highest commit
pub fn op_behind_why(seen map[string][]GrpSeen, groups []string) map[string]string {
	top := op_top(seen)
	mut out := map[string]string{}
	for p, gs in seen {
		mut why := []string{}
		for name in groups {
			hits := gs.filter(it.group == name)
			if hits.len == 0 {
				why << '${name}: no answer'
			} else if hits[0].applied + u64(op_caught_up_lag) < top[name] {
				why << '${name}: applied ${hits[0].applied} of ${top[name]}'
			}
		}
		if why.len > 0 {
			out[p] = why.join('; ')
		}
	}
	return out
}

// op_wait_why — every pod the step reads not caught up (store_operator_node_status
// over `did_of`), and why: an answering pod behind on a group (op_behind_why), a
// pod with a DID from an earlier round that did not answer this one (its read's
// error, `unread`), and a pod whose DID the placement names no node for
// (cx-private#2036 kind5m: the step waited 65 min while the line named only the
// one answering pod that was behind)
pub fn op_wait_why(seen map[string][]GrpSeen, groups []string, did_of map[string]string, unread map[string]string, nodes map[string]PlaceNode) map[string]string {
	mut out := op_behind_why(seen, groups)
	mut dids := map[string]bool{}
	for _, n in nodes {
		dids[n.did] = true
	}
	for p, did in did_of {
		if p !in seen {
			out[p] = 'no answer: ${unread[p] or { 'not read' }}'
		} else if did !in dids {
			out[p] = 'no placement node for ${did}'
		}
	}
	return out
}

// seen_at — every group as the daemon at `xsp_url` reports it
fn (s &OpStoreXsp) seen_at(xsp_url string, groups []string) []GrpSeen {
	ms := s.peer(xsp_url)
	mut gs := []GrpSeen{}
	for g in groups {
		st := op_group_status_at(ms, g) or { continue }
		gs << GrpSeen{
			group:       g
			leaseholder: st.attr('leaseholder') == 'true'
			commit:      st.attr('commit').u64()
			applied:     st.attr('applied').u64()
			voters:      grp_ids(st.attr('voters')).len
		}
	}
	return gs
}

// op_top — the highest commit read of each group
pub fn op_top(seen map[string][]GrpSeen) map[string]u64 {
	mut top := map[string]u64{}
	for _, gs in seen {
		for g in gs {
			if g.commit > top[g.group] {
				top[g.group] = g.commit
			}
		}
	}
	return top
}

// op_cap_commits — a pod read again, judged against the first read's highest
// commit: its own later commit is not the bar the others are held to
pub fn op_cap_commits(gs []GrpSeen, top map[string]u64) []GrpSeen {
	return gs.map(if it.commit > top[it.group] {
		GrpSeen{
			...it
			commit: top[it.group]
		}
	} else {
		it
	})
}

// op_read_again — the pods that applied more than op_caught_up_lag behind the
// highest commit read of some group, in name order
pub fn op_read_again(seen map[string][]GrpSeen, groups []string) []string {
	top := op_top(seen)
	mut out := []string{}
	for p, gs in seen {
		for g in gs {
			if g.group in groups && g.applied + u64(op_caught_up_lag) < top[g.group] {
				out << p
				break
			}
		}
	}
	out.sort()
	return out
}

// note_round — what a status read learned, round by round: each pod's DID (a
// pod that did not answer keeps the DID it answered last: cx-private#2036
// kind5j, a lost node's pod answers nothing and its decommission's leave needs
// its node), its node, and the placement's [node] records. Returns a line for
// each pod that had a node last round and has none now, naming its DIDs and
// the members (kind5l: a lost pod's node went missing with no word of why).
pub fn (mut s OpStoreXsp) note_round(pods []string, dids map[string]string, nodes map[string]PlaceNode) []string {
	prev := s.did_of.clone()
	prev_node := s.node_of.clone()
	s.did_of = op_pod_dids(prev, dids, pods)
	s.node_of = op_node_of(s.did_of, nodes)
	s.nodes = nodes.clone()
	mut out := []string{}
	for p in pods {
		if was := prev_node[p] {
			if p !in s.node_of {
				held := s.did_of[p] or { 'none' }
				last := prev[p] or { 'none' }
				now := dids[p] or { 'no answer' }
				out << '${p} lost its node ${was}: did ${held} (last ${last}, this round ${now}); members ${op_members_text(nodes)}'
			}
		}
	}
	return out
}

// op_members_text — the placement's nodes as id:did:state, in id order
fn op_members_text(nodes map[string]PlaceNode) string {
	mut ids := nodes.keys()
	ids.sort_with_compare(grp_node_id_cmp)
	return ids.map('${it}:${nodes[it].did}:${nodes[it].state}').join(' ')
}

// op_leave_node — the placement node a decommission of `pod` leaves: the one
// its DID names; else the one member no other pod is (cx-private#2036 kind5l:
// the lost pod had no node, its leave failed every round, and the round never
// reached the Pod's force-delete). Two unclaimed members are never guessed
// between: the error names what the operator held.
pub fn op_leave_node(pod string, did_of map[string]string, node_of map[string]string, nodes map[string]PlaceNode) !string {
	if id := node_of[pod] {
		return id
	}
	mut claimed := map[string]bool{}
	for p, id in node_of {
		if p != pod {
			claimed[id] = true
		}
	}
	mut free := []string{}
	for id, n in nodes {
		if n.state == 'member' && id !in claimed {
			free << id
		}
	}
	if free.len == 1 {
		return free[0]
	}
	mut held := node_of.keys()
	held.sort()
	did := did_of[pod] or { 'none' }
	pods := held.map('${it}=${node_of[it]}').join(' ')
	return error('E_OPERATOR: ${pod} is no node the placement records (did ${did}; pods ${pods}; members ${op_members_text(nodes)})')
}

// op_pod_dids — each pod's DID: the one it answered this round, else the one
// it answered last (a pod never answered has none)
pub fn op_pod_dids(last map[string]string, now map[string]string, pods []string) map[string]string {
	mut out := map[string]string{}
	for p in pods {
		if d := now[p] {
			out[p] = d
		} else if d := last[p] {
			out[p] = d
		}
	}
	return out
}

// op_node_of — pod -> the placement's node id for its DID
pub fn op_node_of(dids map[string]string, nodes map[string]PlaceNode) map[string]string {
	mut out := map[string]string{}
	for p, did in dids {
		for _, n in nodes {
			if n.did == did {
				out[p] = n.id
			}
		}
	}
	return out
}

pub fn (mut s OpStoreXsp) apply(e OpEffect) ! {
	if e.kind != 'store' {
		return error('E_OPERATOR: a ${e.kind} effect is not the store side\'s (${e.text()})')
	}
	f := e.body.fields()
	match e.verb {
		'drain' {
			s.drain(f[0], f[1..])!
		}
		'leave' {
			s.leave(f[0], f[1..])!
		}
		'rebalance' {
			if f.len == 0 || f[0] != 'rereplicate' {
				return error('E_OPERATOR: the store side does not run ${e.text()} yet')
			}
			s.rereplicate(f[1..])!
		}
		'config-reload' {
			a := s.addrs[f[0]] or { return error('E_OPERATOR: no address for ${f[0]}') }
			r := store_remote_admin(s.peer(a.xsp).remote, 'config-reload')
			if is_err_value(r) {
				return error('E_OPERATOR: config-reload at ${f[0]}: ${render_canonical(r)}')
			}
		}
		else {
			return error('E_OPERATOR: the store side does not run ${e.text()} yet')
		}
	}
}

// drain — every group's lease moved off `pod`'s node to another voter
fn (mut s OpStoreXsp) drain(pod string, groups []string) ! {
	a := s.addrs[pod] or { return error('E_OPERATOR: no address for ${pod}') }
	id :=
		(s.node_of[pod] or { return error('E_OPERATOR: ${pod} is no node the placement records') }).u32()
	ms := s.peer(a.xsp)
	for g in groups {
		deadline := time.now().add(60 * time.second)
		for {
			st := op_group_status_at(ms, g) or {
				return error('E_OPERATOR: ${pod} did not answer the status of ${g}')
			}
			if st.attr('leaseholder') != 'true' {
				break
			}
			others := grp_ids(st.attr('voters')).filter(it != id)
			if others.len == 0 {
				return error('E_OPERATOR: group ${g} has no voter but ${pod} to take its lease')
			}
			xcl_exchange(ms.remote, 'group-transfer',
				'[group-transfer group="${g}" to="${others[0]}"]')
			if time.now() >= deadline {
				return error('E_OPERATOR: ${pod} still holds the lease of ${g} after 60 s')
			}
			time.sleep(200 * time.millisecond)
		}
	}
}

// leave — `pod`'s node out of every group's voters, then [node op=leave]
fn (mut s OpStoreXsp) leave(pod string, groups []string) ! {
	nid := op_leave_node(pod, s.did_of, s.node_of, s.nodes)!
	if pod !in s.node_of {
		eprintln('cx store-operator: ${pod} has no DID the placement names; its leave is node ${nid}, the one member no other pod is')
	}
	id := nid.u32()
	urls := s.addrs.keys().filter(it != pod).map(s.addrs[it].xsp)
	if urls.len == 0 {
		return error('E_OPERATOR: no other pod to send the leave through')
	}
	ms := s.peer(urls[0])
	for g in groups {
		st := grp_status_at(ms, urls, g) or { continue }
		vs := grp_ids(st.attr('voters'))
		if id !in vs {
			continue
		}
		grp_change_until(ms, urls,
			'[group-change group="${g}" voters="${grp_ids_text(vs.filter(it != id))}"${s.token_attr()}]') or {
			return error('E_OPERATOR: group ${g}: ${pod} did not leave: ${err.msg()}')
		}
	}
	ph, mut place := s.placement()!
	if n := place.node('${id}') {
		if n.state == 'left' {
			return
		}
	}
	grp_place_note(ph, mut place, grp_node_el('leave', '${id}', '', ''))!
}

// store_operator_rereplicate_plan — for each group under `rf` voters, the live
// member node ids to add, the lowest id first, up to the factor (none when no
// member is spare: the join of a replacement node restores the factor)
pub fn store_operator_rereplicate_plan(voters map[string][]u32, members []u32, rf int) map[string][]u32 {
	mut live := members.clone()
	live.sort()
	mut out := map[string][]u32{}
	for g, vs in voters {
		if vs.len >= rf {
			continue
		}
		mut add := []u32{}
		for m in live {
			if vs.len + add.len >= rf {
				break
			}
			if m !in vs {
				add << m
			}
		}
		if add.len > 0 {
			out[g] = add
		}
	}
	return out
}

// rereplicate — each group under op_rf voters gets the live members the plan
// names: a learner add, then a promotion once it has caught up (as a
// self-join does), through a pod that stays, under a join token
fn (mut s OpStoreXsp) rereplicate(groups []string) ! {
	_, mut place := s.placement()!
	mut pod_of := map[u32]string{}
	for p, id in s.node_of {
		if n := place.node(id) {
			if n.state != 'left' {
				pod_of[id.u32()] = p
			}
		}
	}
	if pod_of.len == 0 {
		return error('E_OPERATOR: rereplicate: no live member answered the last status')
	}
	urls := pod_of.values().map(s.addrs[it].xsp)
	ms := s.peer(urls[0])
	mut voters := map[string][]u32{}
	for g in groups {
		st := grp_status_at(ms, urls, g) or {
			return error('E_OPERATOR: rereplicate: no pod answered the status of ${g}')
		}
		voters[g] = grp_ids(st.attr('voters'))
	}
	plan := store_operator_rereplicate_plan(voters, pod_of.keys(), op_rf)
	for g, adds in plan {
		mut vs := voters[g].clone()
		for id in adds {
			p := pod_of[id]
			vt := '[voter id=${id} url="${s.addrs[p].xsp}" did="${s.did_of[p]}"]'
			grp_change_until(ms, urls,
				'[group-change group="${g}" learner="${id}"${s.token_attr()} ${vt}]') or {
				return error('E_OPERATOR: group ${g}: the learner add of ${p} refused: ${err.msg()}')
			}
			vs << id
			grp_change_until(ms, urls,
				'[group-change group="${g}" voters="${grp_ids_text(vs)}"${s.token_attr()} ${vt}]') or {
				return error('E_OPERATOR: group ${g}: the promotion of ${p} refused: ${err.msg()}')
			}
		}
	}
}
