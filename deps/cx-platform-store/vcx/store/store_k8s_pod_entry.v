module store

import code { did_key_from_seed, is_err_value }
import crypto.rand
import cx
import encoding.hex
import net.http
import os
import time

// store_k8s_pod_entry.v — `cx store-serve --k8s-pod`, the Helm
// chart's pod entry (cx-private#2036 row O3, slice S7 piece 5). It reads the
// pod's inputs, calls store_k8s_pod_plan, writes the config, and the daemon
// starts from it with --init or --join:
//   - the ordinal from POD_NAME (<release>-<ordinal>), the namespace from
//     POD_NAMESPACE; CX_STORE_CLUSTER, CX_STORE_GROUPS (space-separated data
//     groups, default g), CX_STORE_REPLICAS, CX_STORE_DATA_DIR (the PVC mount,
//     default /var/lib/cxstore)
//   - the identity seed: <data>/identity.seed, generated at first start
//     (mode 0600 while still empty), then exported as CX_STORE_SEED
//   - the node id: <data>/node.id, written once the plan names it
//   - the seed peer: pod 0 for a joiner; for pod 0 with a fresh volume, the
//     first other ordinal whose capabilities answer (none = a fresh cluster).
//     Its DID comes from its capabilities ([xsp [did]]), the ids the
//     placement has named and the peer's own id from the placement journal
//     read through it.

pub struct K8sPodStart {
pub:
	config_path string
	init        bool
	join_peer   string
	token_env   string
}

pub fn store_k8s_pod_entry(env map[string]string) !K8sPodStart {
	pod := env['POD_NAME'] or { '' }
	ord_s := pod.all_after_last('-')
	if !pod.contains('-') || ord_s == '' || !ord_s.bytes().all(it.is_digit()) {
		return error('E_K8S_POD: POD_NAME `${pod}` is not <release>-<ordinal> (the StatefulSet sets it from metadata.name)')
	}
	release := pod.all_before_last('-')
	ordinal := ord_s.int()
	ns := env['POD_NAMESPACE'] or { 'default' }
	dir := env['CX_STORE_DATA_DIR'] or { '/var/lib/cxstore' }
	replicas := (env['CX_STORE_REPLICAS'] or { '3' }).int()
	groups := (env['CX_STORE_GROUPS'] or { 'g' }).split(' ').filter(it != '')
	// cx-private#2036 S7 piece 7: the chart's TLS Secret, mounted; its CA is
	// the trust of every xsps:// dial this process makes (xcl_dial_opts)
	tls_dir := env['CX_STORE_TLS_DIR'] or { '' }
	if tls_dir != '' && os.getenv(xsp_tls_ca_env) == '' {
		os.setenv(xsp_tls_ca_env, '${tls_dir}/ca.crt', true)
	}
	os.mkdir_all(dir)!
	// the identity seed, generated once into the PVC
	seed_path := '${dir}/identity.seed'
	if !os.exists(seed_path) {
		seed := rand.bytes(32) or { return error('E_K8S_POD: secure random failed: ${err.msg()}') }
		tmp := seed_path + '.tmp'
		os.write_file(tmp, '')!
		os.chmod(tmp, 0o600)!
		os.write_file(tmp, seed.hex() + '\n')!
		os.mv(tmp, seed_path)!
	}
	seed_hex := os.read_file(seed_path)!.trim_space()
	seed := hex.decode(seed_hex) or { return error('E_K8S_POD: ${seed_path} is not hex') }
	os.setenv('CX_STORE_SEED', seed_hex, true)
	own_did := did_key_from_seed(seed)!
	stored_id := (os.read_file('${dir}/node.id') or { '0' }).trim_space().int()
	mut p := K8sPod{
		release:   release
		namespace: ns
		ordinal:   ordinal
		cluster:   env['CX_STORE_CLUSTER'] or { release }
		groups:    groups
		own_did:   own_did
		stored_id: stored_id
		data_dir:  dir
		tls_dir:   tls_dir
	}
	if !(ordinal == 0 && stored_id <= 1) || (ordinal == 0 && stored_id == 0 && replicas > 1) {
		// a joiner (or pod 0 with a fresh volume): find the seed peer
		cands := if ordinal == 0 { []int{len: replicas - 1, init: index + 1} } else { [
				0,
			] }
		tries := if ordinal == 0 && stored_id == 0 { 3 } else { 600 }
		mut found := false
		for _ in 0 .. tries {
			for c in cands {
				host := store_k8s_pod_host(release, ns, c)
				did := k8s_peer_did(host, p.hport, tls_dir) or { continue }
				taken, sid := k8s_placement_ids(host, p.xport, did, own_did, seed, tls_dir != '') or {
					continue
				}
				p = K8sPod{
					...p
					seed_did:  did
					seed_id:   sid
					join_from: c
					taken:     taken
				}
				found = true
				break
			}
			if found {
				break
			}
			time.sleep(1 * time.second)
		}
		if !found && ordinal > 0 {
			return error('E_K8S_POD: pod ${pod} found no running ${release}-0 to join through (its capabilities and placement did not answer in 10 min)')
		}
	}
	plan := store_k8s_pod_plan(p)!
	if '--init' !in plan.args {
		tok := store_k8s_join_token(env, p.cluster, time.now().unix())!
		os.setenv(p.token_env, tok, true)
	}
	conf := '${dir}/serve.cx'
	os.write_file(conf, plan.config)!
	os.write_file('${dir}/node.id', '${plan.node_id}\n')!
	jp := plan.args.index('--join')
	return K8sPodStart{
		config_path: conf
		init:        '--init' in plan.args
		join_peer:   if jp >= 0 { plan.args[jp + 1] } else { '' }
		token_env:   p.token_env
	}
}

