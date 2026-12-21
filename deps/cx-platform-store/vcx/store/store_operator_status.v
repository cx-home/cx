module store

// store_operator_status.v — the store side of an operator round
// (cx-private#2036 row O3, slice S7 piece 4): each node's OpNodeStatus from
// what its daemon says of every group (group-status at that pod) and from the
// placement's [node] records (a pod is a node through its DID, read from its
// capabilities: the node id lives in the pod's volume, not its ordinal).

// GrpSeen — one group as one daemon reports it
// op_caught_up_lag — how far behind the highest commit a node may apply and be
// caught up: the pods' statuses are read one after another while writes
// commit, so a follower is always a few entries behind the snapshot
pub const op_caught_up_lag = 256

pub struct GrpSeen {
pub:
	group       string
	leaseholder bool
	commit      u64
	applied     u64
	voters      int // the group's voter count as this daemon knows it (0 = unknown)
}

// op_rf — the replication factor the operator restores after a node loss (RF3)
pub const op_rf = 3

pub fn store_operator_node_status(pod_dids map[string]string, seen map[string][]GrpSeen, place map[string]PlaceNode, groups []string) map[string]OpNodeStatus {
	// the highest commit any daemon reports per group: the leaseholder's
	mut top := map[string]u64{}
	for _, gs in seen {
		for g in gs {
			if g.commit > top[g.group] {
				top[g.group] = g.commit
			}
		}
	}
	mut by_did := map[string]PlaceNode{}
	for _, n in place {
		by_did[n.did] = n
	}
	mut out := map[string]OpNodeStatus{}
	for pod, did in pod_dids {
		node := by_did[did] or { PlaceNode{} }
		gs := seen[pod] or { []GrpSeen{} }
		mut leases := 0
		mut under := 0
		mut caught := node.id != '' && node.state != 'left'
		for name in groups {
			hits := gs.filter(it.group == name)
			if hits.len == 0 {
				caught = false
				continue
			}
			if hits[0].leaseholder {
				leases++
				// a group under the factor counts once, at its leaseholder
				if hits[0].voters > 0 && hits[0].voters < op_rf {
					under++
				}
			}
			if hits[0].applied + u64(op_caught_up_lag) < top[name] {
				caught = false
			}
		}
		out[pod] = OpNodeStatus{
			caught_up:        caught
			leases:           leases
			cert_serial:      node.cert
			decommissioned:   node.state == 'left'
			under_replicated: under
		}
	}
	return out
}
