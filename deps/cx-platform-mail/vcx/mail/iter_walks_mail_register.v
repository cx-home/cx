module mail

import code {
	ring2_iter_walk_register,
}

// iter_walks_mail_register.v — the SMTP and IMAP live-source walkers' registration
//
// RS-18 (#1591 item 12, owner D20a) puts a family's registration beside the
// file that carries its dispatcher; RS-24 (owner D28a, D34a) moved the two
// mail walkers out of net's iter_walks_net_http.v into iter_walks_mail.v, so
// their two lines moved out of iter_walks_net_http_register.v into this file,
// verbatim. The walker registry is order-free, so the composer's position for
// this call is immaterial; it runs beside iter_walks_ring2_register().
pub fn iter_walks_mail_ring2_register() {
	ring2_iter_walk_register(.iter_smtp_accept, iter_smtp_accept_walk, iter_smtp_accept_walk_streamed)
	ring2_iter_walk_register(.iter_imap_pull, iter_imap_pull_walk, iter_imap_pull_walk_streamed)
}
