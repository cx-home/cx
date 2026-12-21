module store

// cx-private#2036 row O3, kind5h's scale-down fault (store b2e987a, box-p
// 11-25): scale-up 3 -> 4 joined cxs-3 (node 4); the spec back to 3
// decommissioned it (leave + the StatefulSet scaled to 3) but its PVC stayed.
// The scale-down scenario's spec 3 -> 4 then scaled cxs-3 back: the pod came
// up on that PVC with node 4's identity, which the placement records as left,
// so the operator counted it decommissioned and joined cxs-4 too — replicas 5
// for spec 4, then 5 for spec 3 once cxs-4 never caught up.
//
// The run loop's effects of decommission -> observe, on a model of the
// StatefulSet (ordinals 0..replicas, a pod's identity from its PVC) and the
// placement: a decommissioned ordinal never re-joins with its old identity,
// and the StatefulSet's replicas end at the spec.

fn rj_opn(name string) OpNode {
	return OpNode{
		name:        name
		version:     'v1'
		ready:       true
		caught_up:   true
		cert_serial: 's1'
	}
}

fn rj_kinds(acts []OpAction) []string {
	return acts.map('${it.kind} ${it.node}'.trim_space())
}

struct RjModel {
mut:
	replicas int
	pvc      map[int]int // ordinal -> the node id its volume holds
	pods     map[int]int // ordinal -> the node id the running pod serves as
	place    map[int]string // node id -> member | left
	next_id  int = 1
}

// rj_settle — the StatefulSet's controller: pods past replicas go, missing
// ordinals start on their PVC (a fresh identity when there is none)
fn (mut m RjModel) settle() {
	for o in m.pods.keys() {
		if o >= m.replicas {
			m.pods.delete(o)
		}
	}
	for o in 0 .. m.replicas {
		if o in m.pods {
			continue
		}
		id := m.pvc[o] or {
			nid := m.next_id
			m.next_id++
			m.pvc[o] = nid
			m.place[nid] = 'member'
			nid
		}
		m.pods[o] = id
	}
}

fn (m &RjModel) observe() OpObserved {
	mut nodes := []OpNode{}
	for o in 0 .. m.replicas {
		id := m.pods[o] or { continue }
		st := m.place[id] or { '' }
		nodes << OpNode{
			name:           'cxs-${o}'
			version:        'v1'
			ready:          true
			caught_up:      st == 'member'
			cert_serial:    's1'
			decommissioned: st == 'left'
		}
	}
	return OpObserved{
		nodes:    nodes
		grace_ms: 30000
	}
}

fn (mut m RjModel) apply(e OpEffect) {
	if e.kind == 'store' && e.verb == 'leave' {
		_, o := op_name_split(e.body.fields()[0])
		if id := m.pods[o] {
			m.place[id] = 'left'
		}
		return
	}
	if e.kind != 'k8s' {
		return
	}
	if e.verb == 'PATCH' && e.path.ends_with('/scale') {
		m.replicas = e.body.all_after('"replicas":').all_before('}').int()
	} else if e.verb == 'DELETE' && e.path.contains('/persistentvolumeclaims/data-cxs-') {
		m.pvc.delete(e.path.all_after_last('-').int())
	} else if e.verb == 'DELETE' && e.path.contains('/pods/cxs-') {
		m.pods.delete(e.path.all_after_last('-').int())
	}
}

// rj_run — operator rounds until a steady round; the rounds taken
fn (mut m RjModel) run(spec int) int {
	for r in 0 .. 40 {
		m.settle()
		k := OpK8s{
			namespace:   'cxs-kind'
			statefulset: 'cxs'
			replicas:    m.replicas
			image:       'cxstore'
			version:     'v1'
			groups:      ['placement', 'g']
		}
		acts := store_operator_step(OpCluster{ version: 'v1', nodes: spec, cert_serial: 's1' },
			m.observe())
		if acts.len == 0 {
			return r
		}
		for a in acts {
			for e in store_operator_effects(a, k) {
				m.apply(e)
			}
		}
	}
	return 40
}

fn (m &RjModel) members() int {
	mut n := 0
	for o in 0 .. m.replicas {
		id := m.pods[o] or { continue }
		if (m.place[id] or { '' }) == 'member' {
			n++
		}
	}
	return n
}

fn test_kind5h_scale_down_a_decommissioned_ordinal_does_not_rejoin_by_name() {
	mut m := RjModel{
		replicas: 3
	}
	m.settle()
	// scale-up 3 -> 4: cxs-3 joins as node 4
	assert m.run(4) < 40
	assert m.replicas == 4 && m.members() == 4
	assert m.pods[3] or { 0 } == 4
	// the spec back to 3: node 4 decommissioned, the StatefulSet at 3
	assert m.run(3) < 40
	assert m.replicas == 3 && m.members() == 3, 'replicas ${m.replicas} members ${m.members()}'
	assert m.place[4] or { '' } == 'left'
	// kind5h's scale-down scenario: spec 3 -> 4 -> 3
	assert m.run(4) < 40
	assert m.replicas == 4, 'spec 4: the StatefulSet has ${m.replicas} replicas (kind5h: 5)'
	assert m.members() == 4
	id3 := m.pods[3] or { 0 }
	assert id3 != 4, 'cxs-3 came back as node 4, which left'
	assert m.run(3) < 40
	assert m.replicas == 3, 'spec 3: the StatefulSet has ${m.replicas} replicas (kind5h: 5)'
	assert m.members() == 3
}

// a cluster already holding a stale identity (a PVC an older operator kept):
// the decommissioned pod inside the StatefulSet is recycled, not joined around
fn test_a_ready_pod_with_a_left_identity_is_recycled_not_joined_around() {
	mut ns := [rj_opn('cxs-0'), rj_opn('cxs-1'), rj_opn('cxs-2'),
		OpNode{
			...rj_opn('cxs-3')
			decommissioned: true
		}]
	acts := store_operator_step(OpCluster{ version: 'v1', nodes: 4, cert_serial: 's1' },
		OpObserved{ nodes: ns, grace_ms: 30000 })
	assert rj_kinds(acts) == ['decommission cxs-3'], rj_kinds(acts).str()
	// a pod that is going (not ready) is not recycled again
	ns[3] = OpNode{
		...ns[3]
		ready: false
	}
	acts2 := store_operator_step(OpCluster{ version: 'v1', nodes: 4, cert_serial: 's1' },
		OpObserved{ nodes: ns, grace_ms: 30000 })
	assert 'decommission cxs-3' !in rj_kinds(acts2), rj_kinds(acts2).str()
}

fn test_decommission_of_the_highest_ordinal_deletes_its_pvc() {
	k := OpK8s{
		namespace:   'ns'
		statefulset: 'cx'
		replicas:    4
		image:       'ghcr.io/cx-home/cx'
		version:     'v1'
		groups:      ['placement', 'g']
	}
	assert store_operator_effects(OpAction{ kind: 'decommission', node: 'cx-3' }, k).map(it.text()) == [
		'store leave cx-3 placement g',
		'k8s PATCH /apis/apps/v1/namespaces/ns/statefulsets/cx/scale {"spec":{"replicas":3}}',
		'k8s DELETE /api/v1/namespaces/ns/persistentvolumeclaims/data-cx-3',
	]
}
