module store

import os

// cx-private#2036 row O3, slice S7 piece 5: `cx store-serve --k8s-pod`, the
// chart's pod entry — its first-start state lives in the PVC (the identity
// seed, mode 0600, and the node id), so a restarted pod is the same node.

fn k8s_entry_env(dir string) map[string]string {
	return {
		'POD_NAME':          'cxs-0'
		'POD_NAMESPACE':     'db'
		'CX_STORE_CLUSTER':  'c1'
		'CX_STORE_GROUPS':   'g h'
		'CX_STORE_REPLICAS': '1'
		'CX_STORE_DATA_DIR': dir
	}
}

fn test_a_fresh_pod_zero_generates_its_identity_and_inits() {
	dir := os.join_path(os.vtmp_dir(), 'cx_k8s_entry_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	s := store_k8s_pod_entry(k8s_entry_env(dir))!
	assert s.init
	assert s.join_peer == ''
	assert s.config_path == '${dir}/serve.cx'
	seed := os.read_file('${dir}/identity.seed')!.trim_space()
	assert seed.len == 64
	assert os.getenv('CX_STORE_SEED') == seed
	assert (os.stat('${dir}/identity.seed')!.mode & 0o077) == 0, 'the seed is readable beyond its owner'
	assert os.read_file('${dir}/node.id')!.trim_space() == '1'
	conf := os.read_file(s.config_path)!
	assert conf.contains('[identity did="did:key:'), conf
	assert conf.contains('[group name="h" node=1'), conf
	// the config parses as a service config the daemon starts from
	// (the chart sets the join secret from its Secret)
	os.setenv('CX_STORE_JOIN_SECRET', 'k8s-entry-test-secret-0123456789', true)
	cfg := parse_service_config(conf)!
	assert cfg.xsp.groups.len == 3
	// a restart: the same seed, the same DID, the same node
	s2 := store_k8s_pod_entry(k8s_entry_env(dir))!
	assert s2.init
	assert os.read_file('${dir}/identity.seed')!.trim_space() == seed
	assert os.read_file(s2.config_path)! == conf
}

fn test_a_pod_name_without_an_ordinal_is_refused() {
	mut env := k8s_entry_env(os.vtmp_dir())
	env['POD_NAME'] = 'cxs'
	store_k8s_pod_entry(env) or {
		assert err.msg().contains('POD_NAME'), err.msg()
		return
	}
	assert false, 'a pod name with no ordinal planned'
}

fn test_a_joiner_mints_its_token_from_the_chart_secret() {
	secret := 'k8s-entry-test-secret-0123456789'
	now := i64(1_800_000_000)
	tok := store_k8s_join_token({
		'CX_STORE_JOIN_SECRET': secret
	}, 'c1', now)!
	store_join_token_check(secret.bytes(), 'c1', tok, now + 60)!
	// a token the pod was handed wins
	assert store_k8s_join_token({
		'CX_STORE_JOIN_SECRET': secret
		'CX_STORE_JOIN_TOKEN':  'cxjt1.given'
	}, 'c1', now)! == 'cxjt1.given'
	// no secret, no token: refused naming the Secret
	store_k8s_join_token(map[string]string{}, 'c1', now) or {
		assert err.msg().contains('CX_STORE_JOIN_SECRET'), err.msg()
		return
	}
	assert false, 'a joiner with no secret minted a token'
}
