module cxnet

import code {
	cap_guard,
	mk_err,
}
import cx

// stdlib_sftp_d_wasm32_emcc.v — the wasm32 build's cx-platform/sftp octets.
//
// The SSH transport is libssh2 behind the V fork (RULED: SSHL-1), and the
// module stays out of the data and embed wasm builds: this twin of
// stdlib_sftp_notd_wasm32_emcc.v names no libssh2 and no mbedTLS symbol, so
// the wasm linker sees none and the stub headers gain none. Every verb keeps
// its capability check FIRST — the empty grant still answers CXER0271, the
// same answer the native build gives the corpus — and a granted call is
// refused CXER6700: the session cannot be established in this build.
pub fn sftp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('sftp-') || name !in sftp_gated_prims {
		return none
	}
	if d := cap_guard('net', name) {
		return d
	}
	if name == 'sftp-close' || name == 'sftp-test-server-stop' {
		return cx.mk_null()
	}
	return mk_err('cx-err:CXER6700',
		'E_SFTP_SESSION: ${name}: this build carries no SSH transport (the wasm32 build; SSHL-1)')
}
