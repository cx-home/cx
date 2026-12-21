module store

// store_k8s_pod.v — what a pod of the Helm chart's self-joining StatefulSet
// runs (cx-private#2036 row O3, slice S7 piece 5, the pure part). The pod's
// entry reads its inputs (its ordinal from the pod name, its identity seed
// and stored node id from its PVC, the seed peer's DID from that peer's
// capabilities, the ids the placement has named), calls store_k8s_pod_plan,
// writes the config and execs `cx store-serve` with the args.
//
// Pod 0 of a fresh cluster runs --init; every other pod runs --join through
// the seed peer (pod 0 unless join_from names another live ordinal) with the
// chart's join token. A node's id lives in its PVC: a restarted pod keeps it;
// a recreated ordinal (a fresh PVC) takes the next id the placement never
// named, since the fold never reuses a name.

// K8sPod — one pod's inputs
pub struct K8sPod {
pub:
	release    string // the StatefulSet (and Helm release) name
	namespace  string
	ordinal    int
	cluster    string   // [cluster name=]
	groups     []string // the data groups beside placement
	own_did    string   // this pod's identity, from the seed in its PVC
	stored_id  int      // the node id in its PVC; 0 = a fresh volume
	taken      []int    // every node id the placement has named
	seed_did   string   // the DID of the peer it joins through
	seed_id    int      // that peer's node id; 0 = 1
	join_from  int      // the ordinal it joins through
	hport      int    = 8443
	xport      int    = 7443
	data_dir   string = '/var/lib/cxstore'
	seed_env   string = 'CX_STORE_SEED'
	secret_env string = 'CX_STORE_JOIN_SECRET'
	token_env  string = 'CX_STORE_JOIN_TOKEN'
	// cx-private#2036 S7 piece 7: the directory of the chart's TLS Secret
	// (tls.crt, tls.key, ca.crt); '' = cleartext
	tls_dir string
}

// K8sPodPlan — the config to write and the args to exec
pub struct K8sPodPlan {
pub:
	node_id int
	config  string
	args    []string
}

// k8s_capabilities_url — where a pod's capabilities answer (https under the
// chart's TLS)
pub fn k8s_capabilities_url(host string, port int, tls bool) string {
	return '${if tls { 'https' } else { 'http' }}://${host}:${port}/cx-store/v1/capabilities'
}

// store_k8s_pod_host — a pod's stable name through the headless service
pub fn store_k8s_pod_host(release string, namespace string, ordinal int) string {
	return '${release}-${ordinal}.${release}-hl.${namespace}.svc.cluster.local'
}

pub fn store_k8s_pod_plan(p K8sPod) !K8sPodPlan {
	if p.own_did == '' {
		return error('E_K8S_POD: pod ${p.release}-${p.ordinal} has no identity: its seed in ${p.data_dir} is generated at first start, before the plan')
	}
	cluster_exists := p.taken.len > 0
	init := p.ordinal == 0 && p.join_from == 0 && (!cluster_exists || p.stored_id == 1)
	if p.ordinal == 0 && p.join_from == 0 && cluster_exists && p.stored_id == 0 {
		return error('E_K8S_POD: pod ${p.release}-0 has a fresh volume on a cluster that exists (nodes ${p.taken}): it joins through a live ordinal, never initialises again')
	}
	if !init && p.join_from == p.ordinal {
		return error('E_K8S_POD: pod ${p.release}-${p.ordinal} cannot join through itself')
	}
	mut id := p.stored_id
	if id == 0 {
		mut top := 0
		for t in p.taken {
			if t > top {
				top = t
			}
		}
		id = top + 1
	}
	conf := '${p.data_dir}/serve.cx'
	mut args := ['store-serve', '--config', conf, '--allow-net']
	sch := if p.tls_dir != '' { 'xsps' } else { 'xsp' }
	own := '[voter id=${id} url="${sch}://${store_k8s_pod_host(p.release, p.namespace, p.ordinal)}:${p.xport}" did="${p.own_did}"'
	mut voters := ''
	if init {
		args << '--init'
		voters = own + ']'
	} else {
		seed := store_k8s_pod_host(p.release, p.namespace, p.join_from)
		if p.seed_did == '' {
			return error('E_K8S_POD: pod ${p.release}-${p.ordinal} joins through ${p.release}-${p.join_from}: read its DID from its capabilities ([xsp [did]] at ${k8s_capabilities_url(seed, p.hport, p.tls_dir != '')}) first')
		}
		sid := if p.seed_id == 0 { 1 } else { p.seed_id }
		args << ['--join', '${sch}://${seed}:${p.xport}', '--join-token-env', p.token_env]
		voters = '[voter id=${sid} url="${sch}://${seed}:${p.xport}" did="${p.seed_did}"] ${own} joins=true]'
	}
	mut groups := '    [group name="placement" node=${id} mount="m" tenant="system" dir="${p.data_dir}/group" ${voters}]'
	for g in p.groups {
		groups += '\n    [group name="${g}" node=${id} mount="m" tenant="t" dir="${p.data_dir}/group" ${voters}]'
	}
	// the listeners' certificate: no ca= (a configured ca demands client
	// certificates, net.md §3.6); peers trust the chart's CA through
	// CX_STORE_TLS_CA
	tls := if p.tls_dir != '' {
		'\n  [tls cert="${p.tls_dir}/tls.crt" key="${p.tls_dir}/tls.key"]'
	} else {
		''
	}
	config := '[cxstore-service
  [bind addr="0.0.0.0:${p.hport}"]${tls}
  [stores [store name="m" url="file://${p.data_dir}/store"]]
  [xsp enabled=true addr="0.0.0.0:${p.xport}"
    [identity did="${p.own_did}" seed-env="${p.seed_env}"]
    [cluster name="${p.cluster}" join-secret-env="${p.secret_env}"]
${groups}]]
'
	return K8sPodPlan{
		node_id: id
		config:  config
		args:    args
	}
}
