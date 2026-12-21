module store

// cx-private#2036 kind5l (box-p, store c82b6ed, 11-26): node-loss ok=false
// again. From 08:37:17Z every operator round failed 'E_OPERATOR: cxs-1 is no
// node the placement records': the decommission's first effect (the store
// leave) found no node for the lost pod, so the round stopped before its
// k8s effects and the Pod's force-delete never ran (Terminating for good).
//   1. The leave's node: the one the pod's DID names; else the one member of
//      the placement that no other pod is (the lost node, by elimination);
//      never a guess between two.
//   2. The round's bookkeeping (note_round), driven round by round: a pod
//      silent this round keeps its node; a pod that loses its node is named
//      with its DIDs and the placement's members (the diagnostic kind5l
//      lacked).

fn ln_nodes() map[string]PlaceNode {
	return {
		'1': PlaceNode{
			id:    '1'
			did:   'did:key:z1'
			state: 'member'
		}
		'2': PlaceNode{
			id:    '2'
			did:   'did:key:z2'
			state: 'member'
		}
		'3': PlaceNode{
			id:    '3'
			did:   'did:key:z3'
			state: 'member'
		}
		'4': PlaceNode{
			id:    '4'
			did:   'did:key:z4'
			state: 'left'
		}
	}
}

fn test_the_leave_node_is_the_one_its_did_names() {
	node_of := {
		'cxs-0': '1'
		'cxs-1': '2'
		'cxs-2': '3'
	}
	assert op_leave_node('cxs-1', map[string]string{}, node_of, ln_nodes())! == '2'
}

fn test_a_lost_pod_with_no_node_leaves_the_one_member_no_other_pod_is() {
	// kind5l: cxs-1 had no node this round; nodes 1 and 3 are cxs-0's and
	// cxs-2's, node 4 left: the lost node is node 2
	node_of := {
		'cxs-0': '1'
		'cxs-2': '3'
	}
	assert op_leave_node('cxs-1', {
		'cxs-1': 'did:key:z9'
	}, node_of, ln_nodes())! == '2'
}

fn test_two_unclaimed_members_are_never_guessed_between() {
	node_of := {
		'cxs-0': '1'
	}
	op_leave_node('cxs-1', map[string]string{}, node_of, ln_nodes()) or {
		assert err.msg().contains('cxs-1 is no node the placement records')
		// the diagnostic names what the operator held
		assert err.msg().contains('did none')
		assert err.msg().contains('cxs-0=1')
		assert err.msg().contains('2:did:key:z2:member')
		return
	}
	assert false, 'two unclaimed members: no leave node'
}

fn test_note_round_round_by_round() {
	mut s := OpStoreXsp{}
	pods := ['cxs-0', 'cxs-1', 'cxs-2']
	// round 1: every pod answers
	s.note_round(pods, {
		'cxs-0': 'did:key:z1'
		'cxs-1': 'did:key:z2'
		'cxs-2': 'did:key:z3'
	}, ln_nodes())
	assert s.node_of['cxs-1'] == '2'
	// round 2: cxs-1's node is stopped: it answers nothing and keeps its node
	lost := s.note_round(pods, {
		'cxs-0': 'did:key:z1'
		'cxs-2': 'did:key:z3'
	}, ln_nodes())
	assert s.node_of['cxs-1'] == '2'
	assert lost.len == 0
	assert op_leave_node('cxs-1', s.did_of, s.node_of, s.nodes)! == '2'
	// round 3: a placement read that lacks node 2 loses it: named, and the
	// leave still finds node 2 by elimination when the placement has it back
	mut short := ln_nodes().clone()
	short.delete('2')
	gone := s.note_round(pods, {
		'cxs-0': 'did:key:z1'
		'cxs-2': 'did:key:z3'
	}, short)
	assert 'cxs-1' !in s.node_of
	assert gone.len == 1 && gone[0].contains('cxs-1 lost its node 2')
	assert gone[0].contains('did did:key:z2')
	assert op_leave_node('cxs-1', s.did_of, s.node_of, ln_nodes())! == '2'
}
