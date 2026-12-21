module cxnet

import code {
	ring2_env_register_main,
}

// serve_file_register.v — the [?serve-file] arm's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the file server ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls serve_file_ring2_register_env_main() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-net** by the same
// first-match rule that sends serve_file.v there.

// serve_file_ring2_register_env_main — the serve-file arm is env-aware and
// takes the MAIN chain only, which is the composer's second phase; see
// stdlib_store_register.v for why the main env chain is a phase of its own.
// This family has no env-free entry and no impure rows.
pub fn serve_file_ring2_register_env_main() {
	ring2_env_register_main(try_eval_serve_file, 'serve')
}
