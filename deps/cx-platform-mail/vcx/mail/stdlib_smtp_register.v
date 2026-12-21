module mail

import code {
	register_stdlib_builtin,
}

// stdlib_smtp_register.v — cx-platform/smtp's pure half — the reply/command codec and the server state machine (stdlib_smtp.v, stdlib_smtp_server.v)
// reaches the evaluator's env-free chain through code's builtin-dispatch
// registry (RULED: D71a, RS-19, RS-18).
//
// Until D71a the dispatcher sat in cx-private's vcx/code/ and
// stdlib_dispatch.v called it by name, so the file could not leave the
// `code` V module. The call is now a registration this repository owns, in
// the RS-18 shape — one register file per dispatcher basename — and mail's
// own init() (module_init.v) runs it; code names no product.

// smtp_stdlib_register installs smtp_stdlib_builtin for every `smtp-…` name.
fn smtp_stdlib_register() {
	register_stdlib_builtin('smtp', smtp_stdlib_builtin) or { panic(err) }
}
