module store

// cx-private#2036 kind5j (box-p, store 6f74749, 11-26): node-loss ok=false.
// The kind node under cxs-1 was stopped at 04:24Z; from 04:27:27Z on, every
// operator round failed 'E_OPERATOR: cxs-1 is no node the placement records'
// and cxs-1 sat Terminating on the dead node for good (chains=unread).
//   1. OpStoreXsp.status mapped pod -> node only through the DID a pod
//      answered THIS round, so a lost pod, the one a decommission is for,
//      had no node and its leave never ran. A pod that does not answer keeps
//      the DID it answered last (op_pod_dids), so it keeps its node, and the
//      placement's [node op=leave] reads as decommissioned once recorded.
//   2. A lost node's Pod delete was a plain DELETE (the dead kubelet never
//      confirms it: Terminating for good, the StatefulSet never recreates the
//      ordinal), and a lost top ordinal had no Pod delete at all. A lost
//      node's decommission force-deletes its Pod (gracePeriodSeconds=0).
//   3. The join after a lost node below the top named top+1 (a scale-up to 4)
//      while the StatefulSet also recreates the lost ordinal. It names the
//      lost ordinal (its effects: none, the StatefulSet recreates it).

fn nl_place(state2 string) map[string]PlaceNode {
	return {
		'1': PlaceNode{
			id:    '1'
			did:   'did:key:z1'
			state: 'member'
		}
		'2': PlaceNode{
			id:    '2'
			did:   'did:key:z2'
			state: state2
		}
		'3': PlaceNode{
			id:    '3'
			did:   'did:key:z3'
			state: 'member'
		}
	}
}

fn nl_k8s() OpK8s {
	return OpK8s{
		namespace:   'cxs-kind'
		statefulset: 'cxs'
		replicas:    3
		image:       'cxstore'
		version:     '2'
		groups:      ['placement', 'g']
	}
}

fn nl_node(name string) OpNode {
	return OpNode{
		name:        name
		version:     '2'
		ready:       true
		caught_up:   true
		cert_serial: 's1'
	}
}

fn nl_spec() OpCluster {
	return OpCluster{
		version:     '2'
		nodes:       3
		cert_serial: 's1'
	}
}

fn test_a_lost_pod_keeps_the_did_and_node_it_answered_last() {
	pods := ['cxs-0', 'cxs-1', 'cxs-2']
	last := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z3'
	}
	// this round cxs-1's node is stopped: it answers nothing
	now := {
		'cxs-0': 'did:key:z1'
		'cxs-2': 'did:key:z3'
	}
	dids := op_pod_dids(last, now, pods)
	assert dids['cxs-1'] == 'did:key:z2'
	assert op_node_of(dids, nl_place('member'))['cxs-1'] == '2'
	// a pod that answers with a new DID (a fresh node on that ordinal) is that node
	fresh := op_pod_dids(last, {
		'cxs-1': 'did:key:z9'
	}, pods)
	assert fresh['cxs-1'] == 'did:key:z9'
	// a pod never answered and never seen has no DID
	assert 'cxs-3' !in op_pod_dids(last, now, ['cxs-0', 'cxs-1', 'cxs-2', 'cxs-3'])
	// once its [node op=leave] is recorded the lost pod reads decommissioned
	st := store_operator_node_status(dids, map[string][]GrpSeen{}, nl_place('left'), [
		'placement',
		'g',
	])
	assert st['cxs-1'].decommissioned
	assert !st['cxs-1'].caught_up
}

