module store

// cx-private#2036 row O3, slice S7 piece 4 (the observe part): the run loop
// reads the CxStoreCluster, the StatefulSet and its Pods over the Kubernetes
// API (JSON) plus each node's store status, and turns them into the
// reconciler's inputs. A Pod missing or not ready is gone from the round it
// was first seen so; gone_ms counts from then, so the grace is waited out
// across rounds.

const obs_cluster = '{"apiVersion":"cx.dev/v1","kind":"CxStoreCluster","metadata":{"name":"cxs","namespace":"db"},"spec":{"version":"0.19.1","nodes":3,"certSerial":"s2"}}'

const obs_sts = '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3,"template":{"spec":{"containers":[{"name":"cx-store","image":"reg.example/cxstore:0.19.0"}]}}}}'

fn obs_pod(name string, tag string, ready bool) string {
	return '{"metadata":{"name":"${name}"},"spec":{"containers":[{"name":"cx-store","image":"reg.example/cxstore:${tag}"}]},"status":{"conditions":[{"type":"PodScheduled","status":"True"},{"type":"Ready","status":"${if ready {
		'True'
	} else {
		'False'
	}}"}]}}'
}

fn obs_pods(items []string) string {
	return '{"kind":"PodList","items":[${items.join(',')}]}'
}

fn obs_status() map[string]OpNodeStatus {
	return {
		'cxs-0': OpNodeStatus{
			caught_up:   true
			leases:      2
			cert_serial: 's1'
		}
		'cxs-1': OpNodeStatus{
			caught_up:   true
			leases:      1
			cert_serial: 's1'
		}
		'cxs-2': OpNodeStatus{
			caught_up:   true
			cert_serial: 's1'
		}
	}
}

fn test_observe_reads_the_spec_the_statefulset_and_the_pods() {
	mut st := OpRoundState{}
	spec, obs, k := store_operator_observe(obs_cluster, obs_sts, obs_pods([
		obs_pod('cxs-0', '0.19.0', true),
		obs_pod('cxs-1', '0.19.0', true),
		obs_pod('cxs-2', '0.19.0', true),
	]), obs_status(), ['g'], 1000, mut st)!
	assert spec == OpCluster{
		version:     '0.19.1'
		nodes:       3
		cert_serial: 's2'
	}
	assert k.namespace == 'db' && k.statefulset == 'cxs' && k.replicas == 3
	assert k.image == 'reg.example/cxstore' && k.version == '0.19.0'
	assert k.groups == ['g']
	assert obs.nodes.len == 3
	assert obs.nodes[0] == OpNode{
		name:        'cxs-0'
		version:     '0.19.0'
		ready:       true
		caught_up:   true
		cert_serial: 's1'
		leases:      2
	}
	assert obs.nodes.all(it.gone_ms == 0)
}

fn test_a_pod_gone_counts_from_the_round_it_was_first_seen_gone() {
	mut st := OpRoundState{}
	pods := obs_pods([obs_pod('cxs-0', '0.19.0', true), obs_pod('cxs-1', '0.19.0', false)])
	_, o1, _ :=
		store_operator_observe(obs_cluster, obs_sts, pods, obs_status(), ['g'], 10_000, mut st)!
	// cxs-1 not ready, cxs-2 missing: both gone from now
	assert o1.nodes.len == 3
	assert o1.nodes[1].name == 'cxs-1' && !o1.nodes[1].ready && o1.nodes[1].gone_ms == 0
	assert o1.nodes[2].name == 'cxs-2' && !o1.nodes[2].ready
	_, o2, _ :=
		store_operator_observe(obs_cluster, obs_sts, pods, obs_status(), ['g'], 70_000, mut st)!
	assert o2.nodes[1].gone_ms == 60_000
	assert o2.nodes[2].gone_ms == 60_000
	// cxs-1 back ready: no longer gone, and a later loss counts afresh
	back := obs_pods([obs_pod('cxs-0', '0.19.0', true), obs_pod('cxs-1', '0.19.0', true),
		obs_pod('cxs-2', '0.19.0', true)])
	_, o3, _ :=
		store_operator_observe(obs_cluster, obs_sts, back, obs_status(), ['g'], 80_000, mut st)!
	assert o3.nodes.all(it.gone_ms == 0 && it.ready)
	_, o4, _ :=
		store_operator_observe(obs_cluster, obs_sts, pods, obs_status(), ['g'], 90_000, mut st)!
	assert o4.nodes[1].gone_ms == 0
}

fn test_a_decommissioned_node_and_a_reload_come_from_the_store_status() {
	mut st := OpRoundState{}
	mut ns := obs_status()
	ns['cxs-2'] = OpNodeStatus{
		decommissioned: true
	}
	ns['cxs-1'] = OpNodeStatus{
		caught_up:   true
		reloading:   true
		cert_serial: 's1'
	}
	_, o, _ := store_operator_observe(obs_cluster, obs_sts, obs_pods([
		obs_pod('cxs-0', '0.19.0', true),
		obs_pod('cxs-1', '0.19.0', true),
	]), ns, ['g'], 5, mut st)!
	assert o.nodes[1].reloading
	assert o.nodes[2].decommissioned
	// a node with no store status is not caught up
	ns.delete('cxs-0')
	_, o2, _ := store_operator_observe(obs_cluster, obs_sts, obs_pods([
		obs_pod('cxs-0', '0.19.0', true),
	]), ns, ['g'], 6, mut st)!
	assert !o2.nodes[0].caught_up
}

fn test_observe_refuses_what_it_cannot_read() {
	mut st := OpRoundState{}
	store_operator_observe('{"spec":{}}', obs_sts, obs_pods([]), obs_status(), ['g'], 0, mut st) or {
		assert err.msg().contains('spec.nodes'), err.msg()
		store_operator_observe(obs_cluster, 'not json', obs_pods([]), obs_status(), [
			'g',
		], 0, mut st) or {
			assert err.msg().contains('StatefulSet'), err.msg()
			return
		}
		assert false, 'a StatefulSet that is not JSON was read'
		return
	}
	assert false, 'a CxStoreCluster with no spec.nodes was read'
}

// rereplicate: the round's under_replicated is the sum of what the
// leaseholders report (each group has one leaseholder)
fn test_under_replicated_sums_the_leaseholders_reports() {
	mut st := OpRoundState{}
	mut ns := obs_status()
	ns['cxs-0'] = OpNodeStatus{
		...ns['cxs-0']
		under_replicated: 2
	}
	ns['cxs-1'] = OpNodeStatus{
		...ns['cxs-1']
		under_replicated: 1
	}
	_, o, _ := store_operator_observe(obs_cluster, obs_sts, obs_pods([
		obs_pod('cxs-0', '0.19.0', true),
		obs_pod('cxs-1', '0.19.0', true),
		obs_pod('cxs-2', '0.19.0', true),
	]), ns, ['g'], 5, mut st)!
	assert o.under_replicated == 3
}
