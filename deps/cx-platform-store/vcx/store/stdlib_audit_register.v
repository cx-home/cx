module store

import code {
	ring2_args_unkept_register,
	ring2_builtin_register,
	ring2_direct_register,
	ring2_first_register,
	ring2_impure_register,
}

// stdlib_audit_register.v — cx-platform/audit's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the audit stream ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls audit_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-store** by the same
// first-match rule that sends stdlib_audit.v there.

// audit_ring2_register — the audit pack's purity classification and its
// env-free dispatcher.
pub fn audit_ring2_register() {
	ring2_impure_register([
		// audit (#1422, RULED: 1422-a/1422-b) — the process binding, the
		// privileged append onto the reserved `cx:audit` stream, and the
		// unbound fallback line. Every one is impure: the binding is
		// process state, the append is journal's, the fallback writes the
		// effects-trace witness channel.
		'audit-bind-install', 'audit-binding', 'audit-bind-release',
		'audit-mark-emitted', 'audit-append', 'audit-trace',
		// #161: the native window over the process's verdict memo, and the
		// two calls that settle the verdicts of entries it did not write.
		// Impure: they read the journal and the memo is process state.
		'audit-window', 'audit-unchecked', 'audit-verdict',
		// cx-platform-connector#55: emit's plain bound path in one call (it appends).
		'audit-emit-bound',
		// `audit-emit` is the PUBLIC verb those primitives sit behind
		// (`[?def emit scope=public impure …]`, stdlib/audit.cx) and it is
		// the only one another pack calls: cx-platform/connector's §4.4
		// recorder reaches audit's effect through `[$audit:emit …]` and
		// through nothing else. Inside audit.cx `emit` reaches `audit-append`
		// and classifies on its own body; from ANOTHER module the name has to
		// be in this table, because the classification a caller's own module
		// can see is exactly this one (#1430, RULED: 1430-c).
		'audit-emit',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(audit_stdlib_builtin, 'audit')
	// the audit natives are this dispatcher's alone (no core builtin, env hook or
	// other audit dispatcher answers one): a call is handed to it without the chain
	// walk, and the three that take no argument keep no argument array
	// (https://github.com/cx-home/cx-core-code/issues/451)
	ring2_args_unkept_register(['audit-binding', 'audit-bind-release', 'audit-mark-emitted'])
	ring2_direct_register(['audit-bind-install', 'audit-binding', 'audit-bind-release',
		'audit-mark-emitted', 'audit-append', 'audit-trace', 'audit-window', 'audit-unchecked',
		'audit-verdict', 'audit-fast-shape', 'audit-emit-bound'], audit_stdlib_builtin)
	// `emit`'s body opens with `[?let [= $q0 [$audit-emit-bound $record $opts $a--details-padded]]
	// [?if [= $q0 null] …]]`: a native-first def. The core calls the native ahead of the def's
	// frame and answers a non-null result; a null runs emit's body unchanged
	// (https://github.com/cx-home/cx-core-code/issues/474). The name is listed here on the
	// native's contract: an answer of null means it did nothing and wrote nothing, for any
	// arguments (audit_emit_bound_fast states it where it returns).
	ring2_first_register(['audit-emit-bound'])
	// audit-emit-bound keeps no reference to its argument array: it reads the record, the opts
	// and the padded rows during the call and builds its answer, the append's list and the memo
	// (AuditShapeMemo keeps values and the registry map, never the array) of its own. Declared so,
	// the core hands emit's native-first call its list in slots of its own frame, with no heap
	// list a call (https://github.com/cx-home/cx-core-code/issues/474 S4c)
	ring2_args_unkept_register(['audit-emit-bound'])
}
