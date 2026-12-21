module store

// cx-private#2036 row O3, slice S7 piece 4 (the pure part): what the
// operator's run loop does for each OpAction the reconciler yields, on a
// CxStoreCluster served by a self-joining StatefulSet (the Helm chart's,
// piece 5: pod <sts>-<ordinal>, pod 0 runs --init, the rest --join pod 0).
//   join          the StatefulSet scaled to cover the node's ordinal (the
//                 pod self-joins); a lost pod's ordinal is recreated by the
//                 StatefulSet itself: nothing to scale
//   drain         every lease the node holds moved off it (group-transfer)
//   restart       the Pod deleted (updateStrategy OnDelete: it comes back on
//                 the template's new image)
//   decommission  the node removed from every group's voters, its
//                 [node op=leave] recorded, then: the highest ordinal is
//                 scaled away and its PVC deleted (cx-private#2036 kind5h:
//                 a later scale-up to it starts a fresh node); a lower one
//                 (a lost node) has its Pod and PVC deleted so its ordinal
//                 rejoins as a fresh node
//   rereplicate   $store:rebalance with the re-replicate goal
//   rotate-cert   a config reload at the node (cert-manager rewrote its
//                 mounted Secret)
//   refuse        the CxStoreCluster's status condition, nothing else
// Before any step the run loop sets the StatefulSet's image to the spec's
// version (OnDelete: no Pod restarts until a restart step).

fn oe_k8s() OpK8s {
	return OpK8s{
		namespace:   'ns'
		statefulset: 'cx'
		replicas:    3
		image:       'ghcr.io/cx-home/cx'
		version:     'v1'
		groups:      ['placement', 'g']
	}
}

fn oe(acts []OpEffect) []string {
	return acts.map(it.text())
}

fn test_join_scales_the_statefulset_only_past_its_replicas() {
	assert oe(store_operator_effects(OpAction{ kind: 'join', node: 'cx-3' }, oe_k8s())) == [
		'k8s PATCH /apis/apps/v1/namespaces/ns/statefulsets/cx/scale {"spec":{"replicas":4}}',
	]
	// a lost pod's ordinal: the StatefulSet recreates it, nothing to scale
	assert store_operator_effects(OpAction{ kind: 'join', node: 'cx-1' }, oe_k8s()).len == 0
}

fn test_drain_restart_rereplicate_rotate_refuse() {
	assert oe(store_operator_effects(OpAction{ kind: 'drain', node: 'cx-0' }, oe_k8s())) == [
		'store drain cx-0 placement g',
	]
	assert oe(store_operator_effects(OpAction{ kind: 'restart', node: 'cx-0' }, oe_k8s())) == [
		'k8s DELETE /api/v1/namespaces/ns/pods/cx-0',
	]
	assert oe(store_operator_effects(OpAction{ kind: 'rereplicate' }, oe_k8s())) == [
		'store rebalance rereplicate placement g',
	]
	assert oe(store_operator_effects(OpAction{ kind: 'rotate-cert', node: 'cx-2' }, oe_k8s())) == [
		'store config-reload cx-2',
	]
	r := store_operator_effects(OpAction{ kind: 'refuse', why: 'the floor is 3' }, oe_k8s())
	assert r.len == 1 && r[0].kind == 'status' && r[0].body.contains('the floor is 3'), oe(r).str()
}

fn test_decommission_scales_away_the_highest_ordinal_and_recreates_a_lower_one() {
	k := OpK8s{
		...oe_k8s()
		replicas: 4
	}
	assert oe(store_operator_effects(OpAction{ kind: 'decommission', node: 'cx-3' }, k)) == [
		'store leave cx-3 placement g',
		'k8s PATCH /apis/apps/v1/namespaces/ns/statefulsets/cx/scale {"spec":{"replicas":3}}',
		'k8s DELETE /api/v1/namespaces/ns/persistentvolumeclaims/data-cx-3',
	]
	assert oe(store_operator_effects(OpAction{ kind: 'decommission', node: 'cx-1' }, k)) == [
		'store leave cx-1 placement g',
		'k8s DELETE /api/v1/namespaces/ns/persistentvolumeclaims/data-cx-1',
		'k8s DELETE /api/v1/namespaces/ns/pods/cx-1',
	]
}

fn test_the_image_follows_the_spec_before_any_step() {
	assert store_operator_image_effect(OpCluster{ version: 'v1', nodes: 3 }, oe_k8s()) == none
	e := store_operator_image_effect(OpCluster{ version: 'v2', nodes: 3 }, oe_k8s()) or {
		panic('no image patch for a new version')
	}
	assert e.text() == 'k8s PATCH /apis/apps/v1/namespaces/ns/statefulsets/cx {"spec":{"updateStrategy":{"type":"OnDelete"},"template":{"spec":{"containers":[{"name":"cx-store","image":"ghcr.io/cx-home/cx:v2"}]}}}}'
	// cx-platform-store#85: a strategic merge patch, so the containers list is merged
	// by name and the container keeps its command, args and mounts
	assert e.ctype == 'application/strategic-merge-patch+json'
}
