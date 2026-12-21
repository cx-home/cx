module store

// cx-private#2036 kind5l cert-rotation (box-p, store c82b6ed, 11-26): after
// three noop reloads of cxs-0 (09:25:38-48Z, before the kubelet re-mounted
// the rotated Secret) the operator took no action for 30 min with the spec's
// certSerial unmet. Its rounds took ~155 s under TLS and read the pods one
// after another while the writer committed ~1,400 entries/s, so a pod read
// before the highest commit was read sat more than op_caught_up_lag behind it
// and read not caught up: the step does nothing while a node is out of
// service. A pod read before the highest commit is asked again after it; its
// answer then is compared with a commit that was read earlier.

fn ra_seen(commit u64, applied u64, lease bool) []GrpSeen {
	return [
		GrpSeen{
			group:       'g'
			leaseholder: lease
			commit:      commit
			applied:     applied
			voters:      3
		},
	]
}

fn ra_nodes() map[string]PlaceNode {
	mut out := map[string]PlaceNode{}
	for i in 1 .. 4 {
		out['${i}'] = PlaceNode{
			id:    '${i}'
			did:   'did:key:z${i}'
			state: 'member'
		}
	}
	return out
}

fn test_the_pods_read_before_the_highest_commit_are_read_again() {
	// cxs-0 read at t, cxs-1 (the leaseholder) 50 s later, cxs-2 after it
	seen := {
		'cxs-0': ra_seen(100_000, 100_000, false)
		'cxs-1': ra_seen(170_000, 170_000, true)
		'cxs-2': ra_seen(170_100, 170_050, false)
	}
	assert op_read_again(seen, ['g']) == ['cxs-0']
	// read again after the highest commit: caught up
	mut again := seen.clone()
	again['cxs-0'] = op_cap_commits(ra_seen(171_000, 170_900, false), op_top(seen))
	assert again['cxs-0'][0].commit == 170_100
	assert op_read_again(again, ['g']).len == 0
	st := store_operator_node_status({
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z3'
	}, again, ra_nodes(), ['g'])
	assert st['cxs-0'].caught_up && st['cxs-1'].caught_up && st['cxs-2'].caught_up
}

fn test_a_pod_that_answered_no_group_is_not_read_again() {
	seen := {
		'cxs-0': []GrpSeen{}
		'cxs-1': ra_seen(500, 500, true)
	}
	assert op_read_again(seen, ['g']).len == 0
}

fn test_why_a_pod_is_not_caught_up() {
	seen := {
		'cxs-0': ra_seen(100_000, 100_000, false)
		'cxs-1': ra_seen(170_000, 170_000, true)
		'cxs-2': []GrpSeen{}
	}
	why := op_behind_why(seen, ['g'])
	assert why['cxs-0'] == 'g: applied 100000 of 170000'
	assert why['cxs-2'] == 'g: no answer'
	assert 'cxs-1' !in why
}