// k8s_peer_did — the responder DID a peer advertises in its capabilities
fn k8s_peer_did(host string, port int, tls_dir string) !string {
	mut req := http.new_request(.get, k8s_capabilities_url(host, port, tls_dir != ''), '')
	if tls_dir != '' {
		// the peer's certificate, verified against the chart's CA
		req.validate = true
		req.verify = '${tls_dir}/ca.crt'
	}
	req.read_timeout = 3 * time.second
	req.write_timeout = 3 * time.second
	resp := req.do()!
	if resp.status_code != 200 {
		return error('capabilities: status ${resp.status_code}')
	}
	did := resp.body.all_after('[did "').all_before('"')
	if !did.starts_with('did:') {
		return error('capabilities: no [xsp [did]]')
	}
	return did
}

// k8s_placement_ids — every node id the placement names, and the peer's own
// id (its did), read through the peer's placement journal
fn k8s_placement_ids(host string, xport int, peer_did string, own_did string, seed []u8, tls bool) !([]int, int) {
	os.setenv(node_seed_env, hex.encode(seed), true)
	at := '${if tls { 'xsps' } else { 'xsp' }}://${host}:${xport}'
	opts := cx.mk_map([cx.mk_entry('group', cx.mk_string('placement')),
		cx.mk_entry('group-voters', cx.mk_string(at)), cx.mk_entry('xsp-did', cx.mk_string(own_did)),
		cx.mk_entry('xsp-seed-env', cx.mk_string(node_seed_env))])
	ph := journal_stdlib_builtin('journal-open', [
		store_str('${if tls { 'cx-store' } else { 'cx-store+xsp' }}://${host}:${xport}/m'),
		store_str('system'),
		opts,
	]) or { return error('the placement journal did not open') }
	if is_err_value(ph) {
		return error('the placement journal did not open')
	}
	mut place := &GrpPlacement{}
	grp_placement_fold_journal(mut place, ph)
	mut ids := []int{}
	mut sid := 0
	for _, n in place.nodes {
		ids << n.id.int()
		if n.did == peer_did {
			sid = n.id.int()
		}
	}
	if ids.len == 0 || sid == 0 {
		return error('the placement names no node yet')
	}
	ids.sort()
	return ids, sid
}

// store_k8s_join_token — the token a joining pod presents: the one it was
// handed (CX_STORE_JOIN_TOKEN), else one it mints from the chart's Secret
// (every pod carries CX_STORE_JOIN_SECRET), valid for an hour
pub fn store_k8s_join_token(env map[string]string, cluster string, now i64) !string {
	given := env['CX_STORE_JOIN_TOKEN'] or { '' }
	if given != '' {
		return given
	}
	secret := env['CX_STORE_JOIN_SECRET'] or { '' }
	if secret.len < 16 {
		return error("E_K8S_POD: a joining pod needs CX_STORE_JOIN_SECRET (the chart's <release>-join Secret, >= 16 bytes) or a CX_STORE_JOIN_TOKEN")
	}
	return store_join_token_mint(secret.bytes(), cluster, now + 3600)
}
