module identity

// min_args.v — the floors of this pack's natives: the fewest arguments each
// one's arm reads (an args[i] not behind an args.len guard), declared to core
// with ring2_min_args_register at registration
// (https://github.com/cx-home/cx-platform-identity/issues/5, on core's one check
// in dispatch_call_fallback, https://github.com/cx-home/cx-core-code/issues/415).
// A call with fewer arguments answers CXER0100 '<name>: expected at least <n>
// argument(s), got <m>' before the pack is asked, where it ended the process
// with a V panic (array.get: index out of range). A floor is never more than
// the fewest arguments a call in stdlib/*.cx passes;
// vcx/tests/identity_min_args_sweep_test.v reads this file and holds both rules.
// A name whose arm checks its own count (session-attach-did, session-list,
// session-link, ...) has no row: its arm answers its own err.

// session_min_args — the session family (stdlib_session.v), declared by
// session_ring2_register
const session_min_args = {
	'session-attach':        2
	'session-attach-cookie': 2
	'session-attach-token':  2
	'session-by-client':     1
	'session-by-id':         1
	'session-claims':        1
	'session-clients':       1
	'session-csrf-token':    1
	'session-csrf-verify':   2
	'session-detach':        1
	'session-detach-client': 2
	'session-from-cookie':   1
	'session-map-claims':    1
	'session-of':            1
	'session-pending-take':  1
	'session-principal':     1
	'session-rotate':        1
	'session-set-cookie':    1
	'session-tenant':        1
	'session-touch':         2
	'session-valid':         1
}
