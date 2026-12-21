module store

// cx-private#2036 kind5m scale-down (box-p, store f380006, 11-26): from 12:15 to
// 13:20 the operator took no action and wrote nothing. Its rounds ran (they
// read every pod's capabilities), and the one 'not caught up' line it had
// written last, 'cxs-2 (g: applied 2402675 of 2518571)', held every round. A
// pod whose capabilities read failed this round keeps the DID it answered
// last and reads not caught up, so the step waits on it. The line named only
// the pods that answered, though, and the read's error was dropped. The
// operator names every pod the step waits on, and why.

fn ww_seen(commit u64, applied u64) []GrpSeen {
	return [
		GrpSeen{
			group:   'g'
			commit:  commit
			applied: applied
			voters:  3
		},
	]
}

fn ww_nodes() map[string]PlaceNode {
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

fn test_a_pod_that_did_not_answer_this_round_is_named_with_its_error() {
	did_of := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z3'
	}
	// cxs-2 answered (behind); cxs-0 and cxs-1 did not answer their capabilities
	seen := {
		'cxs-2': ww_seen(2518571, 2402675)
	}
	unread := {
		'cxs-0': 'capabilities: read timed out'
		'cxs-1': 'capabilities: connection refused'
	}
	why := op_wait_why(seen, ['g'], did_of, unread, ww_nodes())
	assert why['cxs-2'] == 'g: applied 2402675 of 2518571', why.str()
	assert why['cxs-0'] == 'no answer: capabilities: read timed out', why.str()
	assert why['cxs-1'] == 'no answer: capabilities: connection refused', why.str()
	// the step reads them all not caught up: the line names the same pods
	st := store_operator_node_status(did_of, seen, ww_nodes(), ['g'])
	for p, s in st {
		assert !s.caught_up
		assert p in why, '${p} gates the step and the line does not name it'
	}
}

fn test_a_pod_whose_did_the_placement_does_not_name_is_named() {
	did_of := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:zGONE'
	}
	seen := {
		'cxs-0': ww_seen(100, 100)
		'cxs-1': ww_seen(100, 100)
		'cxs-2': ww_seen(100, 100)
	}
	why := op_wait_why(seen, ['g'], did_of, map[string]string{}, ww_nodes())
	assert why.len == 1, why.str()
	assert why['cxs-2'] == 'no placement node for did:key:zGONE', why.str()
	st := store_operator_node_status(did_of, seen, ww_nodes(), ['g'])
	assert !st['cxs-2'].caught_up && st['cxs-0'].caught_up && st['cxs-1'].caught_up
}

fn test_caught_up_pods_name_nothing() {
	did_of := {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z3'
	}
	seen := {
		'cxs-0': ww_seen(1000, 1000)
		'cxs-1': ww_seen(1000, 900)
		'cxs-2': ww_seen(1000, 1000)
	}
	assert op_wait_why(seen, ['g'], did_of, map[string]string{}, ww_nodes()).len == 0
}
