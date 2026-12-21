@[has_globals]
module code

// cli_verb_registry.v — the CLI verb registration hook (RULED: D73a, D71a,
// RS-18).
//
// D71a turned stdlib_dispatch.v's named product calls into a registry
// (stdlib_builtin_registry.v); D73a applies the same turn one level up, to the
// CLI verb table. Until D73a, vcx/cmd/platform_verbs_d_cx_platform.v's table
// named `run_store_serve`, `run_store_health`, `run_store_rotate_kek` and
// `run_store_mint_principal` — functions of three `module main` files — so
// those files could not leave with cx-platform-store (the store leave's
// measurement: a build that moved them failed `undefined ident:
// run_store_serve`). `cmd` is `module main` and no product can import it, so
// the registry lives here, in the module both `cmd` and every product already
// import: a product's own init() registers its verbs, and cmd's table reads
// them back and names no product's function.
//
// A verb's words stay cmd's: the table lists the platform verbs in the order
// of cmd's `absent_platform_verbs`, the list a profile without the platform
// needs anyway to refuse a verb word by name rather than read it as a file
// (the #426 lesson), so the `cx --help` catalog does not move with the
// registration order. A registered verb that list does not name is refused by
// cmd at startup, naming the verb.
//
// LIFECYCLE. Write-once at init, as stdlib_builtin_registry.v: code's init()
// makes the list live, a product's init() appends (V runs an imported module's
// init() before its importer's), and cmd reads it while building its table.

// CliVerb is one verb a product contributes: the word, the one-line summary
// for the `cx --help` catalog, the `cx <name> --help` body (first line
// `Usage: cx <name> …`) and the handler, which receives the arguments after
// the verb.
pub struct CliVerb {
pub:
	name    string
	summary string
	help    []string
	run     fn ([]string) @[required]
}

__global g_cli_verbs []CliVerb

// cli_verb_registry_init makes the list live. Called from code's init().
fn cli_verb_registry_init() {
	g_cli_verbs = []CliVerb{}
}

// register_cli_verb appends a product's verb. Refuses, by name: an empty or
// non-word name (a verb is a plain word with optional hyphens — never a path,
// never dotted, the shape cmd reads at argv[0]) and a name already registered.
pub fn register_cli_verb(v CliVerb) ! {
	if v.name == '' {
		return error('register_cli_verb: an empty name names no verb (RULED: D73a)')
	}
	for c in v.name {
		if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-`) {
			return error('register_cli_verb: `${v.name}` is not a verb word — lowercase letters, digits and `-` only (RULED: D73a)')
		}
	}
	for r in g_cli_verbs {
		if r.name == v.name {
			return error('register_cli_verb: verb `${v.name}` is already registered; one module owns a verb (RULED: D73a)')
		}
	}
	g_cli_verbs << v
}

// cli_verbs answers the registered verbs in registration order.
pub fn cli_verbs() []CliVerb {
	return g_cli_verbs.clone()
}
