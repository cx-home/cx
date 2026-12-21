module cxnet

import code {
	cap_guard,
	mk_err,
}
import cx

// stdlib_ftp_d_wasm32_emcc.v — the wasm32 build's cx-platform/ftp octets.
//
// The wasm32 build carries no socket a control or a data connection can be
// dialed over, so this twin of stdlib_ftp_notd_wasm32_emcc.v names no socket
// and no mbedTLS symbol, and the wasm linker and the stub headers see none.
// Every builtin keeps its capability check FIRST — the empty grant still
// answers CXER0271, the same answer the native build gives the corpus — and
// a granted call is refused CXER6800: the session cannot be established in
// this build.
pub fn ftp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('ftp-') || name !in ftp_gated_prims {
		return none
	}
	if d := cap_guard('net', name) {
		return d
	}
	if name in ['ftp-close', 'ftp-data-close', 'ftp-test-server-stop'] {
		return cx.mk_null()
	}
	return mk_err('cx-err:CXER6800', 'E_FTP_SESSION: ${name}: this build carries no socket to dial a control connection over (the wasm32 build)')
}
