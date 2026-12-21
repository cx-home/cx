module xap

import cx
import code { mk_err }

// stdlib_xap_push_d_wasm32_emcc.v — the browser build has no push sender: Web
// Push is sent by a server (xap.md §29; cx-platform-xap#21).
fn xap_push_refused(verb string) cx.Node {
	return mk_err(xap_err_arg_invalid, 'E_XAP: ${verb} sends Web Push from a server; the wasm build has none')
}

fn xap_push_keypair(args []cx.Node) ?cx.Node {
	return xap_push_refused('push-keypair')
}

fn xap_push_encrypt(args []cx.Node) ?cx.Node {
	return xap_push_refused('push-encrypt')
}

fn xap_push_vapid(args []cx.Node) ?cx.Node {
	return xap_push_refused('push-vapid')
}

fn xap_push_send(args []cx.Node) ?cx.Node {
	return xap_push_refused('push-send')
}

fn xap_push_notify(args []cx.Node) ?cx.Node {
	return xap_push_refused('push-notify')
}
