module store

import cx
import code { mk_err }

// store_requires_at.v — the [requires-at] ADMISSION read, moved DOWN out of
// coordination.v when xap split into its own V module (RULED: RS-24, D34a).
// Its two callers sit in two products: the flow runner's act seam
// (coord_flow_perform, coordination.v, xap's) and the journaled authority
// commit (authz_commit_impl, stdlib_authz_store.v, identity's). The read
// itself is a journal read and nothing else — journal-head and journal-read
// over the store's journal family — so it moves to the store, the lowest
// product both callers pin, and neither caller reaches up for it. The CXER4950
// band's first code travels with it; the body is unchanged, so no refusal
// moved.

const coord_err_pin_stale = 'cx-err:CXER4950'

// coord_pin_check runs the B3 ADMISSION read (§1/§2): under the writing
// stream's own commit path, read the TARGET stream — its head must be
// AT-OR-PAST the pinned seq and the entry at seq must hash-match. Both
// facts are monotone (an entry at a position never changes; heads only
// advance), so the read needs no lock coupling beyond the journal's own.
// Returns the CXER4950 refusal, or none when admitted. NEVER a fold
// input — the caller records it in the envelope for audit only.
pub fn coord_pin_check(journal cx.Node, stream string, seq i64, hash string) ?cx.Node {
	h := journal_stdlib_builtin('journal-head', [journal, store_str(stream)]) or {
		return mk_err(coord_err_pin_stale, 'E_COORD_PIN_STALE: [requires-at stream="${stream}" seq=${seq}] — the target stream is unreadable at the commit point (the admission basis must be checkable, never assumed)')
	}
	head_seq := if h.is_element() { h.element().attr('seq').i64() } else { i64(0) }
	if head_seq < seq {
		return mk_err(coord_err_pin_stale, 'E_COORD_PIN_STALE: [requires-at stream="${stream}" seq=${seq}] — the target stream head is at ${head_seq}, BEFORE the pinned position; the fact this command depends on has not committed (cross_stream_coordination §2)')
	}
	e := journal_stdlib_builtin('journal-read', [journal, jrn_int(seq),
		store_str(stream)]) or {
		return mk_err(coord_err_pin_stale, 'E_COORD_PIN_STALE: [requires-at stream="${stream}" seq=${seq}] — the pinned entry is unreadable')
	}
	got := if e.is_element() { e.element().attr('hash') } else { '' }
	if got != hash {
		return mk_err(coord_err_pin_stale, 'E_COORD_PIN_STALE: [requires-at stream="${stream}" seq=${seq}] — the entry at the pinned position does not hash-match (expected ${hash}, chain holds ${got}); the dependence names different bytes than the chain records')
	}
	return none
}
