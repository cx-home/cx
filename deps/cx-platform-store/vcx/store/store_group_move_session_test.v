module store

import code { caps_set_all, is_err_value, render_canonical }
import sync
import time

// store_group_move_session_test.v — the mover sends every request of a move
// to a voter over one session it holds to that voter, one per voter and
// identity in the process, reused by every step and every move
// (distributed_store.md §5.4 Ownership move; cx-private#784 M2: a session per
// step left a connection, its two threads and its buffers at the target's
// leaseholder for every step until the mover exited — ~13 KB per pre-copied
// entry at 20,000, ~250-300 MB there).

fn mvs_store(did string, seed []u8) &MemStore {
	return &MemStore{
		remote: &RemoteBackend{
			scheme: 'cx-store+xsp'
			host:   '127.0.0.1'
			port:   1
			dir:    'm'
			xsp:    &XspClientSession{
				mu:       sync.new_mutex()
				host:     '127.0.0.1'
				port:     1
				tenant:   'm'
				endpoint: 'tcp://127.0.0.1:1'
				did:      did
				seed:     seed
			}
		}
	}
}

// one session per voter and identity: the same one on every ask, carrying the
// mover's identity and the voter's address; another voter or another
// identity has its own
fn test_a_mover_holds_one_session_per_voter_and_identity() {
	ms := mvs_store('did:key:mvs-one', [u8(1), 2, 3])
	a := grp_lease_peer(ms.remote, 'xsp://127.0.0.1:1')
	assert voidptr(grp_lease_peer(ms.remote, 'xsp://127.0.0.1:1')) == voidptr(a)
	assert voidptr(grp_lease_peer(mvs_store('did:key:mvs-one', [u8(1), 2, 3]).remote, 'xsp://127.0.0.1:1')) == voidptr(a),
		'the same identity from another handle shares the session'
	b := grp_lease_peer(ms.remote, 'xsp://127.0.0.1:9')
	assert voidptr(b) != voidptr(a)
	assert a.xsp.did == 'did:key:mvs-one' && a.xsp.seed == [u8(1), 2, 3] && a.xsp.tenant == 'm'
	assert a.dir == 'm' && a.scheme == 'cx-store+xsp'
	assert a.xsp.host == '127.0.0.1' && a.xsp.port == 1 && b.xsp.port == 9
	other := mvs_store('did:key:mvs-two', [u8(4)])
	c := grp_lease_peer(other.remote, 'xsp://127.0.0.1:1')
	assert voidptr(c) != voidptr(a) && c.xsp.did == 'did:key:mvs-two'
	seeded := mvs_store('did:key:mvs-one', [u8(9)])
	assert voidptr(grp_lease_peer(seeded.remote, 'xsp://127.0.0.1:1')) != voidptr(a),
		'another key under the same name is another identity'
	assert grp_lease_peer_count(ms.remote) == 2
}

// many steps, each sent through grp_send_lease to the same two voters (both
// unreachable here, so each send walks them in turn): the process holds two
// sessions for the mover's identity, whatever the number of steps
fn test_every_step_of_a_move_reuses_the_voters_sessions() {
	caps_set_all()
	ms := mvs_store('did:key:mvs-steps', [u8(7)])
	voters := ['xsp://127.0.0.1:1', 'xsp://127.0.0.1:9']
	for k in 0 .. 12 {
		r := grp_send_lease_within(ms, voters, 'group-ingest', '[group-ingest group="g2" tenant="t" stream="s${k}"]',
			120 * time.millisecond)
		assert is_err_value(r), render_canonical(r)
		assert render_canonical(r).contains('no leaseholder took the group-ingest')
	}
	assert grp_lease_peer_count(ms.remote) == 2, '${grp_lease_peer_count(ms.remote)} sessions for 12 steps to 2 voters'
	// the move's own sends are the same sessions
	assert voidptr(grp_lease_peer(ms.remote, voters[0])) == voidptr(grp_lease_peer(ms.remote, voters[0]))
	assert grp_lease_peer_count(ms.remote) == 2
	// and the 15 s budget of grp_send_lease stands
	assert grp_send_lease_budget == 15 * time.second
}
