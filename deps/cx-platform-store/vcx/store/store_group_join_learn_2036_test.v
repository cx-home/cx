module store

import cx

// cx-private#2036 kind5k (store 6e8f452, box-p 07:2xZ 11-26): the scale-up's
// joiner cxs-3 (node 4) installed image 823541 at 06:58:15Z, and leaseholder
// node 3 (cxs-2, term 10 since 06:56:50Z, no election after) read 'learner 4
// holds 0 of 863602' for 30+ min (kind5i's DEFECT 3; kind5j passed under
// node 1). A joiner's [group]s name pod 0 and itself alone
// (store_k8s_pod_plan); g's configuration entries are compacted away, its
// image names voters by id, and cxs-3 held no placement log (its placement
// journal read empty, its group.log 115 bytes). So node 4 knew no address or
// DID for node 3, and every group-step node 3 sent it was refused at
// sx_group_step_locked ('taken only from a voter daemon of one of this
// daemon's groups'): no image after the first, no append, no answer.
//
// The join reads the leaseholder's group-status before each step, and it
// names every voter it knows by address ([voter id= url= did=]): the joiner's
// daemon learns them (grp_join_learn), so a leaseholder elected after the
// joiner's config was written is a voter it takes messages from.

fn jl_serve(did string) &GroupServe {
	return &GroupServe{
		wire: &GroupWire{}
		pver: &GrpPeerVersions{}
		node: 4
		did:  did
		cfgs: {
			'g': XspGroup{
				name:   'g'
				node:   4
				mount:  'm'
				voters: [
					XspGroupVoter{
						id:  1
						url: 'xsp://127.0.0.1:9'
						did: 'did:key:jl-node1'
					},
					XspGroupVoter{
						id:    4
						url:   'xsp://127.0.0.1:9'
						did:   did
						joins: true
					},
				]
			}
		}
	}
}

// the leaseholder's group-status as grp_status_at answers it (node 3 leads)
fn jl_status() cx.Element {
	doc := cx.parse('[group-status group="g" node="3" leader="3" leaseholder="true" term="10" commit="863602" applied="863602" voters="1 2 3" learners="4" [voter id="1" url="xsp://127.0.0.1:9" did="did:key:jl-node1"] [voter id="2" url="xsp://127.0.0.1:9" did="did:key:jl-node2"] [voter id="3" url="xsp://127.0.0.1:9" did="did:key:jl-node3"]]') or {
		panic(err)
	}
	return *doc.elements[0].element()
}

fn test_a_joiner_takes_no_group_step_from_a_leaseholder_its_config_does_not_name() {
	mut gs := jl_serve('did:key:jl-joiner-a')
	assert gs.voter_did('did:key:jl-node1')
	assert !gs.voter_did('did:key:jl-node3')
}

fn test_the_join_learns_the_voters_the_leaseholders_status_names() {
	mut gs := jl_serve('did:key:jl-joiner-b')
	grp_serve_register(mut gs)
	grp_join_learn('did:key:jl-joiner-b', 'g', jl_status())
	assert gs.voter_did('did:key:jl-node3'), 'node 4 refuses the group-step of leaseholder node 3'
	assert gs.voter_did('did:key:jl-node2')
	g := gs.group_cfg('g') or { panic('no g') }
	assert g.voters.filter(it.id == 3).len == 1
	assert g.voters.filter(it.id == 1).len == 1, 'a voter it knew is not added twice'
	assert 3 in gs.wire.links, 'no link to node 3: its answers would be dropped'
	grp_serve_unregister(gs.did)
}

fn test_a_join_of_another_daemon_learns_nothing_here() {
	mut gs := jl_serve('did:key:jl-joiner-c')
	grp_serve_register(mut gs)
	grp_join_learn('did:key:jl-someone-else', 'g', jl_status())
	assert !gs.voter_did('did:key:jl-node3')
	grp_join_learn('did:key:jl-joiner-c', 'nogroup', jl_status())
	assert !gs.voter_did('did:key:jl-node3')
	grp_serve_unregister(gs.did)
}
