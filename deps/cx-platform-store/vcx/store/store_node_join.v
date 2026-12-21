module store

import crypto.hmac
import crypto.sha256
import cx

// store_node_join.v — cluster membership in the placement journal and the
// join token (cx-private#2036 row O3, slice S7 pieces 1 and 2; the design
// §4.10). `cx store serve --init` writes [node op=init …] as cx:placement's
// entry 0; each `--join <peer>` presents a join token, runs a learner add and
// a promotion through `group-change`, and writes [node op=join …]; a
// certificate reload writes [node op=rotate cert=<new fingerprint>]; a
// decommission writes [node op=leave]. GrpPlacement folds them into `nodes`.

// PlaceNode — one node's record in the folded placement
pub struct PlaceNode {
pub:
	id    string
	did   string
	cert  string // the fingerprint of the certificate it serves
	state string // member | left
}

// grp_node_el — a [node op= id= did= cert=] entry of the placement journal;
// an empty did or cert is left out (a rotate names only the new cert)
pub fn grp_node_el(op string, id string, did string, cert string) cx.Node {
	mut a := {
		'op': op
		'id': id
	}
	if did != '' {
		a['did'] = did
	}
	if cert != '' {
		a['cert'] = cert
	}
	return grp_el('node', a)
}

// fold_node — the caller (fold) holds p.mu
fn (mut p GrpPlacement) fold_node(ev cx.Element) {
	id := ev.attr('id')
	if id == '' {
		return
	}
	match ev.attr('op') {
		'init' {
			// entry 0 only: an init on a cluster that has members changes nothing
			if p.nodes.len == 0 {
				p.nodes[id] = PlaceNode{
					id:    id
					did:   ev.attr('did')
					cert:  ev.attr('cert')
					state: 'member'
				}
			}
		}
		'join' {
			// a name is never reused: a join of a known id (a member, or one
			// that left) changes nothing
			if id !in p.nodes {
				p.nodes[id] = PlaceNode{
					id:    id
					did:   ev.attr('did')
					cert:  ev.attr('cert')
					state: 'member'
				}
			}
		}
		'rotate' {
			n := p.nodes[id] or { return }
			if n.state == 'member' && ev.attr('cert') != '' {
				p.nodes[id] = PlaceNode{
					...n
					cert: ev.attr('cert')
				}
			}
		}
		'leave' {
			n := p.nodes[id] or { return }
			p.nodes[id] = PlaceNode{
				...n
				state: 'left'
			}
		}
		else {}
	}
}

fn grp_node_id_cmp(a &string, b &string) int {
	pa, oa := op_name_split(*a)
	pb, ob := op_name_split(*b)
	if pa != pb {
		return if pa < pb { -1 } else { 1 }
	}
	if oa != ob {
		return if oa < ob { -1 } else { 1 }
	}
	return 0
}

// nodes_text — the caller (text) holds p.mu; every node, members and the
// ones that left, in ordinal order
fn (p &GrpPlacement) nodes_text() string {
	mut ids := p.nodes.keys()
	ids.sort_with_compare(grp_node_id_cmp)
	mut t := ''
	for id in ids {
		n := p.nodes[id] or { continue }
		t += ' [node id="${n.id}" did="${n.did}" cert="${n.cert}" state="${n.state}"]'
	}
	return t
}

// node_ids — the members' ids, in ordinal order
pub fn (mut p GrpPlacement) node_ids() []string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut ids := []string{}
	for id, n in p.nodes {
		if n.state == 'member' {
			ids << id
		}
	}
	ids.sort_with_compare(grp_node_id_cmp)
	return ids
}

// node — one node's record, a member or one that left
pub fn (mut p GrpPlacement) node(id string) ?PlaceNode {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	if id in p.nodes {
		return p.nodes[id]
	}
	return none
}

// ── join tokens ──
// `cxjt1.<cluster>.<expiry unix s>.<hex HMAC-SHA256(secret, 'cxjt1.<cluster>.<expiry>')>`.
// The cluster's secret is the operator's (a Kubernetes Secret, or a file the
// first node's `--init` writes); a token admits a node to that cluster until
// it expires.

const join_token_prefix = 'cxjt1.'

fn join_token_mac(secret []u8, body string) string {
	return hmac.new(secret, body.bytes(), sha256.sum, sha256.block_size).hex()
}

// store_join_token_mint — a token for `cluster` valid until `expires` (unix seconds)
pub fn store_join_token_mint(secret []u8, cluster string, expires i64) string {
	body := '${join_token_prefix}${cluster}.${expires}'
	return '${body}.${join_token_mac(secret, body)}'
}

// store_join_token_check — refuses a token that is malformed, signed under
// another secret or edited, for another cluster, or expired at `now`
pub fn store_join_token_check(secret []u8, cluster string, token string, now i64) ! {
	if !token.starts_with(join_token_prefix) {
		return error('join token: malformed (no ${join_token_prefix} prefix)')
	}
	mac_at := token.last_index('.') or { -1 }
	if mac_at <= join_token_prefix.len {
		return error('join token: malformed')
	}
	body := token[..mac_at]
	mac := token[mac_at + 1..]
	exp_at := body.last_index('.') or { -1 }
	if exp_at < join_token_prefix.len {
		return error('join token: malformed')
	}
	tcluster := body[join_token_prefix.len..exp_at]
	exp_s := body[exp_at + 1..]
	if tcluster == '' || exp_s == '' || !exp_s.bytes().all(it.is_digit()) || mac.len != 64 {
		return error('join token: malformed')
	}
	if !hmac.equal(mac.bytes(), join_token_mac(secret, body).bytes()) {
		return error('join token: bad signature (another secret, or the token was edited)')
	}
	if tcluster != cluster {
		return error('join token: for cluster `${tcluster}`, not `${cluster}`')
	}
	if now > exp_s.i64() {
		return error('join token: expired at ${exp_s} (now ${now})')
	}
}

// grp_join_refusal — why a voter change is not admitted (none: admitted).
// With the cluster's join secret configured, a principal that is no voter
// of this daemon's groups needs a valid join token; a voter needs none.
// Without one the daemon keeps its posture (the grants decide) and refuses a
// token it cannot check.
fn grp_join_refusal(cfg XspConfig, token string, is_voter bool, now i64) ?string {
	if cfg.join_secret.len == 0 {
		if token != '' {
			return 'a join token was presented, but this daemon has no join secret ([xsp [cluster name= join-secret-env=]])'
		}
		return none
	}
	if token == '' {
		if is_voter {
			return none
		}
		return 'cluster `${cfg.cluster_name}` admits a principal that is no voter only with a join token (token=)'
	}
	store_join_token_check(cfg.join_secret, cfg.cluster_name, token, now) or { return err.msg() }
	return none
}

// node_count — how many nodes the placement records (members and the ones that left)
pub fn (mut p GrpPlacement) node_count() int {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.nodes.len
}
