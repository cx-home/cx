module store

// cx-private#2036 box-1 ks 1525 (store 2b2a793, 11-26): node-loss ok=false
// 'the cluster has 2 nodes, the spec 3'. The run's scale-down had
// decommissioned cxs-3 (node 4) at 15:50:39Z; after node 2 (cxs-1) was lost
// every decommission round failed 'E_JOURNAL_OPEN_FAILED: group placement: no
// leaseholder took the journal-append (296 not-leaseholder, the last naming
// none)'. The chart hands the operator CX_STORE_GROUPS = the DATA groups
// beside placement ('g'), and the operator's leave / drain / rereplicate /
// status walked only those: node 4 left g but stayed a PLACEMENT voter, so
// placement was {1,2,3,4} with node 4 gone, and losing node 2 left 2 of 4 —
// no quorum, no leaseholder, nothing could be decommissioned again.
//   1. op_member_groups: placement first, then the data groups, once each.
//   2. The operator's settings from the chart's environment carry placement.
//   3. A decommission's leave and a drain built from those settings take the
//      node out of (and the lease off) placement too.

fn test_member_groups_put_placement_first_once() {
	assert op_member_groups(['g']) == ['placement', 'g']
	assert op_member_groups(['g', 'h']) == ['placement', 'g', 'h']
	assert op_member_groups(['placement', 'g']) == ['placement', 'g']
	assert op_member_groups(['g', 'placement']) == ['placement', 'g']
	assert op_member_groups([]string{}) == ['placement']
}

fn test_operator_settings_from_the_chart_carry_placement() {
	c := store_operator_settings({
		'POD_NAMESPACE':    'ks-kind'
		'CX_STORE_RELEASE': 'cxs'
		'CX_STORE_GROUPS':  'g'
	})!
	assert c.groups == ['placement', 'g']
}

fn test_a_decommission_leaves_placement_too() {
	c := store_operator_settings({
		'POD_NAMESPACE':    'ks-kind'
		'CX_STORE_RELEASE': 'cxs'
		'CX_STORE_GROUPS':  'g'
	})!
	k := OpK8s{
		namespace:   'ks-kind'
		statefulset: 'cxs'
		replicas:    4
		image:       'cx'
		version:     '1'
		groups:      c.groups
	}
	leave := store_operator_effects(OpAction{ kind: 'decommission', node: 'cxs-3' }, k)
	assert leave.len > 0 && leave[0].text() == 'store leave cxs-3 placement g', leave.map(it.text()).str()
	drain := store_operator_effects(OpAction{ kind: 'drain', node: 'cxs-0' }, k)
	assert drain.map(it.text()) == ['store drain cxs-0 placement g']
}
