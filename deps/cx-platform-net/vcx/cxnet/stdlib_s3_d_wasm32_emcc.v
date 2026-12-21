module cxnet

import code {
	cap_guard,
	mk_err,
}
import cx

// stdlib_s3_d_wasm32_emcc.v — the wasm32 build's cx-platform/s3 natives: no
// socket, so every verb keeps its capability check first and a granted call
// is refused CXER3412 (this build carries no s3; DESIGN-2125 §3.1).
pub fn s3_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('s3-') || name !in s3_gated_prims {
		return none
	}
	if d := cap_guard('net', name) {
		return d
	}
	return mk_err('cx-err:CXER3412',
		'E_IO_UNSUPPORTED: ${name}: this build carries no s3 (the wasm32 build)')
}
