module cxnet

import code {
	ring2_iter_walk_register,
}

// iter_walks_net_http_register.v — the live-source iterator walkers' registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the live-source iterators ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls iter_walks_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-net** by the same
// first-match rule that sends iter_walks_net_http.v there.

// iter_walks_ring2_register — the [?for]-over-a-live-source walkers, keyed by
// cx.IteratorSourceKind. The four net and http walker bodies live in
// iter_walks_net_http.v, which is why their registrations are here: a register
// file sits beside the dispatcher it registers. The two MAIL walkers (smtp
// accept, imap pull) sat here too until RS-24 (owner D28a, D34a): their bodies
// called mail from net, against the pin direction, so bodies and registrations
// moved to mail's iter_walks_mail.v and iter_walks_mail_register.v.
//
// (.iter_sse_events is NOT here: the SSE client is the Ring-1 http-client
// pack — its walkers dispatch directly, seam H.)
pub fn iter_walks_ring2_register() {
	ring2_iter_walk_register(.iter_net_accept, iter_net_accept_walk, iter_net_accept_walk_streamed)
	ring2_iter_walk_register(.iter_http_accept, iter_http_accept_walk, iter_http_accept_walk_streamed)
	ring2_iter_walk_register(.iter_net_line, iter_net_line_walk, iter_net_line_walk_streamed)
	ring2_iter_walk_register(.iter_net_chunk, iter_net_chunk_walk, iter_net_chunk_walk_streamed)
}
