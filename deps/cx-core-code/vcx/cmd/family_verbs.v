module main

import cx
import code { grant_scope_install, grant_scope_root, opt_root, refuse_unenforced_grant_scope }

// family_verbs.v — `cx integration` and `cx migration`: routing rows to a module's pure CX defs
// (cli.md §3.13, §3.14; cx-core-code#178, RULED: 1989-q1a, 1990-q2a). Each verb calls one def of
// the module with the rest of the command line as a sequence of strings, exactly as `cx flow`
// routes to cx-platform/flow (§3.10): the subcommand adds no semantics. The grants are the
// invocation's `--allow-*` flags, as for any `cx FILE`; the def's answer goes to stdout, an `[err …]`
// to stderr.

// FamilyRoute names a family's module and its verbs' defs.
struct FamilyRoute {
	family string
	lib    string
	verbs  []string
	defs   []string // per verb: the def it calls
}

// the integration record and its projections live in cx-platform/flow (integration_record.md §5)
const integration_route = FamilyRoute{
	family: 'integration'
	lib:    'cx-platform/flow'
	verbs:  ['check', 'runs', 'drift', 'map', 'page', 'field', 'compile']
	// the cli- defs read the files the command line names and call the pure verbs of the same name
	// (integration-check, …, field-map-compile — flow.md §4.30, §4.31)
	defs:   ['cli-integration-check', 'cli-integration-runs', 'cli-integration-drift', 'cli-integration-map',
		'cli-integration-page', 'cli-integration-field', 'cli-field-map-compile']
}

// the migration kit's module (migration_kit.md §5; its home is the placement gate's, §12a — the
// routing row is the same in either home, only this path names it)
const migration_route = FamilyRoute{
	family: 'migration'
	lib:    'cx-platform/migration'
	verbs:  ['new', 'status', 'check', 'scenarios', 'measure-check', 'manifests', 'pin']
	// the cli- defs read the tree the command line names and call the module's pure defs
	// (scaffold, todos-in, status — flow.md §4.32), as cx integration's do
	defs:   ['cli-new', 'cli-status', 'cli-check', 'cli-scenarios', 'cli-measure-check', 'cli-manifests', 'cli-pin']
}

const integration_cli_usage = [
	'Usage: cx integration check  [--docs DIR] [--runner FILE]... [--feature FILE]... [--sinks FILE] [--deployment FILE] [--resolver FILE]... [--group NAME]... RECORD.cxd... [--allow-*]',
	'       cx integration runs   --journal URL --from TS --to TS [catalog flags] RECORD.cxd [--allow-*]',
	'       cx integration drift  --journal URL --from TS --to TS [catalog flags] RECORD.cxd... [--allow-*]',
	'       cx integration map    [--format=cx|mermaid] [catalog flags] RECORD.cxd... [--allow-*]',
	'       cx integration page   [--format=cx|markdown] [catalog flags] RECORD.cxd [--allow-*]',
	'       cx integration field  [--format=cx|markdown] FIELD_MAP.cxd DOMAIN TARGET [--allow-*]',
	'       cx integration compile FIELD_MAP.cxd [-o DIR] [--allow-*]',
	'',
	'The integration record (cx-platform/flow, flow.md §4.30, §4.31): each verb calls the',
	"module's cli- def of that name with the rest of the command line; the answer is printed.",
	'Exit 0 on an answer, 1 on defects or an [err] answer, 2 on a malformed command line.',
	'--allow-* grants capabilities, as for any `cx FILE` (deny-by-default).',
]

const migration_cli_usage = [
	'Usage: cx migration new [--dir DIR] [--allow-*]',
	'       cx migration new NAME --like SHAPE [--dir DIR] [--allow-*]',
	'       cx migration status [DIR] [--allow-*]',
	'       cx migration check [--allow-*]',
	'       cx migration scenarios [--runs N] [NAME...] [--allow-*]',
	'       cx migration measure-check [MEASURE=...] [MEASURE_ROWS=...] [--allow-*]',
	'       cx migration manifests [--allow-*]',
	'       cx migration pin SHA [--allow-*]',
	'',
	"The migration kit (cx-platform/migration, flow.md §4.32): each verb calls the module's cli- def",
	'of that name with the rest of the command line; the answer is printed. SHAPE is one of',
	'file-drop, db-cdc, saas-sync, scheduled-batch, ingestion.',
	'Exit 0 on an answer, 1 on defects or an [err] answer, 2 on a malformed command line.',
	'--allow-* grants capabilities, as for any `cx FILE` (deny-by-default).',
]

