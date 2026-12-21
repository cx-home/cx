module store

import code { is_err_value, render_canonical }
import crypto.sha256
import cx
import encoding.hex
import os
import sync
import time

// store_node_serve.v — `cx store-serve --init` / `--join <xsp url>`
// (cx-private#2036 row O3, slice S7 piece 1; the design §4.10). A node of a
// self-joining cluster (the Helm chart's StatefulSet: pod 0 runs --init, the
// others --join pod 0) needs no other node's config changed:
//   --init   records [node op=init] as the placement journal's first node
//            entry (once: an init on a cluster that has nodes records nothing)
//   --join   for every group whose [voter] for this node says joins=true, a
//            learner add at the group's leaseholder (reached through the
//            peer), then, once it has caught up, its promotion to a voter —
//            both through `group-change`, carrying the join token the
//            cluster admits it with (grp_join_refusal); then
//            [node op=join id= did= cert=] in the placement journal.
// Run again (a restarted pod), every step that is done already is skipped.

// NodeJoin — what `cx store-serve` was asked to do at start
pub struct NodeJoin {
pub:
	init  bool
	peer  string // --join: the xsp:// (or xsps://) url of a running member
	token string // the join token (from --join-token-env)
	cert  string // the fingerprint of the certificate this node serves ('' without TLS)
}

const node_seed_env = 'CX_STORE_NODE_SEED'

// store_node_join_run — the daemon's start-up thread: runs `nj`, says how it went
fn store_node_join_run(cfg XspConfig, nj NodeJoin) {
	store_node_join_until(fn [cfg, nj] () ! {
		store_node_join(cfg, nj)!
	}, 5 * time.second, 0) or {
		eprintln('cx store-serve: ${if nj.init { 'init' } else { 'join' }} failed: ${err.msg()}')
		return
	}
	if nj.init {
		eprintln('cx store-serve: cluster initialised by node ${grp_node_id(cfg)}')
	} else {
		eprintln('cx store-serve: node ${grp_node_id(cfg)} joined through ${nj.peer}')
	}
}

// store_node_join_until runs `join` again, `pause` apart, while it is refused
// because a learner of this node is still catching up (cx-private#2036
// kind5i: a joiner gave up 61 s in, 'not-caught-up: learner 4 holds 0 of
// 697938', and its [node] never reached the placement, so the operator
// waited on the pod for good). A group still holding a membership change
// refuses for now too (cx-private#2036 ks 1127T2327 scale-up: the promotion
// met 'a membership change is in progress' for grp_change_until's 60 s across
// a leaseholder change, the join ended, and node 4 stayed a learner with no
// [node] in the placement for the 6,600 s cap). The join is idempotent: a
// group where this node votes is skipped, a learner is not added twice. Any
// other refusal ends it; `tries` > 0 bounds the runs.
fn store_node_join_until(join fn () !, pause time.Duration, tries int) ! {
	mut runs := 0
	for {
		join() or {
			runs++
			m := err.msg()
			if (m.contains('not-caught-up') || m.contains('a membership change is in progress'))
				&& (tries <= 0 || runs < tries) {
				eprintln('cx store-serve: join: ${err.msg()}; again in ${pause}')
				time.sleep(pause)
				continue
			}
			return err
		}
		return
	}
}

fn grp_node_id(cfg XspConfig) string {
	return if cfg.groups.len > 0 { '${cfg.groups[0].node}' } else { '?' }
}

// store_node_join runs --init or --join
pub fn store_node_join(cfg XspConfig, nj NodeJoin) ! {
	if cfg.groups.len == 0 {
		return error('--init / --join need [xsp [group …]] in the config')
	}
	os.setenv(node_seed_env, hex.encode(cfg.identity_seed), true)
	if nj.init {
		pg := cfg.groups.filter(it.name == 'placement')
		if pg.len == 0 {
			return error('--init needs a [xsp [group name="placement" …]] to record the cluster in')
		}
		return store_node_note(cfg, pg[0], node_self_url(cfg, pg[0]), 'init', nj.cert)
	}
	if !nj.peer.starts_with('xsp://') && !nj.peer.starts_with('xsps://') {
		return error('--join needs xsp://host:port (or xsps://) of a running member, got `${nj.peer}`')
	}
	tok := if nj.token != '' { ' token="${nj.token}"' } else { '' }
	for g in cfg.groups {
		mes := g.voters.filter(it.id == g.node)
		if mes.len == 0 || !mes[0].joins {
			continue
		}
		me := mes[0]
		vt := '[voter id=${me.id} url="${me.url}" did="${me.did}"${if me.zone != ''
			|| me.region != '' {
			' zone="${me.zone}" region="${me.region}"'
		} else {
			''
		}}]'
		ms := store_node_peer(cfg, nj.peer, g.mount)
		urls := [nj.peer]
		mut st := grp_status_wait(ms, urls, g.name)!
		// the voters the leaseholder knows by address: a leaseholder elected
		// after this config was written is then one this daemon takes
		// messages from (cx-private#2036 kind5k)
		grp_join_learn(cfg.identity_did, g.name, st)
		if g.node in grp_ids(st.attr('voters')) {
			continue
		}
		if g.node !in grp_ids(st.attr('learners')) {
			grp_change_until(ms, urls,
				'[group-change group="${g.name}" learner="${g.node}"${tok} ${vt}]') or {
				return error('group ${g.name}: the learner add refused: ${err.msg()}')
			}
		}
		st = grp_status_wait(ms, urls, g.name)!
		grp_join_learn(cfg.identity_did, g.name, st)
		mut vs := grp_ids(st.attr('voters'))
		if g.node !in vs {
			vs << g.node
			grp_change_until(ms, urls,
				'[group-change group="${g.name}" voters="${grp_ids_text(vs)}"${tok} ${vt}]') or {
				return error('group ${g.name}: the promotion refused: ${err.msg()}')
			}
		}
	}
	pg := cfg.groups.filter(it.name == 'placement')
	if pg.len > 0 {
		store_node_note(cfg, pg[0], nj.peer, 'join', nj.cert)!
	}
}

