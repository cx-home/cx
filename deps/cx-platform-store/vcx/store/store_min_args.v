module store

import code { ring2_min_args_register }

// store_min_args.v — the fewest arguments each of this pack's natives reads
// (https://github.com/cx-home/cx-platform-store/issues/183).
//
// An arm reads its arguments by position (`store_get_open(args[0])`,
// `store_arg_str(args[1]) or { return none }`), so a call with fewer arguments
// than the arm reads indexed args[] past its end: a V panic (`array.get: index
// out of range`) ended the whole process, where a wrong call must answer an err
// the program can catch. Core's dispatch_call_fallback holds the one check
// (https://github.com/cx-home/cx-core-code/issues/415): a call with fewer
// arguments than a name's floor answers CXER0100 '<name>: expected at least
// <n> argument(s), got <m>' before the pack is asked. A ring-2 pack declares
// its own names' floors with ring2_min_args_register, at registration — each
// family's registrar below calls it beside its ring2_builtin_register.
//
// Each floor is one more than the last argument the arm reads with no args.len
// guard in front of it (a trailing option behind `if args.len > n` does not
// count), and never more than the fewest arguments any call in stdlib/*.cx
// passes (vcx/store/store_min_args_183_test.v holds both, and sweeps every name
// the pack registers again, so a new arm that indexes a short args[] fails it).
// A name not listed reads no argument it has not counted itself.

// the store family (store_stdlib_builtin, stdlib_store.v)
const store_min_args_store = {
	'store-capabilities':   1
	'store-close':          1
	'store-iter-docs':      1
	'store-list-aliases':   1 // [$store-list-aliases s opts?]: opts behind args.len > 1
	'store-list-docs':      1
	'store-delete-alias':   2
	'store-delete-doc':     2
	'store-exists':         2
	'store-get-alias':      2
	'store-get-blob':       2
	'store-get-doc':        2
	'store-get-doc-text':   2
	'store-migrate':        2 // [$store-migrate from to]
	'store-put-blob':       2
	'store-put-doc':        2 // opts behind args.len > 2
	'store-put-doc-stream': 2 // put-doc's arm
	'store-put-doc-text':   2 // opts behind args.len > 2
	'store-query':          2 // opts behind args.len > 2
	'store-source':         2 // opts behind args.len > 2
	'store-modify-doc':     3 // [$store-modify-doc s hash action opts?]
	'store-set-alias':      3 // [$store-set-alias s alias hash]
}

// the store-coupled ft verb (store_ft_ring2_builtin, store_ft.v)
const store_min_args_ft = {
	'ft-search-store': 2 // [$ft:search-store s query limit?]: limit behind args.len > 2
}

// the journal family (journal_stdlib_builtin + _env, stdlib_journal.v); each
// reads its stream / opts behind an args.len guard (jrn_opt_stream)
const store_min_args_journal = {
	'journal-close':      1
	'journal-coherence':  1
	'journal-head':       1
	'journal-head-fresh': 1
	'journal-streams':    1
	'journal-verify':     1
}

fn store_min_args_register_store() {
	ring2_min_args_register(store_min_args_store)
}

fn store_min_args_register_ft() {
	ring2_min_args_register(store_min_args_ft)
}

fn store_min_args_register_journal() {
	ring2_min_args_register(store_min_args_journal)
}
