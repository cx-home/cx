module store

// cx-private#2036 row O3, slice S7 piece 5 (the pure part): what a pod of the
// Helm chart's self-joining StatefulSet runs. Pod 0 of a fresh cluster runs
// --init; every other pod runs --join through pod 0 with the chart's join
// token. A node's id lives in its PVC: a restarted pod keeps it, a recreated
// ordinal (fresh PVC) takes the next id the placement has never named.

fn k8s_pod_base() K8sPod {
	return K8sPod{
		release:   'cxs'
		namespace: 'db'
		cluster:   'c1'
		groups:    ['g']
		own_did:   'did:key:zOwn'
	}
}

fn test_pod_zero_of_a_fresh_cluster_inits() {
	p := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal: 0
	})!
	assert p.node_id == 1
	assert p.args == ['store-serve', '--config', '/var/lib/cxstore/serve.cx', '--allow-net', '--init']
	host := 'cxs-0.cxs-hl.db.svc.cluster.local'
	assert p.config.contains('[bind addr="0.0.0.0:8443"]')
	assert p.config.contains('[store name="m" url="file:///var/lib/cxstore/store"]')
	assert p.config.contains('[xsp enabled=true addr="0.0.0.0:7443"')
	assert p.config.contains('[identity did="did:key:zOwn" seed-env="CX_STORE_SEED"]')
	assert p.config.contains('[cluster name="c1" join-secret-env="CX_STORE_JOIN_SECRET"]')
	v1 := '[voter id=1 url="xsp://${host}:7443" did="did:key:zOwn"]'
	assert p.config.contains('[group name="placement" node=1 mount="m" tenant="system" dir="/var/lib/cxstore/group" ${v1}]'), p.config
	assert p.config.contains('[group name="g" node=1 mount="m" tenant="t" dir="/var/lib/cxstore/group" ${v1}]'), p.config
	assert !p.config.contains('joins=true')
}

fn test_a_joiner_names_pod_zero_and_itself() {
	p := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:  2
		seed_did: 'did:key:zZero'
		taken:    [1, 2]
	})!
	assert p.node_id == 3
	host0 := 'cxs-0.cxs-hl.db.svc.cluster.local'
	host2 := 'cxs-2.cxs-hl.db.svc.cluster.local'
	assert p.args == ['store-serve', '--config', '/var/lib/cxstore/serve.cx', '--allow-net', '--join',
		'xsp://${host0}:7443', '--join-token-env', 'CX_STORE_JOIN_TOKEN']
	vs := '[voter id=1 url="xsp://${host0}:7443" did="did:key:zZero"] [voter id=3 url="xsp://${host2}:7443" did="did:key:zOwn" joins=true]'
	assert p.config.contains('[group name="placement" node=3 mount="m" tenant="system" dir="/var/lib/cxstore/group" ${vs}]'), p.config
	assert p.config.contains('[group name="g" node=3 mount="m" tenant="t" dir="/var/lib/cxstore/group" ${vs}]'), p.config
}

fn test_a_restarted_pod_keeps_its_id() {
	// pod 1 joined as node 2; it restarts with its PVC: still node 2, still
	// --join (each join step is skipped when done)
	p := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:   1
		seed_did:  'did:key:zZero'
		stored_id: 2
		taken:     [1, 2, 3]
	})!
	assert p.node_id == 2
	assert '--join' in p.args
	// pod 0 restarted: node 1 again, --init again (a no-op once entry 0 is there)
	z := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:   0
		stored_id: 1
		taken:     [1, 2, 3]
	})!
	assert z.node_id == 1
	assert '--init' in z.args
}

