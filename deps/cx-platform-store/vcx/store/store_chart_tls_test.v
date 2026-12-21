module store

import os

// cx-private#2036 row O3 (certificate rotation), S7 piece 7: the Helm chart's
// TLS. With tls.enabled the chart keeps a CA and one node certificate (for
// every pod name under the headless service, localhost and 127.0.0.1) in the
// <release>-tls Secret — the CA kept across upgrades, the certificate kept
// until tls.rotation moves, then issued again under the same CA — and names
// that certificate's fingerprint (the first 16 hex digits of the SHA-256 of
// its PEM, store_cert_fingerprint) as the CxStoreCluster's certSerial, in the
// same render. Each pod mounts the Secret and runs with CX_STORE_TLS_DIR (its
// [tls] serves the certificate, CX_STORE_TLS_CA defaults to its ca.crt); the
// operator mounts it too, so it dials xsps:// against the CA. A node whose
// reported fingerprint is not the spec's gets a config reload (rotate-cert),
// one node at a time, which re-reads the mounted certificate. Read as text,
// as the chart's other cases are; the kind job renders it.

fn chart_file(f string) string {
	return os.read_file(os.join_path(@DIR, '..', '..', 'tooling', 'cxstore', 'chart', f)) or {
		assert false, '${f}: ${err.msg()}'
		return ''
	}
}

fn test_the_chart_keeps_a_ca_and_a_node_certificate() {
	vals := chart_file('values.yaml')
	assert vals.contains('tls:\n  enabled: false'), 'values.yaml has no tls.enabled (off by default)'
	assert vals.contains('  rotation: 0'), 'values.yaml has no tls.rotation'
	c := chart_file('templates/cluster.yaml')
	assert c.contains('.Values.tls.enabled')
	assert c.contains('printf "%s-tls" .Release.Name')
	assert c.contains('lookup "v1" "Secret"'), 'the CA is not kept across upgrades'
	assert c.contains('genCA') && c.contains('buildCustomCert') && c.contains('genSignedCert')
	for k in ['ca.crt:', 'ca.key:', 'tls.crt:', 'tls.key:'] {
		assert c.contains(k), 'the TLS Secret has no ${k}'
	}
	assert c.contains('cx.dev/tls-rotation'), 'the Secret does not record which rotation issued its certificate'
	assert c.contains('*.%s-hl.%s.svc.cluster.local'), 'the certificate does not name the pods'
	assert c.contains('"localhost"') && c.contains('"127.0.0.1"')
}

fn test_the_cluster_names_the_certificate_fingerprint() {
	c := chart_file('templates/cluster.yaml')
	assert c.contains('sha256sum') && c.contains('trunc 16'), 'certSerial is not store_cert_fingerprint of the PEM'
	assert c.contains('certSerial:')
	assert store_cert_fingerprint('-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n').len == 16
}

fn test_pods_and_operator_mount_the_secret_under_tls() {
	sts := chart_file('templates/statefulset.yaml')
	op := chart_file('templates/operator.yaml')
	for y in [sts, op] {
		assert y.contains('.Values.tls.enabled')
		assert y.contains('- name: CX_STORE_TLS_DIR\n              value: /etc/cxstore/tls'), y
		assert y.contains('mountPath: /etc/cxstore/tls')
		assert y.contains('secretName: {{ .Release.Name }}-tls')
	}
	assert sts.contains('https://127.0.0.1:{{ .Values.ports.http }}/cx-store/v1/ready'), 'the readiness probe does not speak https under TLS'
}
