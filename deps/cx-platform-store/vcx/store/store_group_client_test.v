module store

import code { mk_err, render_canonical }
import sync
import time
import cx

// distributed_store.md §5.2 Writing: a refusal names the leaseholder by its
// URL and its DID. The URL is the one the voters know it by, which need not
// be the one a client reached it at; a client that already holds a session
// to that DID, dialed at any URL (the journal's own, a voter's, or one an
// earlier refusal named), retries on that session instead of dialing the
// URL again. A DID no held session has proved is followed by its URL.
fn test_a_refusal_naming_a_voter_reuses_the_session_held_to_its_did() {
	base := &RemoteBackend{
		host: '127.0.0.1'
		port: 7001
		xsp:  &XspClientSession{
			host:     '127.0.0.1'
			port:     7001
			endpoint: 'tcp://127.0.0.1:7001'
			peer_did: 'did:key:zOne'
		}
	}
	mut j := &Journal{
		group_voters: ['xsp://127.0.0.1:7001', 'xsp://127.0.0.1:7002', 'xsp://127.0.0.1:7003']
	}
	// voter 2 reached at the URL an earlier refusal named (its peers' address
	// for it), not at the client's own list entry for it
	hinted := &RemoteBackend{
		host: '127.0.0.1'
		port: 9102
		xsp:  &XspClientSession{
			host:     '127.0.0.1'
			port:     9102
			endpoint: 'tcp://127.0.0.1:9102'
			peer_did: 'did:key:zTwo'
		}
	}
	j.group_peers['xsp://127.0.0.1:9102'] = hinted
	g := XspGroup{
		name:   'g'
		voters: [
			XspGroupVoter{
				id:  1
				url: 'xsp://127.0.0.1:9301'
				did: 'did:key:zOne'
			},
			XspGroupVoter{
				id:  2
				url: 'xsp://127.0.0.1:9302'
				did: 'did:key:zTwo'
			},
			XspGroupVoter{
				id:  3
				url: 'xsp://127.0.0.1:9303'
				did: 'did:key:zThree'
			},
		]
	}
	to2 := render_canonical(grp_not_leaseholder(g, 2))
	assert to2.contains('leader=xsp://127.0.0.1:9302') && to2.contains('leader-did=did:key:zTwo')
	got2 := jrn_group_by_did(mut j, base, to2) or {
		panic('a refusal naming voter 2 found no session, though one to its DID is held')
	}
	assert voidptr(got2) == voidptr(hinted), 'voter 2: the held session, not a new one'
	got1 := jrn_group_by_did(mut j, base, render_canonical(grp_not_leaseholder(g, 1))) or {
		panic('a refusal naming voter 1 found no session, though the journal holds one')
	}
	assert voidptr(got1) == voidptr(base), "voter 1: the journal's own session"
	// voter 3: no session has proved its DID, so the caller dials the URL
	if _ := jrn_group_by_did(mut j, base, render_canonical(grp_not_leaseholder(g, 3))) {
		assert false, 'voter 3 matched a session that never proved its DID'
	}
	n := j.group_peers.len
	jrn_group_by_did(mut j, base, render_canonical(grp_not_leaseholder(g, 2))) or { panic('') }
	assert j.group_peers.len == n, 'a lookup dials or records no session'
}

// distributed_store.md §5.3 What the coordinator owes: an owed resolution
// that no request carried is sent on its own through a session of its own
// to the same voter, as the same identity. A session runs one exchange at a
// time; sent on the caller's session, the resolution held the next
// transaction's intents until its answer came back.
fn test_an_owed_resolution_sent_on_its_own_goes_through_a_session_of_its_own() {
	base := &RemoteBackend{
		host: '127.0.0.1'
		port: 7011
		dir:  'm'
		xsp:  &XspClientSession{
			mu:       sync.new_mutex()
			host:     '127.0.0.1'
			port:     7011
			endpoint: 'tcp://127.0.0.1:7011'
			tenant:   't'
			did:      'did:key:zMe'
		}
	}
	own := jrn_group_own(base)
	assert voidptr(own) != voidptr(base) && voidptr(own.xsp) != voidptr(base.xsp), 'a session of its own'
	assert voidptr(own.xsp.mu) != voidptr(base.xsp.mu), 'its exchanges wait for no exchange on the caller\'s session'
	assert own.xsp.endpoint == base.xsp.endpoint && own.dir == base.dir, 'to the same voter and mount'
	assert own.xsp.tenant == base.xsp.tenant && own.xsp.did == base.xsp.did, 'as the same identity'
	assert voidptr(jrn_group_own(base)) == voidptr(own), 'held: one per session it stands beside'
	other := jrn_group_peer(base, 'xsp://127.0.0.1:7012')
	assert jrn_group_own(other).xsp.endpoint == 'tcp://127.0.0.1:7012', 'each voter its own'
}

// distributed_store.md §5.3 What the coordinator owes: a resolution is
// carried from the moment a request carrying it is sent until that request
// is answered; while a request carries it, it is not also sent on its own
// (each copy is an entry in the group's log and a flush on every voter). A
// carrying request that is refused leaves it owed, and it is sent on its own.
fn test_an_owed_resolution_a_request_carries_is_not_also_sent_on_its_own() {
	mut j := &Journal{}
	deadline := time.now().add(5 * time.second)
	// carried, its carrier answered while the owed delay ran out: landed, and
	// nothing is sent on its own
	o := &JrnOwed{
		text: '[owed txn=C status=committed ts="1.0"]'
	}
	j.owed << o
	owed, carried := jrn_owed_carry(mut j)
	assert owed.contains('txn=C') && carried.len == 1, owed
	mut m := unsafe { o }
	assert m.carried(), 'carried once a request carrying it is sent'
	t := spawn jrn_owed_alone(o, deadline)
	time.sleep(3 * jrn_owed_delay)
	assert !m.is_done() && m.carried(), 'still in flight past the owed delay (not vacuous)'
	jrn_owed_settle(carried, cx.mk_element(cx.Element{ name: 'entry' }))
	assert !t.wait(), 'the carrier landed it: it is not sent on its own as well'
	_, landed := m.state()
	assert landed && !m.carried()
	// a refused carrier leaves it owed: it is sent on its own
	o2 := &JrnOwed{
		text: '[owed txn=D status=committed ts="2.0"]'
	}
	j.owed << o2
	owed2, carried2 := jrn_owed_carry(mut j)
	assert owed2.contains('txn=D') && !owed2.contains('txn=C'), 'a landed resolution is carried no more: ${owed2}'
	mut m2 := unsafe { o2 }
	t2 := spawn jrn_owed_alone(o2, deadline)
	time.sleep(3 * jrn_owed_delay)
	assert m2.carried()
	jrn_owed_settle(carried2, mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: refused'))
	assert t2.wait(), 'its carrier refused: sent on its own'
	assert !m2.is_done() && !m2.carried(), 'still owed, carried by nothing'
	// carried by nothing: sent on its own
	assert jrn_owed_alone(o2, deadline)
	// carried twice (a request, then the next while the first is in flight):
	// carried until both are answered
	j.owed = [o2]
	_, c3 := jrn_owed_carry(mut j)
	_, c4 := jrn_owed_carry(mut j)
	assert c3.len == 1 && c4.len == 1
	jrn_owed_release(c3)
	assert m2.carried(), 'the second carrier is still in flight'
	jrn_owed_release(c4)
	assert !m2.carried()
}
