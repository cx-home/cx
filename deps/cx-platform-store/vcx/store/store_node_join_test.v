module store

import cx

// cx-private#2036 row O3, slice S7 pieces 1 and 2 (the pure parts): the node
// membership a self-joining cluster records in cx:placement, and the join
// token a `cx store serve --join <peer>` presents.
//   - `--init` writes [node op=init …] (entry 0), each `--join` a
//     [node op=join …], a certificate reload a [node op=rotate cert=<new>],
//     a decommission a [node op=leave]; GrpPlacement folds them into `nodes`.
//   - two folds of one history render the same bytes; a re-delivered entry
//     changes nothing (the D2 posture of every placement entry).
//   - a node that left keeps its record: its name is never reused.
//   - a join token names its cluster and its expiry and carries an HMAC over
//     both; a forged, expired or other-cluster token is refused naming why.

fn nj_hist() []cx.Node {
	return [
		grp_node_el('init', 'n1', 'did:key:z1', 'fp-a1'),
		grp_node_el('join', 'n2', 'did:key:z2', 'fp-b1'),
		grp_node_el('join', 'n3', 'did:key:z3', 'fp-c1'),
		grp_node_el('rotate', 'n1', '', 'fp-a2'),
		grp_node_el('leave', 'n2', '', ''),
		grp_node_el('join', 'n4', 'did:key:z4', 'fp-d1'),
	]
}

fn test_node_entries_fold_into_the_membership() {
	mut p := &GrpPlacement{}
	for i, ev in nj_hist() {
		p.fold(i64(i + 1), ev.element())
	}
	assert p.node_ids() == ['n1', 'n3', 'n4']
	n1 := p.node('n1') or { panic('n1 missing') }
	assert n1.cert == 'fp-a2' // the rotation recorded the new fingerprint
	assert n1.did == 'did:key:z1' // and kept the identity
	assert n1.state == 'member'
	n2 := p.node('n2') or { panic('n2 missing: a node that left keeps its record') }
	assert n2.state == 'left'
	assert n2.cert == 'fp-b1'
	assert p.text().contains('[node id="n1" did="did:key:z1" cert="fp-a2" state="member"]'), p.text()
	assert p.text().contains('[node id="n2" did="did:key:z2" cert="fp-b1" state="left"]'), p.text()
}

fn test_two_folds_render_the_same_bytes_and_a_redelivery_changes_nothing() {
	hist := nj_hist()
	mut a := &GrpPlacement{}
	mut b := &GrpPlacement{}
	for i, ev in hist {
		a.fold(i64(i + 1), ev.element())
		b.fold(i64(i + 1), ev.element())
		// a re-delivered earlier entry (a second reader from an older position)
		b.fold(1, hist[0].element())
	}
	assert a.text() == b.text()
	// a join of n2 delivered again after its leave does not bring it back
	b.fold(2, hist[1].element())
	n2 := b.node('n2') or { panic('n2 missing') }
	assert n2.state == 'left'
}

fn test_init_is_entry_zero_only() {
	mut p := &GrpPlacement{}
	p.fold(1, grp_node_el('init', 'n1', 'did:key:z1', 'fp-a1').element())
	// a second init on a cluster that has one is not a member change
	p.fold(2, grp_node_el('init', 'n9', 'did:key:z9', 'fp-z1').element())
	assert p.node_ids() == ['n1']
}

fn test_a_join_token_admits_its_cluster_until_it_expires() {
	secret := 'cluster-secret-0123456789abcdef'.bytes()
	tok := store_join_token_mint(secret, 'c1', 2000)
	store_join_token_check(secret, 'c1', tok, 1999) or { assert false, err.msg() }
	// expired
	if _ := store_join_token_check(secret, 'c1', tok, 2001) {
		assert false, 'an expired token was admitted'
	} else {
		assert err.msg().contains('expired'), err.msg()
	}
	// another cluster
	if _ := store_join_token_check(secret, 'c2', tok, 1999) {
		assert false, 'a token for c1 was admitted by c2'
	} else {
		assert err.msg().contains('cluster'), err.msg()
	}
	// a forged mac (the expiry edited)
	forged := tok.replace('.2000.', '.9000.')
	assert forged != tok
	if _ := store_join_token_check(secret, 'c1', forged, 1999) {
		assert false, 'a forged token was admitted'
	} else {
		assert err.msg().contains('signature'), err.msg()
	}
	// another secret
	if _ := store_join_token_check('other-secret'.bytes(), 'c1', tok, 1999) {
		assert false, 'a token under another secret was admitted'
	} else {
		assert err.msg().contains('signature'), err.msg()
	}
	// not a token at all
	if _ := store_join_token_check(secret, 'c1', 'nonsense', 1999) {
		assert false, 'garbage was admitted'
	} else {
		assert err.msg().contains('malformed'), err.msg()
	}
}

