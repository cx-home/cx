module mail

import code {
	ForLimitState,
	MatchEnv,
	StreamCtx,
	YieldSpec,
	gen_emit_item,
	gen_emit_item_streamed,
}

import cx

// iter_walks_mail.v — cx-platform-mail's live-source iterator walkers.
//
// Until RS-24 these four walkers sat in net's iter_walks_net_http.v, where
// they called mail's pure folds (smtp_next_exchanges, imap_next_pull) as
// same-module functions: a call from cx-platform-net into cx-platform-mail,
// against the pin direction (mail pins net; net pins cx-core-code only). The
// owner's D34a says such a call is fixed by the mover, never by inverting a
// pin, so the walkers moved to the product whose protocol they walk, and
// their two registrations moved with them into iter_walks_mail_register.v.
// The bodies are unchanged; the walker registry is keyed by
// cx.IteratorSourceKind and is order-free (RS-18 §2), so moving the
// registration moves no behaviour.

// ── iter_smtp_accept_walk / _streamed — smtp.md §3.6's low-level loop ──
//
// The twin of iter_http_accept_walk, with ONE structural difference that
// is the protocol's and not a convenience: an HTTP connection yields one
// exchange, and an SMTP connection yields one exchange PER COMPLETED
// `DATA` — a connection can carry several messages (§3.6), which is
// exactly what `connect` + repeated `send` is on the other side of the
// wire. So the walk holds the connection and keeps folding octets through
// the PURE state machine, emitting an `[smtp-exchange]` each time the fold
// produces a `[delivery]`, until the fold says `:close` or the peer goes
// away.
//
// Everything it knows about SMTP it learned from the value the fold
// returned. There is no second reading of RFC 5321 in this walker.
fn iter_smtp_accept_walk(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut out []cx.Node, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	server := source_val.source_args[0]
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			return
		}
		exchanges := smtp_next_exchanges(server) or { return }
		for ex in exchanges {
			gen_emit_item(c, ex, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
			n++
		}
	}
}

fn iter_smtp_accept_walk_streamed(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut ctx StreamCtx, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	server := source_val.source_args[0]
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			return
		}
		exchanges := smtp_next_exchanges(server) or { return }
		for ex in exchanges {
			gen_emit_item_streamed(c, ex, clauses, idx, spec, n, mut env, mut ctx, mut limit_state)!
			n++
		}
	}
}

// ── iter_imap_pull_walk / _streamed — imap.md §3.4 and §3.7 ────────────
//
// ONE pull source for all three of cx-platform/imap's live iterators, and
// that is the protocol's shape rather than a convenience: `fetch`, `idle`
// and `accept-iter` differ in WHAT they pull, not in HOW — each holds a
// connection open and yields whatever the PURE codec made of the next
// octets. A `FETCH 1:*` over a large mailbox is unbounded server data and
// materializing it is how a client is OOM-killed by its own mailbox
// (§3.4), an `IDLE` is a held-open stream, and a server accept loop never
// ends; so none of the three is ever eagerly forced, and all three are
// consumed by `[?for]`.
//
// Everything the walker knows about IMAP it learned from the value the
// codec returned. There is no second reading of RFC 9051 here.
fn iter_imap_pull_walk(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut out []cx.Node, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	handle := source_val.source_args[0]
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			return
		}
		batch := imap_next_pull(handle) or { return }
		for item in batch {
			gen_emit_item(c, item, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
			n++
		}
	}
}

fn iter_imap_pull_walk_streamed(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut ctx StreamCtx, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	handle := source_val.source_args[0]
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			return
		}
		batch := imap_next_pull(handle) or { return }
		for item in batch {
			gen_emit_item_streamed(c, item, clauses, idx, spec, n, mut env, mut ctx, mut limit_state)!
			n++
		}
	}
}
