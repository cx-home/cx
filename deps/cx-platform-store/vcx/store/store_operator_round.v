module store

// store_operator_round.v — one round of the operator's run loop
// (cx-private#2036 row O3, slice S7 piece 4): read the CxStoreCluster, the
// StatefulSet and its Pods over the API, each node's status through the
// store, step the reconciler, and apply each effect where it belongs — k8s
// effects to the API server, store effects through the store side. The
// template's image moves first when the spec's version changed (updateStrategy
// OnDelete, so no Pod restarts until a restart step).

// OpStoreIO — the store side of a round: the nodes' status, and the store
// effects (drain, leave, rebalance, config-reload)
pub interface OpStoreIO {
mut:
	status(pods []string, groups []string) !map[string]OpNodeStatus
	apply(e OpEffect) !
}

// OpRound — what a round decided and did
pub struct OpRound {
pub:
	actions []OpAction
	effects []OpEffect
}

// op_member_groups — every group a node is a member of: placement first, then
// the data groups (the chart's CX_STORE_GROUPS names only those), once each.
// A leave, a drain, a rereplicate and the caught-up read cover placement too
// (cx-private#2036 box-1 ks 1525: a decommissioned node stayed a placement
// voter, and the next node lost took placement's quorum with it).
pub fn op_member_groups(groups []string) []string {
	mut out := ['placement']
	for g in groups {
		if g !in out {
			out << g
		}
	}
	return out
}

pub fn store_operator_round(api K8sApi, mut sio OpStoreIO, namespace string, name string, data_groups []string, grace_ms i64, now_ms i64, mut st OpRoundState) !OpRound {
	groups := op_member_groups(data_groups)
	cj, sj, pj := api.read_cluster(namespace, name)!
	// the pods the StatefulSet should have, for the store side to ask
	mut probe := OpRoundState{
		gone_since: st.gone_since.clone()
		gone_uid:   st.gone_uid.clone()
	}
	_, pre, _ := store_operator_observe(cj, sj, pj, map[string]OpNodeStatus{}, groups, now_ms, mut
		probe)!
	status := sio.status(pre.nodes.map(it.name), groups)!
	spec, obs0, k := store_operator_observe(cj, sj, pj, status, groups, now_ms, mut st)!
	obs := OpObserved{
		...obs0
		grace_ms: grace_ms
	}
	mut effects := []OpEffect{}
	if ie := store_operator_image_effect(spec, k) {
		api.apply(ie)!
		effects << ie
	}
	actions := store_operator_step(spec, obs)
	for a in actions {
		for e in store_operator_effects(a, k) {
			if e.kind == 'k8s' {
				api.apply(e)!
			} else {
				sio.apply(e)!
			}
			effects << e
		}
	}
	return OpRound{
		actions: actions
		effects: effects
	}
}