fn test_a_lost_node_is_decommissioned_as_lost_and_its_pod_force_deleted() {
	mut ns := [nl_node('cxs-0'), nl_node('cxs-1'), nl_node('cxs-2')]
	ns[1] = OpNode{
		...ns[1]
		ready:   false
		gone_ms: 31000
	}
	acts := store_operator_step(nl_spec(), OpObserved{ nodes: ns, grace_ms: 30000 })
	assert acts.len == 1
	assert acts[0].kind == 'decommission' && acts[0].node == 'cxs-1' && acts[0].lost
	assert store_operator_effects(acts[0], nl_k8s()).map(it.text()) == [
		'store leave cxs-1 placement g',
		'k8s DELETE /api/v1/namespaces/cxs-kind/persistentvolumeclaims/data-cxs-1',
		'k8s DELETE /api/v1/namespaces/cxs-kind/pods/cxs-1?gracePeriodSeconds=0',
	]
	// a lost top ordinal: scaled away, its volume and its Pod deleted
	assert store_operator_effects(OpAction{
		kind: 'decommission'
		node: 'cxs-2'
		lost: true
	}, nl_k8s()).map(it.text()) == [
		'store leave cxs-2 placement g',
		'k8s PATCH /apis/apps/v1/namespaces/cxs-kind/statefulsets/cxs/scale {"spec":{"replicas":2}}',
		'k8s DELETE /api/v1/namespaces/cxs-kind/persistentvolumeclaims/data-cxs-2',
		'k8s DELETE /api/v1/namespaces/cxs-kind/pods/cxs-2?gracePeriodSeconds=0',
	]
	// a scale-down's decommission (a live node) is unchanged: no Pod delete
	assert store_operator_effects(OpAction{
		kind: 'decommission'
		node: 'cxs-2'
	}, nl_k8s()).map(it.text()) == [
		'store leave cxs-2 placement g',
		'k8s PATCH /apis/apps/v1/namespaces/cxs-kind/statefulsets/cxs/scale {"spec":{"replicas":2}}',
		'k8s DELETE /api/v1/namespaces/cxs-kind/persistentvolumeclaims/data-cxs-2',
	]
}

fn test_the_join_after_a_lost_node_names_its_ordinal_back() {
	mut ns := [nl_node('cxs-0'), nl_node('cxs-1'), nl_node('cxs-2')]
	ns[1] = OpNode{
		...ns[1]
		ready:          false
		caught_up:      false
		gone_ms:        60000
		decommissioned: true
	}
	acts := store_operator_step(nl_spec(), OpObserved{ nodes: ns, grace_ms: 30000 })
	assert acts.map('${it.kind} ${it.node}') == ['join cxs-1']
	// the StatefulSet recreates the ordinal itself: nothing to scale
	assert store_operator_effects(acts[0], nl_k8s()).len == 0
}

const nl_cluster = '{"apiVersion":"cx.dev/v1","kind":"CxStoreCluster","metadata":{"name":"cxs","namespace":"db"},"spec":{"version":"0.19.0","nodes":3,"certSerial":"s1"}}'

const nl_sts = '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3,"template":{"spec":{"containers":[{"name":"cx-store","image":"reg.example/cxstore:0.19.0"}]}}}}'

fn nl_pods(items []string) string {
	return '{"kind":"PodList","items":[${items.join(',')}]}'
}

fn nl_pod(name string, uid string, ready bool) string {
	return '{"metadata":{"name":"${name}","uid":"${uid}"},"spec":{"containers":[{"name":"cx-store","image":"reg.example/cxstore:0.19.0"}]},"status":{"conditions":[{"type":"Ready","status":"${if ready {
		'True'
	} else {
		'False'
	}}"}]}}'
}

fn test_a_recreated_pod_is_gone_from_its_own_first_sighting() {
	// the lost Pod's gone time is not the fresh Pod's: a fresh node on the
	// ordinal, joining past the old grace, is never decommissioned as lost
	mut st := OpRoundState{}
	up0 := nl_pod('cxs-0', 'u0', true)
	up2 := nl_pod('cxs-2', 'u2', true)
	lost := nl_pods([up0, nl_pod('cxs-1', 'u1', false), up2])
	_, o1, _ := store_operator_observe(nl_cluster, nl_sts, lost, map[string]OpNodeStatus{}, ['g'], 10_000, mut
		st)!
	assert !o1.nodes[1].ready && o1.nodes[1].gone_ms == 0
	_, o2, _ := store_operator_observe(nl_cluster, nl_sts, lost, map[string]OpNodeStatus{}, ['g'], 70_000, mut
		st)!
	assert o2.nodes[1].gone_ms == 60_000
	// force-deleted: no Pod at all for a round, still gone
	_, o3, _ := store_operator_observe(nl_cluster, nl_sts, nl_pods([up0, up2]), map[string]OpNodeStatus{},
		['g'], 75_000, mut st)!
	assert o3.nodes[1].gone_ms == 65_000
	// the StatefulSet's new Pod (another uid), not ready yet: gone from now
	fresh := nl_pods([up0, nl_pod('cxs-1', 'u9', false), up2])
	_, o4, _ := store_operator_observe(nl_cluster, nl_sts, fresh, map[string]OpNodeStatus{}, ['g'], 80_000, mut
		st)!
	assert o4.nodes[1].gone_ms == 0
	_, o5, _ := store_operator_observe(nl_cluster, nl_sts, fresh, map[string]OpNodeStatus{}, ['g'], 100_000, mut
		st)!
	assert o5.nodes[1].gone_ms == 20_000
}
