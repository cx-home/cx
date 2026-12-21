module store

import code
import os

// cx-private#2036 row O3 (certificate rotation), slice S7 piece 7: a node of
// the Helm chart serves its store wire over TLS with a certificate the chart's
// own CA signs, so every xsps:// dial — a group link, a joiner, the operator, a
// client — must verify the peer against that CA, not the system roots.
// CX_STORE_TLS_CA (the CA's PEM, or a path to it) names the trust; a TLS dial
// carries it as opts.tls.ca (net.md §3.6, PEM content in memory). A cleartext
// dial carries none, and with CX_STORE_TLS_CA unset a TLS dial keeps the
// system roots.

const trust_test_pem = '-----BEGIN CERTIFICATE-----\nMIIBtrustTEST\n-----END CERTIFICATE-----\n'

fn trust_session(tls bool) &XspClientSession {
	return &XspClientSession{
		tls:  tls
		host: 'cxs-0.cxs-hl.db.svc.cluster.local'
		port: 7443
	}
}

fn test_a_tls_dial_carries_the_trust_ca_pem() {
	os.setenv(xsp_tls_ca_env, trust_test_pem, true)
	defer {
		os.unsetenv(xsp_tls_ca_env)
	}
	o := xcl_dial_opts(trust_session(true))!
	assert code.net_opts_tls_str(o, 'ca') == trust_test_pem
}

fn test_a_tls_dial_reads_the_trust_ca_from_a_path() {
	p := os.join_path(os.temp_dir(), 'cx_trust_ca_${os.getpid()}.pem')
	os.write_file(p, trust_test_pem)!
	os.setenv(xsp_tls_ca_env, p, true)
	defer {
		os.unsetenv(xsp_tls_ca_env)
		os.rm(p) or {}
	}
	o := xcl_dial_opts(trust_session(true))!
	assert code.net_opts_tls_str(o, 'ca') == trust_test_pem
}

fn test_cleartext_and_unset_trust_carry_no_ca() {
	os.setenv(xsp_tls_ca_env, trust_test_pem, true)
	c := xcl_dial_opts(trust_session(false))!
	assert code.net_opts_tls_str(c, 'ca') == ''
	os.unsetenv(xsp_tls_ca_env)
	t := xcl_dial_opts(trust_session(true))!
	assert code.net_opts_tls_str(t, 'ca') == '', 'no trust named: the system roots'
}

fn test_an_unreadable_trust_is_refused_by_name() {
	os.setenv(xsp_tls_ca_env, '/nonexistent/cx-trust-ca.pem', true)
	defer {
		os.unsetenv(xsp_tls_ca_env)
	}
	xcl_dial_opts(trust_session(true)) or {
		assert err.msg().contains(xsp_tls_ca_env), err.msg()
		assert err.msg().contains('/nonexistent/cx-trust-ca.pem'), err.msg()
		return
	}
	assert false, 'an unreadable CX_STORE_TLS_CA dialled with the system roots'
}