// store_node_peer — a client handle to the daemon at `url` under this
// daemon's own identity
fn store_node_peer(cfg XspConfig, url string, mount string) &MemStore {
	a := url.replace('xsps://', '').replace('xsp://', '')
	host := a.all_before_last(':')
	port := a.all_after_last(':').int()
	tls := url.starts_with('xsps://')
	return &MemStore{
		is_open: true
		op_lock: sync.new_mutex()
		remote:  &RemoteBackend{
			scheme: 'cx-store+xsp'
			host:   host
			port:   port
			dir:    mount
			xsp:    &XspClientSession{
				mu:       sync.new_mutex()
				tls:      tls
				host:     host
				port:     port
				tenant:   mount
				endpoint: '${if tls { 'tls' } else { 'tcp' }}://${host}:${port}'
				did:      cfg.identity_did
				seed:     cfg.identity_seed
			}
		}
	}
}

// grp_status_wait — the group's status at its leaseholder, waiting up to a
// minute for one (a peer still starting, an election)
fn grp_status_wait(ms &MemStore, urls []string, group string) !cx.Element {
	deadline := time.now().add(60 * time.second)
	for {
		st := grp_status_at(ms, urls, group) or {
			if time.now() < deadline {
				time.sleep(200 * time.millisecond)
				continue
			}
			return err
		}
		if st.attr('leaseholder') == 'true' || time.now() >= deadline {
			return st
		}
		time.sleep(200 * time.millisecond)
	}
	return error('unreachable')
}

// store_node_note records this node's [node op=…] in the placement journal,
// reached at `at` (once: a node already recorded is not recorded again)
fn store_node_note(cfg XspConfig, pg XspGroup, at string, op string, cert string) ! {
	opts := cx.mk_map([cx.mk_entry('group', cx.mk_string(pg.name)),
		cx.mk_entry('group-voters', cx.mk_string(at)),
		cx.mk_entry('xsp-did',
			cx.mk_string(cfg.identity_did)),
		cx.mk_entry('xsp-seed-env', cx.mk_string(node_seed_env))])
	deadline := time.now().add(60 * time.second)
	mut why := ''
	for time.now() < deadline {
		ph := journal_stdlib_builtin('journal-open', [
			store_str(op_journal_url(at, pg.mount)),
			store_str(pg.tenant),
			opts,
		]) or {
			why = 'cannot open the placement journal'
			time.sleep(200 * time.millisecond)
			continue
		}
		if is_err_value(ph) {
			why = render_canonical(ph)
			time.sleep(200 * time.millisecond)
			continue
		}
		mut place := &GrpPlacement{}
		grp_placement_fold_journal(mut place, ph)
		id := '${pg.node}'
		match op {
			'init' {
				if place.node_count() > 0 {
					return
				}
			}
			'rotate' {
				// a node the placement does not record (no --init / --join)
				// has nothing to rotate; the same fingerprint twice is one entry
				n := place.node(id) or { return }
				if n.cert == cert {
					return
				}
			}
			else {
				if _ := place.node(id) {
					return
				}
			}
		}

		mes := pg.voters.filter(it.id == pg.node)
		did := if mes.len > 0 { mes[0].did } else { cfg.identity_did }
		grp_place_note(ph, mut place, grp_node_el(op, id, did, cert)) or {
			why = err.msg()
			time.sleep(200 * time.millisecond)
			continue
		}
		return
	}
	return error('the placement journal took no [node op=${op}] in 60 s: ${why}')
}

// node_self_url — where a node dials its own daemon to note itself: its own
// voter url when that is xsps:// (the listener's certificate names the pod,
// never the bind address), else xsp://<addr> (cx-private#2036 S7 piece 7)
fn node_self_url(cfg XspConfig, pg XspGroup) string {
	own := pg.voters.filter(it.id == pg.node)
	if own.len > 0 && own[0].url.starts_with('xsps://') {
		return own[0].url
	}
	return 'xsp://${cfg.addr}'
}

// store_node_rotate_note — slice S7 piece 2: a certificate reload that
// applied records [node op=rotate cert=<new fingerprint>] (a daemon with no
// placement group records nothing)
fn store_node_rotate_note(cfg XspConfig, cert string) {
	pg := cfg.groups.filter(it.name == 'placement')
	if pg.len == 0 || cert == '' {
		return
	}
	os.setenv(node_seed_env, hex.encode(cfg.identity_seed), true)
	store_node_note(cfg, pg[0], node_self_url(cfg, pg[0]), 'rotate', cert) or {
		eprintln('cx store-serve: the certificate rotation was not recorded: ${err.msg()}')
		return
	}
	eprintln('cx store-serve: certificate rotation recorded (${cert})')
}

// store_cert_fingerprint — the fingerprint a [node] entry records: the
// first 16 hex digits of the SHA-256 of the certificate's PEM
fn store_cert_fingerprint(pem string) string {
	return if pem == '' { '' } else { sha256.hexhash(pem)[..16] }
}
