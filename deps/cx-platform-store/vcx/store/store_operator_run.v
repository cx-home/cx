module store

import code { did_key_from_seed }
import crypto.rand
import encoding.hex
import os
import time

// store_operator_run.v — the operator process (cx-private#2036 row O3, slice
// S7 piece 4): `cx store-serve --operator` runs store_operator_round every
// interval against the CxStoreCluster named by its release, in its namespace,
// until it is stopped. (`cx store-operator` needs cx's verb table to name the
// word; until then the daemon's verb carries it.)

pub struct OpSettings {
pub:
	namespace   string
	release     string
	groups      []string
	grace_ms    i64
	interval_ms i64
	did         string
	seed        []u8
pub mut:
	sio OpStoreXsp
}

pub fn store_operator_settings(env map[string]string) !OpSettings {
	ns := env['POD_NAMESPACE'] or { 'default' }
	rel := env['CX_STORE_RELEASE'] or { '' }
	if rel == '' {
		return error('E_OPERATOR: CX_STORE_RELEASE (the CxStoreCluster and StatefulSet name) is unset')
	}
	seed_hex := env['CX_OPERATOR_SEED'] or { '' }
	seed := if seed_hex == '' {
		rand.bytes(32) or { return error('E_OPERATOR: secure random failed: ${err.msg()}') }
	} else {
		b := hex.decode(seed_hex) or { []u8{} }
		if b.len != 32 {
			return error('E_OPERATOR: CX_OPERATOR_SEED is not 32 bytes of hex')
		}
		b
	}
	did := did_key_from_seed(seed)!
	secret := env['CX_STORE_JOIN_SECRET'] or { '' }
	if secret != '' && secret.len < 16 {
		return error("E_OPERATOR: CX_STORE_JOIN_SECRET (the chart's <release>-join Secret) is under 16 bytes")
	}
	replicas := (env['CX_STORE_REPLICAS'] or { '3' }).int()
	hport := (env['CX_STORE_HTTP_PORT'] or { '8443' }).int()
	xport := (env['CX_STORE_XSP_PORT'] or { '7443' }).int()
	return OpSettings{
		namespace:   ns
		release:     rel
		groups:      op_member_groups((env['CX_STORE_GROUPS'] or { 'g' }).fields())
		grace_ms:    (env['CX_OPERATOR_GRACE_MS'] or { '300000' }).i64()
		interval_ms: (env['CX_OPERATOR_INTERVAL_MS'] or { '5000' }).i64()
		did:         did
		seed:        seed
		sio:         OpStoreXsp{
			...op_store_xsp_k8s(did, seed, rel, ns, replicas, hport, xport, env['CX_STORE_TLS_DIR'] or {
				''
			})
			join_secret: secret.bytes()
			cluster:     env['CX_STORE_CLUSTER'] or { rel }
		}
	}
}

// store_operator_run — the loop; each round's actions and any error go to
// stderr, and a failed round is retried at the next interval
pub fn store_operator_run(env map[string]string) ! {
	mut s := store_operator_settings(env)!
	// cx-private#2036 S7 piece 7: the chart's CA is the trust of every
	// xsps:// dial (xcl_dial_opts)
	if s.sio.tls_dir != '' && os.getenv(xsp_tls_ca_env) == '' {
		os.setenv(xsp_tls_ca_env, '${s.sio.tls_dir}/ca.crt', true)
	}
	api := k8s_api_in_cluster(env, '/var/run/secrets/kubernetes.io/serviceaccount')!
	eprintln('cx store-operator: ${s.namespace}/${s.release} as ${s.did}, every ${s.interval_ms} ms')
	mut st := OpRoundState{}
	for {
		r := store_operator_round(api, mut s.sio, s.namespace, s.release, s.groups, s.grace_ms,
			time.now().unix_milli(), mut st) or {
			eprintln('cx store-operator: round failed: ${err.msg()}')
			time.sleep(s.interval_ms * time.millisecond)
			continue
		}
		for a in r.actions {
			eprintln('cx store-operator: ${a.kind} ${a.node}${if a.why != '' {
				' (' + a.why + ')'
			} else {
				''
			}}')
		}
		time.sleep(s.interval_ms * time.millisecond)
	}
}

// store_operator_arg_refusal — why `cx store-operator` refuses its arguments
// (none: they are all --allow-* grants)
pub fn store_operator_arg_refusal(args []string) ?string {
	for a in args {
		if !a.starts_with('--allow-') {
			return 'unknown arg "${a}" (cx store-operator takes only --allow-* grants)'
		}
	}
	return none
}
