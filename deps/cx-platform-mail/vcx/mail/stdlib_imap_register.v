module mail

import code {
	register_stdlib_builtin,
}

// stdlib_imap_register.v — cx-platform/imap's pure half — the response/command codec and the server state machine (stdlib_imap.v, stdlib_imap_server.v)
// reaches the evaluator's env-free chain through code's builtin-dispatch
// registry (RULED: D71a, RS-19, RS-18).
//
// Until D71a the dispatcher sat in cx-private's vcx/code/ and
// stdlib_dispatch.v called it by name, so the file could not leave the
// `code` V module. The call is now a registration this repository owns, in
// the RS-18 shape — one register file per dispatcher basename — and mail's
// own init() (module_init.v) runs it; code names no product.

// imap_stdlib_register installs imap_stdlib_builtin for every `imap-…` name.
fn imap_stdlib_register() {
	register_stdlib_builtin('imap', imap_stdlib_builtin) or { panic(err) }
}