fn test_a_recreated_ordinal_takes_a_fresh_id() {
	// node 2 (pod 1) was lost and decommissioned; its PVC was deleted and the
	// StatefulSet recreated pod 1: the placement never reuses a name
	p := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:  1
		seed_did: 'did:key:zZero'
		taken:    [1, 2, 3]
	})!
	assert p.node_id == 4
	assert p.config.contains('[voter id=4 url="xsp://cxs-1.cxs-hl.db.svc.cluster.local:7443" did="did:key:zOwn" joins=true]')
	// pod 0 recreated with a fresh PVC on a cluster that exists: it joins
	// through pod 1 (the lowest live ordinal the caller names) as a fresh node
	z := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:   0
		seed_did:  'did:key:zOne'
		seed_id:   4
		join_from: 1
		taken:     [1, 2, 3, 4]
	})!
	assert z.node_id == 5
	assert z.args.contains('--join')
	assert z.args.contains('xsp://cxs-1.cxs-hl.db.svc.cluster.local:7443')
	assert z.config.contains('[voter id=4 url="xsp://cxs-1.cxs-hl.db.svc.cluster.local:7443" did="did:key:zOne"] [voter id=5 url="xsp://cxs-0.cxs-hl.db.svc.cluster.local:7443" did="did:key:zOwn" joins=true]'), z.config
	// pod 0 with a fresh volume on a cluster that exists and no live ordinal
	// named to join through is refused, not re-initialised
	store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal: 0
		taken:   [1, 2, 3]
	}) or {
		assert err.msg().contains('fresh volume'), err.msg()
		return
	}
	assert false, 'pod 0 re-initialised a cluster that exists'
}

fn test_refusals_name_why() {
	// a joiner that has not read pod 0's DID cannot name its voter
	store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal: 1
		taken:   [1]
	}) or {
		assert err.msg().contains('capabilities'), err.msg()
		assert err.msg().contains('cxs-0'), err.msg()
		return
	}
	assert false, 'a joiner with no seed DID planned'
}

fn test_refusals_name_why_identity_and_join_from() {
	store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		own_did: ''
		ordinal: 0
	}) or {
		assert err.msg().contains('identity'), err.msg()
		// joining through itself is refused
		store_k8s_pod_plan(K8sPod{
			...k8s_pod_base()
			ordinal:   1
			seed_did:  'did:key:zZero'
			join_from: 1
			taken:     [1]
		}) or {
			assert err.msg().contains('itself'), err.msg()
			return
		}
		assert false, 'a pod joining through itself planned'
		return
	}
	assert false, 'a pod with no identity planned'
}

// cx-private#2036 row O3 (certificate rotation), S7 piece 7: with the chart's
// TLS on (tls_dir: the mounted Secret's directory) a pod serves every listener
// with tls.crt/tls.key ([tls], hot-reloaded on a config reload), names itself
// and its seed peer xsps:// and joins over xsps://; its capabilities answer
// over https. Without it, nothing moves (the cases above).
fn test_a_tls_pod_serves_and_dials_over_tls() {
	p := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal:  2
		seed_did: 'did:key:zZero'
		taken:    [1, 2]
		tls_dir:  '/etc/cxstore/tls'
	})!
	host0 := 'cxs-0.cxs-hl.db.svc.cluster.local'
	host2 := 'cxs-2.cxs-hl.db.svc.cluster.local'
	assert p.args == ['store-serve', '--config', '/var/lib/cxstore/serve.cx', '--allow-net', '--join',
		'xsps://${host0}:7443', '--join-token-env', 'CX_STORE_JOIN_TOKEN']
	assert p.config.contains('[tls cert="/etc/cxstore/tls/tls.crt" key="/etc/cxstore/tls/tls.key"]'), p.config
	assert !p.config.contains('ca='), 'a [tls ca=] would demand client certificates (mTLS): the trust rides CX_STORE_TLS_CA'
	vs := '[voter id=1 url="xsps://${host0}:7443" did="did:key:zZero"] [voter id=3 url="xsps://${host2}:7443" did="did:key:zOwn" joins=true]'
	assert p.config.contains('[group name="placement" node=3 mount="m" tenant="system" dir="/var/lib/cxstore/group" ${vs}]'), p.config
	assert !p.config.contains('"xsp://')
	assert k8s_capabilities_url(host0, 8443, true) == 'https://${host0}:8443/cx-store/v1/capabilities'
	assert k8s_capabilities_url(host0, 8443, false) == 'http://${host0}:8443/cx-store/v1/capabilities'
	i := store_k8s_pod_plan(K8sPod{
		...k8s_pod_base()
		ordinal: 0
		tls_dir: '/etc/cxstore/tls'
	})!
	assert i.config.contains('[voter id=1 url="xsps://cxs-0.cxs-hl.db.svc.cluster.local:7443" did="did:key:zOwn"]'), i.config
}
