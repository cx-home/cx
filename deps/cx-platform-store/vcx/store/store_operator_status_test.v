module store

// cx-private#2036 row O3, slice S7 piece 4 (the store side of a round): each
// node's OpNodeStatus from what its daemon says of every group (group-status
// at that node) and from the placement's [node] records.

fn st_place() map[string]PlaceNode {
	return {
		'1': PlaceNode{
			id:    '1'
			did:   'did:key:z1'
			cert:  'c1'
			state: 'member'
		}
		'2': PlaceNode{
			id:    '2'
			did:   'did:key:z2'
			cert:  'c1'
			state: 'member'
		}
		'4': PlaceNode{
			id:    '4'
			did:   'did:key:z4'
			cert:  'c2'
			state: 'left'
		}
	}
}

fn test_leases_caught_up_cert_and_decommission() {
	pod_dids := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z4'
	}
	seen := {
		'cxs-0': [
			GrpSeen{
				group:       'placement'
				leaseholder: true
				commit:      40
				applied:     40
			},
			GrpSeen{
				group:       'g'
				leaseholder: true
				commit:      5000
				applied:     5000
			},
		]
		'cxs-1': [GrpSeen{
			group:   'placement'
			commit:  40
			applied: 40
		}, GrpSeen{
			group:   'g'
			commit:  4000
			applied: 3900
		}]
	}
	s := store_operator_node_status(pod_dids, seen, st_place(), ['placement', 'g'])
	assert s['cxs-0'] == OpNodeStatus{
		caught_up:   true
		leases:      2
		cert_serial: 'c1'
	}
	// behind the leaseholder's commit on g by more than op_caught_up_lag:
	// not caught up, no leases
	assert s['cxs-1'] == OpNodeStatus{
		caught_up:   false
		leases:      0
		cert_serial: 'c1'
	}
	// left the placement: decommissioned, whatever it answers
	assert s['cxs-2'].decommissioned
	assert !s['cxs-2'].caught_up
}

fn test_a_node_missing_a_group_or_unknown_to_the_placement_is_not_caught_up() {
	pod_dids := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z9'
	}
	seen := {
		'cxs-0': [
			GrpSeen{
				group:       'placement'
				leaseholder: true
				commit:      5
				applied:     5
			},
		]
		'cxs-1': [GrpSeen{
			group:   'placement'
			commit:  5
			applied: 5
		}, GrpSeen{
			group:   'g'
			commit:  1
			applied: 1
		}]
	}
	s := store_operator_node_status(pod_dids, seen, st_place(), ['placement', 'g'])
	// cxs-0 did not answer for g
	assert !s['cxs-0'].caught_up
	assert s['cxs-0'].leases == 1
	// cxs-1's DID is no node the placement records yet (still joining)
	assert !s['cxs-1'].caught_up
	assert s['cxs-1'].cert_serial == ''
}

fn test_a_follower_a_few_entries_behind_under_writes_is_caught_up() {
	// the statuses are read one pod after another while a writer appends: a
	// follower inside op_caught_up_lag of the highest commit is caught up
	pod_dids := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
	}
	seen := {
		'cxs-0': [
			GrpSeen{
				group:       'g'
				leaseholder: true
				commit:      1000
				applied:     1000
			},
		]
		'cxs-1': [
			GrpSeen{
				group:   'g'
				commit:  1000 - u64(op_caught_up_lag) + 1
				applied: 1000 - u64(op_caught_up_lag)
			},
		]
	}
	s := store_operator_node_status(pod_dids, seen, st_place(), ['g'])
	assert s['cxs-1'].caught_up
}

// rereplicate (O3 node loss): a group's leaseholder reports how many voters
// the group has; a group under op_rf voters counts once, at its leaseholder
// (a follower's view and an unknown count, 0, do not count)
fn test_a_leaseholder_reports_its_groups_under_the_replication_factor() {
	pod_dids := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
	}
	seen := {
		'cxs-0': [
			GrpSeen{
				group:       'placement'
				leaseholder: true
				commit:      40
				applied:     40
				voters:      2
			},
			GrpSeen{
				group:       'g'
				leaseholder: true
				commit:      50
				applied:     50
				voters:      3
			},
		]
		'cxs-1': [
			GrpSeen{
				group:   'placement'
				commit:  40
				applied: 40
				voters:  2
			},
			GrpSeen{
				group:       'h'
				leaseholder: true
				commit:      9
				applied:     9
			},
		]
	}
	s := store_operator_node_status(pod_dids, seen, st_place(), ['placement', 'g', 'h'])
	assert s['cxs-0'].under_replicated == 1
	assert s['cxs-1'].under_replicated == 0
}
