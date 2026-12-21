module xap

// min_args.v — the floors of this pack's natives: the fewest arguments each
// one's arm reads (an args[i] not behind an args.len guard), declared to core
// with ring2_min_args_register at registration
// (https://github.com/cx-home/cx-platform-xap/issues/40, on core's one check in
// dispatch_call_fallback, https://github.com/cx-home/cx-core-code/issues/415).
// A call with fewer arguments answers CXER0100 '<name>: expected at least <n>
// argument(s), got <m>' before the pack is asked, where it ended the process
// with a V panic (array.get: index out of range). A floor is never more than
// the fewest arguments a call in stdlib/*.cx passes;
// vcx/tests/xap_min_args_sweep_test.v reads this file and holds both rules.
// A name whose arm checks its own count has no row: its arm answers its own err.

// xap_min_args — declared by xap_ring2_register beside xap_stdlib_builtin
const xap_min_args = {
	'xap-state': 1
}
