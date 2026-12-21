module store

// cx-private#2036 row O3, slice S7 piece 4: the operator process's settings
// (`cx store-serve --operator`, until cx's verb table carries
// `cx store-operator`), read from its Deployment's environment.

fn test_operator_settings_from_the_environment() {
	c := store_operator_settings({
		'POD_NAMESPACE':           'db'
		'CX_STORE_RELEASE':        'cxs'
		'CX_STORE_GROUPS':         'g h'
		'CX_STORE_REPLICAS':       '3'
		'CX_OPERATOR_SEED':        '1111111111111111111111111111111111111111111111111111111111111111'
		'CX_OPERATOR_GRACE_MS':    '120000'
		'CX_OPERATOR_INTERVAL_MS': '2000'
	})!
	assert c.namespace == 'db' && c.release == 'cxs'
	assert c.groups == ['placement', 'g', 'h']
	assert c.grace_ms == 120_000 && c.interval_ms == 2000
	assert c.did.starts_with('did:key:z')
	assert c.seed.len == 32
	assert c.sio.addrs.len == 4 // one past the replicas, for a scale-up's new pod
	assert c.sio.addrs['cxs-0'].xsp == 'xsp://cxs-0.cxs-hl.db.svc.cluster.local:7443'
	assert c.sio.addrs['cxs-0'].http == 'cxs-0.cxs-hl.db.svc.cluster.local:8443'
}

fn test_operator_defaults_and_a_generated_principal() {
	c := store_operator_settings({
		'POD_NAMESPACE':    'db'
		'CX_STORE_RELEASE': 'cxs'
	})!
	assert c.groups == ['placement', 'g']
	assert c.grace_ms == 300_000 && c.interval_ms == 5000
	assert c.seed.len == 32 && c.did.starts_with('did:key:z')
	d := store_operator_settings({
		'POD_NAMESPACE':    'db'
		'CX_STORE_RELEASE': 'cxs'
	})!
	assert d.did != c.did, 'a generated principal is fresh per process'
}

fn test_operator_settings_refuse_naming_what() {
	store_operator_settings({
		'POD_NAMESPACE': 'db'
	}) or {
		assert err.msg().contains('CX_STORE_RELEASE'), err.msg()
		store_operator_settings({
			'POD_NAMESPACE':    'db'
			'CX_STORE_RELEASE': 'cxs'
			'CX_OPERATOR_SEED': 'zz'
		}) or {
			assert err.msg().contains('CX_OPERATOR_SEED'), err.msg()
			return
		}
		assert false, 'a seed that is not 32 hex bytes was taken'
		return
	}
	assert false, 'no release named and settings read'
}

// `cx store-operator` (cx-private#2036 S7): the operator's own word takes only
// --allow-* grants; any other argument is refused by name
fn test_store_operator_takes_only_grants() {
	assert store_operator_arg_refusal(['--allow-net=10.0.0.5', '--allow-all']) == none
	assert store_operator_arg_refusal([]string{}) == none
	w := store_operator_arg_refusal(['--allow-net', '--config', 'x.cx']) or { '' }
	assert w.contains('"--config"') && w.contains('--allow-'), w
}

// cx-private#2036 row O3 (certificate rotation), S7 piece 7: under the chart's
// TLS (CX_STORE_TLS_DIR, the mounted Secret) the operator reaches each pod over
// xsps:// and https, verifying against the Secret's CA
fn test_operator_settings_under_tls() {
	c := store_operator_settings({
		'POD_NAMESPACE':    'db'
		'CX_STORE_RELEASE': 'cxs'
		'CX_STORE_TLS_DIR': '/etc/cxstore/tls'
	})!
	assert c.sio.tls_dir == '/etc/cxstore/tls'
	assert c.sio.addrs['cxs-0'].xsp == 'xsps://cxs-0.cxs-hl.db.svc.cluster.local:7443'
	assert c.sio.addrs['cxs-3'].xsp == 'xsps://cxs-3.cxs-hl.db.svc.cluster.local:7443'
	assert op_journal_url('xsps://cxs-0.cxs-hl.db.svc.cluster.local:7443', 'm') == 'cx-store://cxs-0.cxs-hl.db.svc.cluster.local:7443/m'
	assert op_journal_url('xsp://cxs-0.cxs-hl.db.svc.cluster.local:7443', 'm') == 'cx-store+xsp://cxs-0.cxs-hl.db.svc.cluster.local:7443/m'
	d := store_operator_settings({
		'POD_NAMESPACE':    'db'
		'CX_STORE_RELEASE': 'cxs'
	})!
	assert d.sio.tls_dir == '' && d.sio.addrs['cxs-0'].xsp.starts_with('xsp://')
}