fn run_integration(args []string) {
	run_family(integration_route, integration_cli_usage, args)
}

fn run_migration(args []string) {
	run_family(migration_route, migration_cli_usage, args)
}

fn family_die(r FamilyRoute, msg string) {
	eprintln('cx ${r.family}: ${msg}')
	exit(2)
}

// family_quote is a string literal of `s` in program source.
fn family_quote(s string) string {
	return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
}

// run_family routes `cx FAMILY VERB ARGS…` to `[$lib:DEF (ARGS…)]` under the invocation's grants.
fn run_family(r FamilyRoute, usage []string, args []string) {
	if args.len == 0 {
		family_die(r, 'needs a verb: ${r.verbs.join(' | ')}')
	}
	verb := args[0]
	if verb in ['-h', '--help', 'help'] {
		println(usage.join('\n'))
		exit(0)
	}
	vi := r.verbs.index(verb)
	if vi < 0 {
		family_die(r, 'unknown verb `${verb}` (${r.verbs.join(' | ')})')
	}
	// the grants are facts of the invocation; every other word is the def's
	mut allow_all := false
	mut allow_common := false
	mut caps := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	mut net_specs := []string{}
	mut rest := []string{}
	for a in args[1..] {
		if a == '--allow-all' {
			allow_all = true
		} else if a == '--allow-common' {
			allow_common = true
		} else if a.starts_with('--allow-') {
			tail := a['--allow-'.len..]
			cap_name := tail.all_before('=')
			if cap_name == '' {
				family_die(r, 'a grant names its capability: `${a}`')
			}
			refuse_unenforced_grant_scope('cx ${r.family}', a, cap_name, tail)
			if rr := opt_root(grant_scope_root(cap_name, tail, 'read')) {
				read_roots << rr
			}
			if wr := opt_root(grant_scope_root(cap_name, tail, 'write')) {
				write_roots << wr
			}
			caps << cap_name
			if cap_name == 'net' && tail.contains('=') {
				net_specs << tail.all_after('=')
			}
		} else {
			rest << a
		}
	}
	if allow_all {
		code.caps_set_all()
	} else if allow_common {
		code.caps_set_common()
	} else {
		code.caps_set_list(caps) or { family_die(r, err.msg()) }
		if net_specs.len > 0 {
			code.caps_set_net_hosts(net_specs)
		}
		grant_scope_install(read_roots, write_roots)
	}
	// the command line as one sequence argument (a trailing comma keeps one word a sequence)
	argv := if rest.len == 0 { '()' } else { '(' + rest.map(family_quote(it)).join(', ') + ',)' }
	program := "[?lib '${r.lib}' as=cxfamily]\n[\$cxfamily:${r.defs[vi]} ${argv}]"
	rendered := code.eval_code('', program, 'cx') or {
		eprintln('cx ${r.family} ${verb}: ${err}')
		exit(1)
	}
	out := rendered.trim_space()
	// an [err …] answer goes to stderr and exits 1 (§3.7.1); a root that names exit=1 or exit=2
	// (defects, a malformed input) exits so, its answer on stdout
	mut head := ''
	mut status := 0
	if doc := cx.parse(out) {
		// an answer that is one string (a --format=markdown page, a mermaid map) prints as its
		// text, not as the CX string literal that renders it (cli.md §3.13)
		if doc.elements.len == 1 && doc.elements[0].is_scalar_node() {
			v := doc.elements[0].scalar_value()
			if v.is_string() {
				text := v.string_value()
				print(if text.ends_with('\n') { text } else { text + '\n' })
				flush_stdout()
				exit(0)
			}
		}
		for n in doc.elements {
			if !n.is_element() {
				continue
			}
			e := n.element()
			head = e.name
			x := e.attr('exit')
			if x in ['1', '2'] {
				status = x.int()
			}
			break
		}
	}
	if head == 'err' {
		eprintln(out)
		exit(1)
	}
	println(out)
	exit(status)
}