// the daemon's admission of a voter change (sx_group_change_locked): with a
// cluster join secret, a principal that is no voter needs a valid token; a
// voter (the daemons' own changes, the rebalancer run by a voter) needs none;
// a daemon with no secret keeps the posture it had and refuses a token it
// cannot check
fn test_a_group_change_is_admitted_by_its_join_token() {
	secret := 'cluster-secret-0123456789abcdef'.bytes()
	cfg := XspConfig{
		cluster_name: 'c1'
		join_secret:  secret
	}
	tok := store_join_token_mint(secret, 'c1', 2000)
	assert grp_join_refusal(cfg, tok, false, 1999) == none
	assert grp_join_refusal(cfg, '', true, 1999) == none
	w1 := grp_join_refusal(cfg, '', false, 1999) or { '' }
	assert w1.contains('join token'), w1
	w2 := grp_join_refusal(cfg, tok, false, 2001) or { '' }
	assert w2.contains('expired'), w2
	w3 := grp_join_refusal(cfg, store_join_token_mint('x'.repeat(32).bytes(), 'c1', 2000), false, 1999) or {
		''
	}
	assert w3.contains('signature'), w3
	open := XspConfig{}
	assert grp_join_refusal(open, '', false, 1999) == none
	w4 := grp_join_refusal(open, tok, false, 1999) or { '' }
	assert w4.contains('no join secret'), w4
}

// the journal's read path (grp_placement_fold_journal) passes [node] entries
// to the fold: an entry as the journal returns it, the event nested in it
// (proc-self-join's first run: the fold never saw a [node] entry, so a join's
// compare-and-set read a stale position)
fn test_a_node_entry_is_a_placement_event() {
	ev := grp_placement_event(cx.mk_element(cx.Element{
		name:  'entry'
		items: [
			cx.mk_element(cx.Element{
				name:  'event'
				items: [grp_node_el('join', '2', 'did:key:z2', 'fp-b1')]
			}),
		]
	})) or { panic('a [node] entry is not a placement event') }
	assert ev.name == 'node' && ev.attr('id') == '2'
}

// cx-private#2036 row O3 (certificate rotation), S7 piece 7: a node records
// its own [node op=init] / [node op=rotate] through its own daemon. Over TLS
// its listener's certificate names the pod (cxs-0.cxs-hl…), never 0.0.0.0, so
// the note dials the node's own xsps:// voter url; a cleartext node keeps
// xsp://<addr> (the dial as before)
fn test_a_node_notes_itself_at_its_own_voter_url_over_tls() {
	own := 'xsps://cxs-0.cxs-hl.db.svc.cluster.local:7443'
	tls_pg := XspGroup{
		name:   'placement'
		node:   1
		voters: [XspGroupVoter{
			id:  1
			url: own
			did: 'did:key:z1'
		}, XspGroupVoter{
			id:  2
			url: 'xsps://cxs-1.cxs-hl.db.svc.cluster.local:7443'
			did: 'did:key:z2'
		}]
	}
	cfg := XspConfig{
		addr: '127.0.0.1:7443'
	}
	assert node_self_url(cfg, tls_pg) == own
	clear_pg := XspGroup{
		name:   'placement'
		node:   1
		voters: [XspGroupVoter{
			id:  1
			url: 'xsp://cxs-0.cxs-hl.db.svc.cluster.local:7443'
			did: 'did:key:z1'
		}]
	}
	assert node_self_url(cfg, clear_pg) == 'xsp://127.0.0.1:7443'
	assert node_self_url(cfg, XspGroup{ name: 'placement', node: 3 }) == 'xsp://127.0.0.1:7443'
}
