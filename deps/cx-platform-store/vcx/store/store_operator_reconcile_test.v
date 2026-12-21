module store

// cx-private#2036 row O3 (the design §4.10, cx-private#784 issuecomment-6171102024):
// the operator scenarios — node loss, rolling upgrade, scale up, scale down,
// certificate rotation — asserted on the reconciler as a pure step function
// over (the CxStoreCluster spec, the observed nodes) -> the next actions, with
// no Kubernetes. The kind job (Linux CI) drives the same five scenarios end to
// end; this file is the part every box runs.
//
// RED FIRST: store_operator_step and the Op* types do not exist yet (slice S7
// is unbuilt). The invariants every case holds:
//   - at most one node is taken out of service (drained, restarted,
//     decommissioned, rotated) per step, so an RF3 group keeps its quorum;
//   - a node is touched again only after it reports ready and caught up;
//   - a steady cluster yields no action (the step is idempotent).

fn opn(name string) OpNode {
	return OpNode{
		name:        name
		version:     'v1'
		ready:       true
		caught_up:   true
		cert_serial: 's1'
	}
}

fn op3() []OpNode {
	return [opn('n1'), opn('n2'), opn('n3')]
}

fn op_spec() OpCluster {
	return OpCluster{
		version:     'v1'
		nodes:       3
		cert_serial: 's1'
	}
}

fn op_kinds(acts []OpAction) []string {
	return acts.map('${it.kind} ${it.node}'.trim_space())
}

fn test_a_steady_cluster_yields_no_action() {
	assert store_operator_step(op_spec(), OpObserved{ nodes: op3(), grace_ms: 30000 }).len == 0
}

// node loss: Pod gone past its grace -> decommission entry -> re-replicate
fn test_node_loss_decommissions_after_the_grace_then_re_replicates() {
	mut ns := op3()
	ns[1] = OpNode{
		...ns[1]
		ready:   false
		gone_ms: 10000
	}
	// inside the grace: wait, never decommission
	assert store_operator_step(op_spec(), OpObserved{ nodes: ns, grace_ms: 30000 }).len == 0
	ns[1] = OpNode{
		...ns[1]
		gone_ms: 31000
	}
	assert op_kinds(store_operator_step(op_spec(), OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'decommission n2',
	]
	ns[1] = OpNode{
		...ns[1]
		decommissioned: true
	}
	acts := store_operator_step(op_spec(), OpObserved{
		nodes:            ns
		grace_ms:         30000
		under_replicated: 12
	})
	// re-replicate first, and the spec's 3 nodes are restored by a join of the
	// lost ordinal: its Pod and PVC were deleted, so the StatefulSet recreates
	// it as a fresh node (cx-private#2036 kind5j; it was 'join n4', a scale-up
	// past the spec while the StatefulSet also brought n2 back)
	assert op_kinds(acts) == ['rereplicate', 'join n2']
}

// rolling upgrade: drain leases off one node -> restart -> wait until caught up -> next
fn test_rolling_upgrade_moves_one_node_at_a_time() {
	spec := OpCluster{
		...op_spec()
		version: 'v2'
	}
	mut ns := op3()
	ns[0] = OpNode{
		...ns[0]
		leases: 4
	}
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'drain n1',
	]
	ns[0] = OpNode{
		...ns[0]
		leases: 0
	}
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'restart n1',
	]
	ns[0] = OpNode{
		...ns[0]
		version:   'v2'
		caught_up: false
	}
	// n1 is on v2 but behind: no other node is touched
	assert store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 }).len == 0
	ns[0] = OpNode{
		...ns[0]
		caught_up: true
	}
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'restart n2',
	]
}

// scale up: one join per step, the next only once the joined node is caught up
fn test_scale_up_joins_one_node_at_a_time() {
	spec := OpCluster{
		...op_spec()
		nodes: 5
	}
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: op3(), grace_ms: 30000 })) == [
		'join n4',
	]
	mut ns := op3()
	ns << OpNode{
		...opn('n4')
		caught_up: false
	}
	assert store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 }).len == 0
	ns[3] = opn('n4')
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'join n5',
	]
}

// scale down: drain then decommission the highest ordinal; never below RF3
fn test_scale_down_drains_then_decommissions_and_refuses_below_three() {
	mut ns := op3()
	ns << OpNode{
		...opn('n4')
		leases: 2
	}
	assert op_kinds(store_operator_step(op_spec(), OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'drain n4',
	]
	ns[3] = OpNode{
		...ns[3]
		leases: 0
	}
	assert op_kinds(store_operator_step(op_spec(), OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'decommission n4',
	]
	two := OpCluster{
		...op_spec()
		nodes: 2
	}
	acts := store_operator_step(two, OpObserved{ nodes: op3(), grace_ms: 30000 })
	assert op_kinds(acts) == ['refuse']
	assert acts[0].why.contains('3')
}

// certificate rotation: a reload per node (no restart), recorded as an entry, one node at a time
fn test_certificate_rotation_reloads_one_node_at_a_time() {
	spec := OpCluster{
		...op_spec()
		cert_serial: 's2'
	}
	mut ns := op3()
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'rotate-cert n1',
	]
	// n1's reload is in flight and it has not reported s2 yet: wait
	ns[0] = OpNode{
		...ns[0]
		reloading: true
	}
	assert store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 }).len == 0
	ns[0] = OpNode{
		...ns[0]
		reloading:   false
		cert_serial: 's2'
	}
	assert op_kinds(store_operator_step(spec, OpObserved{ nodes: ns, grace_ms: 30000 })) == [
		'rotate-cert n2',
	]
}
