module main

import os
import cx
import cli
import code { grant_scope_install, grant_scope_root, opt_root, refuse_unenforced_grant_scope }
// The platform (Ring-2) module import is PROFILE-GATED (I4, #651/#516,
// spec §4): it lives in cmd/platform_verbs_d_cx_platform.v, compiled only
// under `-d cx_platform`. A cx built without the flag (the cli / embed
// profiles) carries no Ring-2 code — one binary name, profile-determined
// surface, cannot-serve by construction.

// Build-stamped version info. The values are injected at build time via V
// compile-time string defines (`-d cx_version=… -d cx_commit=…`), wired in
// vcx/Makefile. `cx_version` derives from the repo-root VERSION file (the single
// source of truth); commit/date/gc/vfork come from git + the build. Defaults
// apply only outside the Makefile (e.g. a bare `v run cmd/`) — a non-stamped
// dev build, hence the obviously-unreleased `0.0.0-dev`.
//
// `cx_release` (#979, RULED: CO-4) is the derived answer to "is this build the
// release VERSION names": `release` when the Makefile found HEAD at the
// annotated tag matching VERSION with a clean tree, `dev` otherwise. It shapes
// the headline only (cli.version_headline); the default is the honest one.
const version = $d('cx_version', '0.0.0-dev')
const cx_release = $d('cx_release', 'dev')
const cx_commit = $d('cx_commit', 'unknown')
// cx_core_commit (D91a, #1591 item K14): this repository's OWN HEAD
// (vcx/Makefile's CX_CORE_COMMIT), unconditional on where `commit` above was
// stamped from. `commit` names the tree the binary was built FROM — the
// front door's HEAD when a front door drives this Makefile, this checkout's
// own HEAD otherwise (CX_STAMP_ROOT) — so a front-door build needs its own
// line to still name the cx-core-code pin it built against.
const cx_core_commit = $d('cx_core_commit', 'unknown')
const cx_build_date = $d('cx_build_date', 'unknown')
const cx_gc = $d('cx_gc', 'unknown')
const cx_vfork = $d('cx_vfork', 'unknown')
// The V compiler BINARY that built this cx (cx-core-code#409): the first 12 hex
// of the `src` and `bin` lines of third_party/v/vstamp, or `none` when the tree
// had no stamp for the compiler in use (vcx/Makefile, CX_VSTAMP_SRC / _BIN).
const cx_vstamp_src = $d('cx_vstamp_src', 'none')
const cx_vstamp_bin = $d('cx_vstamp_bin', 'none')

// compiled_engines reports the DB engines compiled into THIS binary, probed
// from the `$if` build gates themselves (#520) — the same gates that select
// the engine in sql_open_impl / stdlib_dispatch, so the line can never drift
// from what the binary resolves. Scripts probe capability here instead of
// tripping CXER1100 (`cx -v | grep -q 'engines.*sqlite'`).
fn compiled_engines() string {
	mut e := []string{}
	$if cx_db_sqlite ? {
		e << 'sqlite'
	}
	$if cx_db_pg ? {
		e << 'postgres'
	}
	$if cx_db_mysql ? {
		e << 'mysql'
	}
	$if cx_db_redis ? {
		e << 'redis'
	}
	return if e.len == 0 { '(none)' } else { e.join(' ') }
}

// compiled_features reports the other optional gated backends compiled into
// this binary — the store substrates that, like the DB engines, are
// `-d`-gated because they link (or enable) something the bare build must not
// assume. (store-sqlite and sftp went with those store locations,
// cx-platform-store#144: the store carries neither backend.)
fn compiled_features() string {
	mut f := []string{}
	$if cxstore_columnar ? {
		f << 'store-columnar'
	}
	$if cx_arrow_files ? {
		f << 'arrow-files'
	}
	return if f.len == 0 { '(none)' } else { f.join(' ') }
}

#include "@DIR/cx_build_opt.h"

fn C.cx_build_optimized() int

// compiled_build answers whether THIS binary carries the shipped optimisation
// (the `cli` target's PROD_CFLAGS: -O2 -DNDEBUG), read from the C compiler's own
// macros, never from a define a recipe could forget (cx-private#1969, ruling
// FIX1969 (a): a timing fixture judges its bound only in an optimized build, and
// reads this line to know which build it runs in).
fn compiled_build() string {
	return if C.cx_build_optimized() == 1 { 'optimized' } else { 'unoptimized' }
}

// compiled_profile derives THIS binary's §4 profile from the build gates
// themselves (I4, #651/#516) — never from a free-text define, so the line
// cannot drift from what the artifact contains: `-d cx_platform` compiles
// the Ring-2 module in (platform); otherwise the local-effect pack gates
// decide cli (all packs) vs embed (all nine excluded) vs a custom cut.
fn compiled_profile() string {
	return code.build_profile()
}

// excluded_packs lists the Ring-1 local-effect packs compiled OUT of this
// binary (the §4 set + the sched/http-client closure), probed from the same
// `-d cx_no_pack_*` gates that exclude them. The probe is `code`'s, where the
// loader asks the same question of a `[?lib]` (cx-private#1813 §21) — one
// reading of the build, not a copy per reader.
fn excluded_packs() []string {
	return code.build_packs_off()
}

// profile_desc is the human line for `cx -v`: the profile name plus, for
// non-default compositions, the excluded pack list (pack membership is
// data, recorded in the build — spec §4).
fn profile_desc() string {
	p := compiled_profile()
	off := excluded_packs()
	if off.len == 0 {
		return p
	}
	return '${p} (packs off: ${off.join(' ')})'
}

// print_version emits expanded build/version info (profile, commit, core
// commit, build time, GC model, V-fork gitlink, compiled-in engines/features,
// optimized or not)
// — `cx --version` / `cx -v`.
// compiler_stamp is the compiler part of the `V fork` line.
fn compiler_stamp(src string, bin string) string {
	if src == 'none' || bin == 'none' {
		return 'compiler none'
	}
	return 'compiler src ${src} bin ${bin}'
}

fn print_version() {
	gc_desc := match cx_gc {
		'e' { 'e — Perceus RC front line + precise STW vgc backstop' }
		'vgc' { 'vgc — precise STW tracing collector' }
		'boehm' { 'boehm — conservative tracing collector' }
		else { cx_gc }
	}
	println(cli.version_headline(version, cx_release, cx_commit))
	println('  profile  ${profile_desc()}')
	println('  commit   ${cx_commit}')
	println('  core     ${cx_core_commit}')
	println('  built    ${cx_build_date}')
	println('  gc       ${gc_desc}')
	println('  V fork   ${cx_vfork} (${compiler_stamp(cx_vstamp_src, cx_vstamp_bin)})')
	println('  engines  ${compiled_engines()}')
	println('  features ${compiled_features()}')
	println('  build    ${compiled_build()}')
}

// ── The run / convert surface's flag namespace, in three tables ──────────────
//
// The parse loop in main() matches against exactly these (plus the grants,
// which derive from code.capability_names()), and exits 2 on everything else —
// so membership here IS what makes a token a cx flag. The post-FILE warning
// (#1424, RULED: OL-10) reads the same tables through cx_run_flag_names(),
// which is why a flag can never be accepted before FILE and unrecognised after
// it.
//
// run_mode_flags — the projections, spelled `--<name>`, whose whole effect is
// to select the render target of that name.
const run_mode_flags = ['ast', 'cx', 'xml', 'json', 'yaml', 'toml', 'md', 'csv', 'tsv', 'psv',
	'cxcol']

// run_switch_flags — the value-less flags; each one's effect is in the match
// arm below.
const run_switch_flags = ['--compact', '--lossless', '--allow-all', '--allow-common', '--probe',
	'--strict',
	'--manual-clock', '--plans']

// run_value_flags — the flags spelled `--name=VALUE`; given without a value
// they are the same usage error as an unknown flag.
const run_value_flags = ['--data', '--from', '--to', '--include-root']

// gap-264 (cx-private#1818 §45, cx-home/cx-examples#202; RULED: GAPS-1): the
// evaluator runs on a thread whose stack is code.cx_eval_stack_bytes (256 MiB),
// not on the process's main thread, whose stack is the exec-time rlimit (8 MiB
// on macOS and most Linux): non-tail cx recursion is real C-stack recursion
// (only tail calls trampoline, #60), and on 8 MiB the guard refused CXER0272
// near 350–400 frames of the simplest one where CPython admits 1000. The
// reservation is virtual — pages are committed as the recursion touches them —
// and the #319 guard arms per thread, so it measures the new stack and still
// refuses CXER0272 with ~1 MiB left. The spawn_stack attribute takes a literal;
// it is the same number as code.cx_eval_stack_bytes.
@[spawn_stack: 268435456]
fn cx_main_on_eval_stack() {
	cx_main()
}

fn C.pthread_main_np() int
fn C.pthread_get_stacksize_np(usize) usize

fn main() {
	$if wasm32_emcc ? {
		cx_main()
		return
	}
	// https://github.com/cx-home/cx-private/issues/2119 G2: the run's first
	// collection waits for CX_GC_START_MB (2) of allocation
	code.gc_start_floor()
	// cx-core-code#268: a `cx build` executable asked for the evaluation stack
	// at exec (LC_MAIN's stacksize, build_verb.v): its main thread already has
	// it, so the program runs here — no thread started and waited for (~50 us of
	// a built program's start-up on box-p). The guard sizes the main thread from
	// what was reserved (cx_stack_guard.c).
	$if macos {
		if C.pthread_main_np() == 1
			&& u64(C.pthread_get_stacksize_np(C.pthread_self())) >= u64(code.cx_eval_stack_bytes) {
			cx_main()
			return
		}
	}
	t := spawn cx_main_on_eval_stack()
	t.wait()
}

// cli_address_read — data's verbs read a FILE spelled as an address through
// io's resolver (cli.read_input_path; DESIGN-2125 §3.7), held as the caller.
fn cli_address_read(addr string) !string {
	return code.io_addr_fetch_caller_text(addr) or {
		return error(code.io_fail_line('read', addr, err))
	}
}

fn cx_main() {
	cli.set_address_reader(cli_address_read)
	mut args := os.args[1..].clone()
	// a `cx build` executable runs its payload: the recorded run flags, the
	// program as `-e`, then every argument it was started with (build_verb.v).
	// `OUT --version` alone names the program and the cx head that built it
	// (RULED: S2A-1934); with any other argument beside it, --version is the
	// program's.
	t_payload := code.start_trace_t()
	if ep := embedded_program() {
		code.start_trace_mark('payload read', '', t_payload)
		code.set_built_executable()
		if os.args.len == 2 && os.args[1] == '--version' {
			print_embedded_version(ep)
			exit(0)
		}
		g_embedded_argv0 = os.args[0]
		// the program already parsed (cx-core-code#179 piece 3): its run reads
		// the decoded program, not the text; an image that does not decode
		// leaves the text to be parsed as before
		if ep.image.len > 0 {
			t_image := code.start_trace_t()
			code.set_payload_program(ep.source, ep.image) or {}
			code.start_trace_mark('program-image decode', '', t_image)
		}
		// the program's own modules, carried in the payload (cx-private#1951)
		if ep.modules.len > 0 {
			code.set_bundled_modules(ep.modules)
		}
		// DIVERGE-1 (cx-private#1958): the capability grants OUT is started with ahead of its
		// own arguments (--allow-*, the --probe preset) are taken here, after the recorded
		// ones, exactly as `cx --allow-read PROG.cx` takes them — the walker takes grants
		// at run time, so a built program does too; the recorded flags are its defaults,
		// not a ceiling. A leading `--` ends them and is dropped; everything after the
		// grants reaches the program's argv. A misspelled grant is the walker's refusal.
		lead, rest := embedded_run_grants(os.args[1..])
		mut eargs := ep.flags.clone()
		eargs << lead
		eargs << '-e'
		eargs << ep.source
		eargs << rest
		args = eargs.clone()
	} else if mfile := os.getenv_opt('CX_BUILD_MODULES') {
		// `cx build --native`'s training run (build_verb.v build_native_train):
		// PROG runs as OUT will, its [?lib] closure the modules the build read
		// and carries — the payload's modules section in this file — not the
		// files on disk, so a program's own modules are not a file read here
		// either (cx-private#1934)
		mb := os.read_bytes(mfile) or {
			eprintln('cx: CX_BUILD_MODULES=${mfile}: ${err.msg()}')
			exit(1)
		}
		m := read_modules(mb) or {
			eprintln('cx: CX_BUILD_MODULES=${mfile}: not a modules section')
			exit(1)
		}
		if m.len > 0 {
			code.set_bundled_modules(m)
		}
	}
	// No args: print usage when stdin is a TTY (interactive), but fall
	// through to the default program reading when stdin is piped — `echo
	// '[+ 1 2]' | cx` evaluates stdin (spec/03-approved/core/code.md §1.3: stdin EVALUATES).
	if args.len == 0 && os.is_atty(0) != 0 {
		print_usage_and_exit(1)
	}

	if args.len > 0 {
		if args[0] == '-v' || args[0] == '--version' {
			print_version()
			exit(0)
		}
		if args[0] == '-h' || args[0] == '--help' {
			print_usage_and_exit(0)
		}

		// `cx --migrate-namespace (REGISTRY | --retired) [-w] FILE…` (#1427,
		// RULED: 1427-b, 1427-i; RS-4) — the one-time cutover of the Ring-2 modules out
		// of `cx-stdlib/` and into `cx-platform/`, plus the `http` split.
		// A top-level flag rather than a subcommand because it is a sweep
		// over the tree, not a verb on a resource, and because it must run
		// against a registry that names the rings — never against a list
		// written into the tool. Idempotent: a second run is a no-op.
		// The sweep is filled beside the verb table (g_migrate_namespace,
		// build_verb.v): an executable runs its payload as `-e`, so its argv[0]
		// here is never this flag, and its empty fill links none of the sweep.
		if args[0] == '--migrate-namespace' && !isnil(g_migrate_namespace) {
			g_migrate_namespace(args[1..])
			return
		}

		// ── Subcommand dispatch — driven by the ONE registry (#417) ───────────
		// `g_subcommands` (build_subcommands) is the single source of truth: the
		// same table drives this dispatch, the `cx --help` catalog, and every
		// per-subcommand `cx <name> --help`. A subcommand cannot exist
		// without being documented, and help can never drift from dispatch.
		for sc in g_subcommands {
			if args[0] == sc.name {
				rest := args[1..]
				// Uniform -h/--help for EVERY subcommand: print the
				// registered usage on stdout and exit 0 — no handler
				// treats `--help` as a filename or unknown flag again.
				if '--help' in rest || '-h' in rest {
					print_subcommand_help(sc)
					exit(0)
				}
				sc.run(rest)
				return
			}
		}
		// Platform verb words in a non-platform profile refuse BY NAME —
		// never file-argument fall-through (I4; the #426 lesson).
		$if !cx_platform ? {
			if args[0] in absent_platform_verbs {
				profile_refusal('`cx ${args[0]}`')
			}
		}
		// A verb-shaped argv[0] that is neither a registered subcommand nor
		// an existing file is a MISTYPED VERB, not a program path — name it
		// and point at the catalog (#970). Before this, `cx store-token`
		// fell through to the run surface and reported `error reading file
		// store-token: failed to open file "store-token"`, which reads as a
		// broken install rather than as "no such subcommand".
		//
		// The discriminator is FILE EXISTENCE, never name shape: the run
		// surface is `cx RESOURCE` and a resource needs no extension, so an
		// extensionless file that EXISTS still runs. Only a token that
		// resolves to nothing gets the verb reading.
		if !args[0].starts_with('-') && is_verb_shaped(args[0]) && !os.exists(args[0]) {
			// RULED: CO-6 — a RETIRED verb word names its own retirement,
			// never "unknown" (the #426 lesson applied to retirement): the
			// reader typing a verb every older document taught deserves the
			// what-replaced-it answer, not a shrug. File existence still
			// decides first — an existing file by the same name runs.
			if args[0] in retired_verbs {
				eprintln('cx: `${args[0]}` is retired — ${retired_verbs[args[0]]}')
				eprintln('run `cx --help` for the current subcommand catalog')
				exit(2)
			}
			eprintln('cx: unknown subcommand `${args[0]}` (and no file by that name)')
			eprintln('run `cx --help` for the subcommand catalog')
			exit(2)
		}
		// No subcommand matched: fall through to the default program /
		// convert readings below (legacy --flag form).
	}

	// ── Bare run / convert surface: ONE strict argv pass (#415, #926) ────────
	// The surface is `cx [cx-flags] RESOURCE [program-args...]` (RULED:
	// PYE-2 — the interpreter convention: python/node/ruby). BEFORE the
	// resource, every argument is either a recognised flag, a recognised
	// flag-with-value, `-e EXPR`, or `-` (program from stdin); anything
	// else that starts with `-` is a hard usage error (exit 2) per
	// spec/03-approved/misc/cli.md §3.7 — the pre-#415 surface silently swallowed
	// unknown flags (`--data=…` no-op'd with rc=0), which is how four
	// flagship example tours ran empty for a whole release.
	//
	// AT the resource, flag parsing STOPS: everything after it is the
	// program's argv, delivered verbatim via $env:argv as
	// [resource, ...program-args] (sys.argv shape — env.md §3.2). There is
	// no `--` separator and no passthrough flag; a cx flag placed after
	// the resource is a program argument, not a cx flag. This makes
	// `cx tool.cx a b` and shebang `./tool.cx a b` identical by
	// construction (the kernel hands cx exactly `tool.cx a b`).
	//
	// Program sources mirror `cx eval`'s (the never-`cx eval` rule):
	//   cx FILE [args] — program from FILE            (argv[0] = FILE)
	//   cx - [args]    — program from stdin (explicit; argv[0] = 'stdin')
	//   cx -e EXPR [args] — inline program EXPR       (argv[0] = '-e')
	//   echo P | cx    — program from stdin (pipe; the no-input
	//                    fall-through; argv[0] = 'stdin', no args)
	mut input := ''
	mut input_file := ''
	mut got_input := false
	mut stdin_program := false
	mut mode := ''
	mut compact := false
	mut lossless := false
	mut explicit_from := false
	mut from_fmt := 'cx'
	mut to_fmt := 'cx'
	mut include_root := ''
	// Separate data input (spec/03-approved/core/code.md §1.3): `--data=FILE|-` is loaded via
	// the DATA reading and bound as $doc / $input before evaluation; the
	// caller-supplied input WINS over the program's own data roots.
	mut data_file := ''
	mut data_given := false
	// Capability grants for the default program reading (deny-by-default,
	// matching `cx eval` — spec/03-approved/core/security.md §3). `--allow-all` opts out;
	// `--allow-common` grants the common working set WITHOUT `secret-reveal`
	// (the grant the docs can recommend — #833); `--allow-<cap>` grants one
	// capability.
	mut allow_all := false
	mut allow_common := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	// read/write path ROOTS (RULED: 1061-a): repeatable, several union, a
	// bare grant records none and stays unscoped.
	mut read_roots := []string{}
	mut write_roots := []string{}
	// Program argv (PYE-2): argv[0] names the resource ('-e' / 'stdin'
	// for the sourceless launch modes), prog_args is everything after it.
	mut prog_argv0 := ''
	mut prog_args := []string{}
	mut i := 0
	for i < args.len {
		arg := args[i]
		if arg == '-e' || arg == '--expression' {
			if i + 1 >= args.len {
				eprintln('cx ${arg}: missing expression argument')
				exit(2)
			}
			input = args[i + 1]
			got_input = true
			prog_argv0 = if g_embedded_argv0 != '' { g_embedded_argv0 } else { '-e' }
			prog_args = args[i + 2..].clone()
			break
		}
		if arg == '-' {
			stdin_program = true
			got_input = true
			prog_argv0 = 'stdin'
			prog_args = args[i + 1..].clone()
			break
		}
		if arg == '-h' || arg == '--help' {
			print_usage_and_exit(0)
		}
		if arg == '-v' || arg == '--version' {
			print_version()
			exit(0)
		}
		if !arg.starts_with('-') {
			// #1530 (RULED: TRAP-1) — a SUBCOMMAND word in the resource
			// position, after run flags, is a usage error (exit 2), never a
			// filename. `cx --allow-read code-diagram F` used to read a file
			// literally named `code-diagram`, fail to open it, and exit 1:
			// the caller's real mistake (flags bind before the RESOURCE, and
			// a subcommand is not a resource — cli.md §1) was reported as a
			// missing file, which is how a gate row greps an empty output and
			// passes. argv[0] already gets this reading a few dozen lines
			// above ("unknown subcommand … and no file by that name"); this
			// is the same discriminator applied where run flags precede the
			// token, and it uses the same one: FILE EXISTENCE decides, so
			// `cx --allow-read ./code-diagram` still runs a real file of that
			// name by path.
			if is_registered_subcommand_word(arg) && !os.exists(arg) {
				eprintln('cx: `${arg}` is a subcommand, not a program file — the subcommand word comes FIRST')
				eprintln('write: cx ${arg} [ARGS]   (the run surface is `cx [FLAGS] FILE [ARGS]`; flags bind before FILE)')
				eprintln('run `cx ${arg} --help` for its arguments, or `cx --help` for the catalog')
				exit(2)
			}
			input_file = arg
			got_input = true
			prog_argv0 = arg
			prog_args = args[i + 1..].clone()
			break
		}
		// Flag namespace — a closed set, held in the three tables above
		// (run_mode_flags / run_switch_flags / run_value_flags) plus the
		// derived grants; unknown names are hard errors.
		flag_name := arg.all_before('=')
		if arg.len > 2 && arg.starts_with('--') && arg[2..] in run_mode_flags {
			mode = arg[2..]
		}
		else if arg in run_switch_flags {
			match arg {
				'--compact' { compact = true }
				'--lossless' { lossless = true }
				'--allow-all' { allow_all = true }
				'--allow-common' { allow_common = true }
				'--probe' {
					// The ONE grant preset (RULED: CXF-6, #1522): read the
					// working tree and the clock, nothing else. It EXPANDS
					// here, on the command line, into grants the caller could
					// have typed — `--allow-read=. --allow-clock` — so nothing
					// is granted implicitly and a probe that writes or reaches
					// the network refuses with the ordinary CXER0271. The root
					// is `.`, canonicalized against the working directory when
					// the grant is installed, so it IS the working tree and a
					// later chdir cannot widen it.
					allow_caps << 'read'
					allow_caps << 'clock'
					read_roots << '.'
				}
				'--strict' {
					// The §12.7 strict dial (stream 16 W5): declared ::T /
					// [returns T] annotations ENFORCE for this run.
					code.set_strict_mode_cli(true)
				}
				'--plans' {
					// cx-private#1957 §5.8 (cli.md): every plan record of the run to
					// STDERR as its comprehension finishes; the result is unchanged
					code.plan_report_set_stderr(true)
				}
				'--manual-clock' {
					// sched.md §3.3's loop-construction selector, on the CLI
					// (RULED: 1358-b). The production clock is :wall, so a
					// [$sched:test-clock-advance] — the shape every sched
					// fixture body is written in — answers CXER4970 under a
					// plain `cx FILE`. This flag runs that body under the
					// deterministic clock instead. It is process-wide and set
					// before evaluation; no CX verb flips the mode, which is
					// §3.3's prohibition.
					$if !cx_no_pack_sched ? {
						code.sched_set_manual_clock(true)
					}
				}
				else {}
			}
		}
		else if arg.starts_with('--allow-') {
			rest_cap := arg['--allow-'.len..]
			cap_name := rest_cap.all_before('=')
			// A misspelled grant is an unknown flag, never a silent
			// no-grant (spec/03-approved/misc/cli.md §3.7).
			if cap_name == '' || cap_name !in code.capability_names() {
				mut grant_flags := code.capability_names().map('--allow-' + it)
				grant_flags << '--allow-common'
				grant_flags << '--allow-all'
				eprintln('cx: unknown flag ${arg}')
				eprintln('accepted capability grants: ${grant_flags.join(' ')}')
				eprintln('run `cx --help` for the full flag set')
				exit(2)
			}
			// A scope suffix the engine cannot ENFORCE refuses here, before
			// the resource is read (#1059) — accepting it would grant the
			// BLANKET capability while looking like a narrowing.
			refuse_unenforced_grant_scope('cx', arg, cap_name, rest_cap)
			allow_caps << cap_name
			if cap_name == 'net' && rest_cap.contains('=') { net_specs << rest_cap.all_after('=') }
			if r := opt_root(grant_scope_root(cap_name, rest_cap, 'read')) { read_roots << r }
			if w := opt_root(grant_scope_root(cap_name, rest_cap, 'write')) { write_roots << w }
		}
		else if flag_name in run_value_flags {
			if !arg.contains('=') {
				eprintln('cx: ${arg} requires a value (use ${arg}=…)')
				exit(2)
			}
			value := arg.all_after_first('=')
			match flag_name {
				'--from' {
					from_fmt = value
					explicit_from = true
				}
				'--to' {
					to_fmt = value
				}
				'--include-root' {
					include_root = value
				}
				'--data' {
					data_file = value
					data_given = true
					if data_file == '' {
						eprintln('cx: --data requires a value (use --data=FILE, or --data=- for stdin)')
						exit(2)
					}
				}
				else {}
			}
		}
		else {
			eprintln('cx: unknown flag ${arg}')
			eprintln('run `cx --help` for the accepted run / convert flag set')
			exit(2)
		}
		i++
	}

	// Install the program argv (PYE-2/PYE-3): [resource, ...program-args],
	// the vector $env:argv returns and $env:parse-args parses — UNGATED
	// (the caller exercised the authority by typing the args; only
	// $env:var, ambient process state, needs --allow-env). The pipe
	// fall-through (`echo P | cx`) has no resource token: argv[0] is the
	// 'stdin' placeholder and there are no program args.
	if prog_argv0 == '' {
		prog_argv0 = 'stdin'
	}
	mut program_argv := [prog_argv0]
	program_argv << prog_args
	code.set_program_argv(program_argv)
	// cx-private#1978: nothing in a program run reads the out-effects witness
	// trace (the conformance grader does, in its own process), so it is not kept
	code.effects_trace_disable()

	// Resolve the program source. Stdin is read at most once here; the
	// `--data=-` lane below guards against a double-read.
	mut program_reads_stdin := false
	// an address as the input FILE (DESIGN-2125 §3.7) is read once the surface
	// is known, below: a data document on the convert surface reads through
	// io's resolver; a program is never loaded from an address
	addr_input := input_file != '' && !stdin_program && code.io_is_address(input_file)
	if addr_input && include_root != '' {
		eprintln('cx: --include-root does not combine with an address input (${input_file})')
		exit(2)
	}
	if stdin_program {
		input = os.get_raw_lines_joined()
		program_reads_stdin = true
	} else if addr_input {
		input = ''
	} else if input_file != '' {
		input = os.read_file(input_file) or {
			eprintln('error reading file ${input_file}: ${err}')
			exit(1)
		}
		// code.md §12.1 (cx-private#1604): a path-form [?lib] in the program
		// resolves against the program file's directory, never the caller's
		// working directory.
		code.set_program_dir(os.dir(os.real_path(input_file)))
	} else if !got_input {
		// Pipe fall-through: `echo P | cx [flags]`. A flags-only TTY
		// invocation gets the usage nudge instead of hanging on stdin.
		if os.is_atty(0) != 0 {
			print_usage_and_exit(1)
		}
		input = os.get_raw_lines_joined()
		program_reads_stdin = true
	}

	// When --include-root is supplied, resolve `[?cx include=…]`
	// directives in the input before format conversion. Done by
	// pre-parsing through the include resolver and re-emitting as
	// CX text, which the downstream pipeline then re-parses normally.
	// One extra round-trip in exchange for not duplicating every
	// to_* entry point.
	if include_root != '' && from_fmt == 'cx' {
		// security.md §2's read row: the --include-root pass READS the
		// included files, so it needs the read grant like any read
		// (deny-by-default; cx-core-code#37's STREAM-1 reading reversed).
		read_granted := allow_all || (allow_common && 'read' in code.common_capability_names())
			|| 'read' in allow_caps
		if !read_granted {
			eprintln('error: cx-err:CXER0271: E_CAP_DENIED: read capability required for --include-root=${include_root} ([?cx include] reads the included files); none granted (grant via --allow-read)')
			exit(1)
		}
		input = cli.resolve_includes_text(input, include_root) or {
			eprintln('error resolving includes: ${err}')
			exit(1)
		}
	}

	// Auto-detect input format from file extension if not explicit
	if !explicit_from && input_file.len > 0 {
		if input_file.ends_with('.xml') { from_fmt = 'xml' }
		else if input_file.ends_with('.json') { from_fmt = 'json' }
		else if input_file.ends_with('.yaml') || input_file.ends_with('.yml') { from_fmt = 'yaml' }
		else if input_file.ends_with('.toml') { from_fmt = 'toml' }
		else if input_file.ends_with('.md') { from_fmt = 'md' }
	}

	if mode.len == 0 { mode = to_fmt }

	// #416/#444 lossless-lane enforcement — shared with the data-profile
	// binary; rationale lives at cli.check_lossless.
	if lossless {
		cli.check_lossless(mode)
	}

	// ── CLI DEFAULT = the program reading (spec/03-approved/core/code.md §1.3, D-A1) ──────────
	// A bare CX resource EVALUATES: `cx <file|->` ≡ `cx eval <file|->`. The
	// result is rendered per the requested target; the default is canonical
	// CX, and --xml/--json/--yaml/--csv/--tsv/--to render the RESULT. A pure
	// data document evaluates to itself, so this is a no-op there.
	//
	// An EXPLICIT --from=… selects the CONVERT pipeline (the data reading),
	// per the ruling's "--from=/convert" surface — the escape hatch for the
	// lossless CX⇄XML/JSON bijection and for ingesting foreign formats
	// (`cx --from=cx --to=xml d.cx` converts; `cx --xml d.cx` evaluates).
	// Auto-detected non-CX inputs (.xml/.json/…) also stay on convert.
	// Structural/inspection modes the result-renderer doesn't cover
	// (ast/cxcol/toml/psv, and --compact) also stay on the data path.
	eval_targets := ['cx', 'xml', 'json', 'yaml', 'csv', 'tsv']
	run_surface := from_fmt == 'cx' && !explicit_from && !compact && !lossless
		&& mode in eval_targets

	if addr_input {
		if run_surface {
			eprintln('error reading file ${input_file}: a program is not loaded from an address (remote code is out of scope, io.md "Addresses"); a data document converts with --from=FMT, or reads as --data=${input_file}')
			exit(1)
		}
		input = code.io_addr_fetch_caller_text(input_file) or {
			eprintln('error reading file ${input_file}: ${code.io_fail_line('read', input_file, err)}')
			exit(1)
		}
	}

	// Trailing arguments belong to the PROGRAM (PYE-2) — and the convert
	// surface has no program to receive them. Refuse loudly (#415: nothing
	// on the surface may swallow argv): `cx data.json --to=xml` used to
	// convert; silently ignoring the now-trailing `--to=xml` would emit the
	// default format as if it were the asked-for one.
	if !run_surface && prog_args.len > 0 {
		eprintln('cx: unexpected argument(s) after the input FILE on the convert surface: ${prog_args.join(' ')}')
		eprintln('program arguments exist on the run surface only; convert flags bind BEFORE the FILE (spec/03-approved/misc/cli.md §3.7)')
		exit(2)
	}

	// ── Separate data input, `--data=FILE|-` (#415; spec/03-approved/misc/cli.md §3.7) ──
	// Run-surface only: on the convert pipeline there is no evaluation and
	// hence no $doc to bind, so the combination is a usage error rather than
	// a silent no-op. The input is loaded via the DATA reading (respecting
	// --include-root) and handed to the same eval_code seam `cx eval` uses:
	// it binds $doc / $input, and per spec/03-approved/core/code.md §1.3 the caller-supplied
	// input WINS — the program's own data roots never rebind it.
	mut data_input := ''
	if data_given {
		if !run_surface {
			eprintln('cx: --data applies to the run surface only; it cannot combine with --from/--compact/--lossless or the structural projections (--ast/--toml/--md/--psv/--cxcol)')
			exit(2)
		}
		if data_file == '-' {
			if program_reads_stdin {
				eprintln('cx: the program and --data=- cannot both read stdin')
				exit(2)
			}
			data_input = os.get_raw_lines_joined()
		} else if code.io_is_address(data_file) {
			// an address reads through io's resolver (DESIGN-2125 §3.7): the
			// caller typed it, as the local read below
			data_input = code.io_addr_fetch_caller_text(data_file) or {
				eprintln('cx: error reading --data ${data_file}: ${code.io_fail_line('read', data_file, err)}')
				exit(1)
			}
		} else {
			data_input = os.read_file(data_file) or {
				eprintln('cx: error reading --data file ${data_file}: ${err}')
				exit(1)
			}
		}
		if include_root != '' {
			data_input = cli.resolve_includes_text(data_input, include_root) or {
				eprintln('error resolving includes in --data input: ${err}')
				exit(1)
			}
		}
	}

	if run_surface {
		// #1424 (RULED: OL-10): a post-FILE token spelled like a cx flag is
		// the PROGRAM's argv — say so once on stderr, before the program
		// runs, unless the program's own [argspec] declares it. argv and the
		// exit status are untouched (post_file_flags.v).
		if input_file != '' && prog_args.len > 0 {
			warn_post_file_cx_flags(prog_args, input)
		}
		// Install the capability set before eval (deny-by-default).
		// `--allow-all` wins when both broad grants are given: it is the
		// strict superset, so the combination is not ambiguous.
		if allow_all {
			code.caps_set_all()
		} else if allow_common {
			code.caps_set_common()
		} else {
			code.caps_set_list(allow_caps) or {
				eprintln('cx: ${err.msg()}')
				exit(2)
			}
			if net_specs.len > 0 {
				code.caps_set_net_hosts(net_specs)
			}
			grant_scope_install(read_roots, write_roots)
		}
		// #822: streams incrementally where the shape allows; identical
		// bytes either way. See eval_and_print (eval.v) for the memory
		// measurement and the partial-output-on-error trade.
		eval_and_print(data_input, input, mode, 'error')
		return
	}

	// --from/--to convert pipeline — shared with the data-profile binary
	// (vcx/cli, I2): registry lookup + compose (codec.md §6) plus the
	// structural projections; see cli.convert_and_print.
	cli.convert_and_print(input, from_fmt, mode, compact, lossless)
}

// ── Subcommand handlers ──────────────────────────────────────────────────────

// run_migrate_namespace — `cx --migrate-namespace (REGISTRY | --retired)
// [-w] FILE…` (#1427, RULED: 1427-b, 1427-i; RS-4). The rename set is DERIVED
// from the registry argument (registry/modules.cxd), which is where a module's
// ring is declared, so this tool and `make placement-gate` can never disagree
// about which module is Ring 2.
//
// `--retired` in place of the registry runs the RETIRED pass alone (RULED:
// RS-4): every `[?lib]` literal and document `ns=` naming a resolver this
// binary refuses is rewritten to the spelling its refusal names, from the
// loader's own table — no registry file, so a component repository runs it on
// its own tree at its pin bump with nothing but the released binary (RS-8).
// A registry run carries the retired pass too.
//
// File kinds route the way the #110 precedent routes them: a `.cx` program
// gets the fail-closed parse oracle, `.cxd` fixture documents and `.md`
// pages are rewritten island-and-fence-wide without one (their own steps
// are the backstop), and a `.v` file gets the fixed-string PATH TOKEN pass
// — the token inside a V string literal is a path, not CX syntax, and no
// CX parse is pretended over it.
//
// `-w` writes changed files in place and prints ONE LINE PER RETIRED SITE
// (`FILE:LINE: [?lib] OLD -> NEW`), `migrated: FILE` for a file only the
// registry passes changed, and the census; a run that changes nothing says so
// (`0/N file(s) changed -- nothing to migrate`), which is how a second run
// proves the first idempotent. Without `-w` the result prints to stdout
// (single file only), exactly as `cx fmt --migrate-predicates` does.
fn run_migrate_namespace(args []string) {
	usage := 'Usage: cx --migrate-namespace (REGISTRY | --retired) [-w] FILE...   (-w required for multiple files)'
	if args.len == 0 {
		eprintln(usage)
		exit(2)
	}
	plan := if args[0] == '--retired' {
		code.ns_plan_retired()
	} else {
		reg_path := args[0]
		reg_src := os.read_file(reg_path) or {
			eprintln('cx --migrate-namespace: ${reg_path}: ${err}')
			exit(1)
		}
		code.ns_plan_from_registry(reg_src) or {
			eprintln('cx --migrate-namespace: ${err}')
			exit(1)
		}
	}
	mut write := false
	mut files := []string{}
	for a in args[1..] {
		if a == '-w' {
			write = true
		} else {
			files << a
		}
	}
	if files.len == 0 || (!write && files.len != 1) {
		eprintln(usage)
		exit(2)
	}
	mut changed := 0
	mut nsites := 0
	for f in files {
		src := os.read_file(f) or {
			eprintln('cx --migrate-namespace: ${f}: ${err}')
			exit(1)
		}
		kind := if f.ends_with('.v') {
			'v'
		} else if f.ends_with('.cx') {
			'cx'
		} else {
			'doc'
		}
		out := match kind {
			'v' {
				code.migrate_namespace_v(src, plan) or {
					eprintln('cx --migrate-namespace: ${f}: ${err}')
					exit(1)
				}
			}
			'cx' {
				code.migrate_namespace(src, plan) or {
					eprintln('cx --migrate-namespace: ${f}: ${err}')
					exit(1)
				}
			}
			else {
				code.migrate_namespace_doc(src, plan) or {
					eprintln('cx --migrate-namespace: ${f}: ${err}')
					exit(1)
				}
			}
		}
		if write {
			if out != src {
				os.write_file(f, out) or {
					eprintln('cx --migrate-namespace: ${f}: ${err}')
					exit(1)
				}
				changed++
				sites := code.migrate_retired_sites(src, plan, kind)
				for st in sites {
					println('${f}:${st.line}: ${st.kind} ${st.old} -> ${st.new}')
				}
				nsites += sites.len
				if sites.len == 0 {
					println('migrated: ${f}')
				}
			}
		} else {
			print(out)
		}
	}
	if write {
		if changed == 0 {
			println('0/${files.len} file(s) changed -- nothing to migrate')
		} else {
			println('${changed}/${files.len} file(s) changed, ${nsites} retired-name site(s)')
		}
	}
}

fn run_fmt(args []string) {
	// `--migrate-predicates` (#110): the predicate-surface cutover sweep.
	// Character-anchored parser-based rewrite (never regex), fail-closed per
	// file via the program-parse oracle in code.migrate_predicates. Same
	// file-kind routing as --collapse-lets: .cxd fixtures and .md fences are
	// island-aware. `-w` writes changed files in place.
	if '--migrate-predicates' in args {
		mut write := false
		mut files := []string{}
		for a in args {
			if a == '--migrate-predicates' {
				continue
			} else if a == '-w' {
				write = true
			} else {
				files << a
			}
		}
		if files.len == 0 || (!write && files.len != 1) {
			eprintln('Usage: cx fmt --migrate-predicates [-w] FILE...   (-w required for multiple files)')
			exit(2)
		}
		mut changed := 0
		for f in files {
			src := os.read_file(f) or {
				eprintln('cx fmt: ${f}: ${err}')
				exit(1)
			}
			out := if f.ends_with('.cxd') {
				code.migrate_predicates_cxd(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			} else if f.ends_with('.md') {
				code.migrate_predicates_md(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			} else {
				code.migrate_predicates(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			}
			if write {
				if out != src {
					os.write_file(f, out) or {
						eprintln('cx fmt: ${f}: ${err}')
						exit(1)
					}
					changed++
					println('migrated: ${f}')
				}
			} else {
				print(out)
			}
		}
		if write {
			println('${changed}/${files.len} file(s) changed')
		}
		return
	}
	// `--collapse-lets` (#361): the cascading-let idiom sweep. Token-anchored
	// parser-based rewrite (never regex), fail-closed per file via the
	// canonical-form oracle in code.collapse_nested_lets. `.cxd` fixture
	// documents are handled raw-block-aware: only `[in-cx [#…#]]` program
	// islands are rewritten, expected outputs stay byte-identical. `-w`
	// writes changed files in place; without it the result prints to stdout
	// (single file only).
	if '--collapse-lets' in args {
		mut write := false
		mut files := []string{}
		for a in args {
			if a == '--collapse-lets' {
				continue
			} else if a == '-w' {
				write = true
			} else {
				files << a
			}
		}
		if files.len == 0 || (!write && files.len != 1) {
			eprintln('Usage: cx fmt --collapse-lets [-w] FILE...   (-w required for multiple files)')
			exit(2)
		}
		mut changed := 0
		for f in files {
			src := os.read_file(f) or {
				eprintln('cx fmt: ${f}: ${err}')
				exit(1)
			}
			out := if f.ends_with('.cxd') {
				code.collapse_nested_lets_cxd(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			} else if f.ends_with('.md') {
				code.collapse_nested_lets_md(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			} else {
				code.collapse_nested_lets(src) or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			}
			if write {
				if out != src {
					os.write_file(f, out) or {
						eprintln('cx fmt: ${f}: ${err}')
						exit(1)
					}
					changed++
					println('collapsed: ${f}')
				}
			} else {
				print(out)
			}
		}
		if write {
			println('${changed}/${files.len} file(s) changed')
		}
		return
	}
	// `--code` (cx-private#1813 §26, RULED: GAPS-1): the layout-preserving
	// code mode for `.cx` programs — the author's line breaks kept, indentation
	// by form, closers glued, blank lines kept (a run collapsed), lines wider
	// than 80 broken; fail-closed on a result that would not read as the same
	// program (cx.fmt_program_code, cx-core-data program_fmt.v). The default
	// stays the canonical profile (formatting.md §3; RULED: 1058-T1.2).
	if '--code' in args {
		run_fmt_code(args)
		return
	}
	// The plain `cx fmt [FILE]` lane is SHARED with the data-profile binary
	// (vcx/cli, I2) — RULED: CR-7/CR-9. Only the two migration sweeps above
	// are monolith-only, because only they reach Ring-1 `code`.
	cli.run_fmt(args)
}

// run_fmt_code is `cx fmt --code [-w] [FILE...]`: stdin when no FILE, `-w`
// writes changed files in place (required for several FILEs). Exit 1 when a
// file is refused (it is left unchanged), 2 on usage.
fn run_fmt_code(args []string) {
	mut write := false
	mut files := []string{}
	for a in args {
		if a == '--code' {
			continue
		} else if a == '-w' {
			write = true
		} else if a.starts_with('-') && a != '-' {
			eprintln("cx fmt --code: unknown flag '${a}'")
			eprintln('Usage: cx fmt --code [-w] [FILE...]   (-w required for multiple files)')
			exit(2)
		} else {
			files << a
		}
	}
	if (write && files.len == 0) || (!write && files.len > 1) {
		eprintln('Usage: cx fmt --code [-w] [FILE...]   (-w required for multiple files)')
		exit(2)
	}
	if files.len == 0 {
		files << '-'
	}
	mut failed := false
	for f in files {
		src := if f == '-' {
			os.get_raw_lines_joined()
		} else {
			os.read_file(f) or {
				eprintln('cx fmt: ${f}: ${err}')
				exit(1)
			}
		}
		out := cx.fmt_program_code(src) or {
			eprintln('${f}: ${err.msg()}')
			failed = true
			continue
		}
		if write {
			if out + '\n' != src {
				os.write_file(f, out + '\n') or {
					eprintln('cx fmt: ${f}: ${err}')
					exit(1)
				}
			}
		} else {
			println(out)
		}
	}
	if failed {
		exit(1)
	}
}

// run_canonical / run_hash / run_eq / run_diff / run_validate moved to the
// shared Ring-0 verb layer (vcx/cli, I2) — the data-profile binary
// dispatches the same implementations.

// run_lint / discover_cxlint_config / run_code_tree moved to the shared
// Ring-0 verb layer (vcx/cli, I2) — RULED: CR-7. Both binaries dispatch the
// same implementations, so the I2 extraction gate can compare them
// byte-for-byte. `cx fmt`'s plain lane went the same way (CR-9); only the
// two migration sweeps, which reach Ring-1 `code`, stayed in this file.
//
// `cx lint` is dispatched through `cli.run_lint_with` and THIS binary's module
// source (RULED: LINTB-1): CX-L011 reads an import's public members, and the
// bundled `cx-stdlib/*` / `cx-platform/*` modules are bytes only a binary with
// the language carries — the shape D56a gave `cx corpus` (the data profile
// hands `NoEvaluator`, this one its program lane). A program with no `[?lib]`,
// or with file-path imports only, lints byte-for-byte alike in both.
fn lint_module_source(resolver string, base_dir string) ?string {
	if s := code.bundled_stdlib_source(resolver) {
		return s
	}
	return cli.lint_file_module_source(resolver, base_dir)
}

fn run_lint_resolving(args []string) {
	cli.run_lint_with(args, lint_module_source)
}


// ── CLI subcommand registry (#417) ───────────────────────────────────────────
//
// ONE table drives BOTH the dispatch in main() and every help surface: the
// `cx --help` catalog is generated from `name` + `summary`, and
// `cx <name> --help` prints `help` verbatim. Adding a subcommand here is the
// only way to make it dispatchable, so the help can never drift from the
// real surface again. ALL subcommands are documented — none are internal
// (`eval` is a documented alias of the default run action; the docs-src
// 08-tooling catalog mirrors this list).

struct SubcommandSpec {
	name    string
	summary string   // one-liner for the `cx --help` catalog
	help    []string // `cx <name> --help` body; first line is `Usage: cx <name> …`
	run     fn ([]string) @[required]
}

fn build_subcommands() []SubcommandSpec {
	mut list := [
		SubcommandSpec{
			name:    'fmt'
			summary: 'Lossless canonical formatter (preserves comments/anchors).'
			help:    [
				'Usage: cx fmt [FILE]',
				'       cx fmt --data [FILE]',
				'       cx fmt --migrate-predicates [-w] FILE...',
				'       cx fmt --collapse-lets [-w] FILE...',
				'       cx fmt --code [-w] [FILE...]',
				'',
				'Lossless canonical formatter: preserves comments, anchors, and the data',
				'itself; normalizes whitespace, quoting and LAYOUT — the `canonical` profile',
				'is indent=2 / max-width=80 (formatting.md §2), so a form too wide to fit is',
				'broken across lines. Reads FILE, or stdin if absent.',
				'',
				'--data declares the file a DATA document (RULED: 1451-b): its canonical',
				'form is the data emitter\'s, refused when the node tree changes, a comment',
				'is lost, or a character reference (&#…;) would be resolved.',
				'',
				'Migration sweeps (parser-based, fail-closed per file):',
				'  --migrate-predicates   rewrite legacy predicate surface to prefix form',
				'  --collapse-lets        collapse cascading [?let] nests to the flat form',
				'',
				'Code mode (a CX program; the default above is the canonical profile):',
				'  --code                 keep the author\'s line breaks; indent two spaces',
				'                         per open bracket, glue closers, keep blank lines',
				'                         (a run collapsed to one), break a line wider',
				'                         than 80 before its rightmost opening bracket;',
				'                         only whitespace between tokens changes, verified',
				'                         to read as the same program (fail-closed)',
				'  -w                     write changed files in place (required for multiple FILEs)',
			]
			run:     run_fmt
		},
		SubcommandSpec{
			name:    'canonical'
			summary: 'Strict canonical text (strips presentation; data-equivalent).'
			help:    [
				'Usage: cx canonical [FILE]',
				'',
				'Strict canonical text: strips comments and other presentation; the output',
				'is data-equivalent to the input. Reads FILE, or stdin if absent.',
			]
			run:     cli.run_canonical
		},
		SubcommandSpec{
			name:    'corpus'
			summary: 'Grade module corpus files (.cxd `[case …]` with [in-code …]) with this binary.'
			help:    corpus_help
			run:     run_corpus
		},
		SubcommandSpec{
			name:    'schema'
			summary: 'Schema verb family — infer a .cxs from a corpus; convert an XSD; export to JSON Schema; classify compatibility.'
			help:    [
				'Usage: cx schema infer [--sample=N] [--enums=N] [--root=NAME] [--output=FILE] FILE...',
				'       cx schema from-xsd [--root=NAME] [--output=FILE] FILE.xsd',
				'       cx schema export --to=json-schema [--output=FILE] SCHEMA.cxs',
				'       cx schema compat [--rename=TYPE/OLD=NEW]... [--allow-remove=TYPE/FIELD]... [--output=FILE] OLD.cxs NEW.cxs',
				'',
				'infer — synthesize a deterministic open-mode .cxs schema from a corpus',
				'of documents (shape_inference.md: identical types stay identical,',
				'int and float join to float, decimal joins only decimal, anything else',
				'becomes [or ...] — never widened to string; attr optionality and child',
				'[card "M..N"] come from observed counts). Full-corpus by default;',
				'--sample=N bounds it and records provenance in the schema header.',
				'JSON / YAML / TOML / CSV corpora read through the codec table: a',
				'value-rooted corpus infers [type NAME::T] (--root=NAME, default',
				'document) with objects as [record [field …]]; a table infers [rows …];',
				'--enums=N adds [enum …] where a text position shows at most N values',
				'(schema.md §16, rules 1-13).',
				'',
				'from-xsd — convert a W3C XML Schema into a .cxs describing the CX',
				'documents its XML instances import as: elements, attributes, cardinality,',
				'built-in and restricted simple types, extensions; every construct outside',
				'the mapping is named in a [; xsd: ...] note (schema.md §16.6).',
				'',
				'export — project a .cxs schema to JSON Schema 2020-12 describing the',
				'document\'s lossless JSON projection (the \$tag envelope): element types',
				'become \$defs objects; [card] becomes contains/minContains/maxContains;',
				'scalar kinds map to native JSON types with string carriers for exact',
				'numerics, temporals, and bytes. Deterministic byte-stable output.',
				'',
				'compat — classify every field-level change OLD -> NEW into the closed',
				'class set (schema.md §16.5, RULED: SEA-1): additive/widen/rename/',
				'default classes derive their translator (a [schema-lineage] claim +',
				'a generated pure upcaster def, written via --output=FILE); narrowing,',
				'removal, and reinterpreting classes REFUSE with the missing rule named',
				'per change. Renames are declared, never guessed. Exit 0 derivable/',
				'identical; 1 refused; 2 usage/load failure.',
			]
			run:     cli.run_schema
		},
		SubcommandSpec{
			name:    'stdlib'
			summary: 'Standard-library inventory — enumerate registered modules and print a module\'s registered source.'
			help:    [
				'Usage: cx stdlib list [--synthesized|--codecs]',
				'       cx stdlib source MODULE',
				'',
				'list — every module the loader registers, one per line as',
				'NAME<TAB>ORIGIN. ORIGIN names the registration path: bundled (a',
				'committed stdlib/*.cx, under cx-stdlib/ or cx-platform/), synthesized',
				'(a codec module surface built from the codec registry, with no file',
				'on disk), x (the experimental tier), registered or package (a name',
				'no bundled path claims). A module the RUNNING build does not wholly',
				'contain carries a third column naming the build that does —',
				'`not in this build: cli profile` (its local-effect pack is compiled',
				'out; a program\'s [?lib] of it refuses at the import, CXER0213),',
				'`clock reads not in this build: cli profile` (cx-stdlib/time), or',
				'`platform natives not in this build: platform profile`.',
				'',
				'--synthesized narrows the listing to the synthesized set alone;',
				'--codecs prints the registry-derived basis that set is CHECKED',
				'against — every codec with a full text contract that is not a',
				'dialect of another (codec.md §3/§4). The stdlib catalog gate and the',
				'co-located doc graders read both, so a module with no file on disk',
				'is inside their accounting instead of invisible to it.',
				'',
				'source — the exact source text the loader registers for MODULE,',
				'disk-backed or synthesized alike. MODULE is a resolver name',
				'(cx-stdlib/xml, cx-platform/tools) or its short form (xml).',
				'',
				'Exit 0 on success; 2 on usage error or an unknown module.',
			]
			run:     run_stdlib
		},
		SubcommandSpec{
			name:    'tools'
			summary: 'Agent-tool verb family — project command defs to MCP tool descriptors.'
			help:    [
				'Usage: cx tools export [--output=FILE] MODULE.cx',
				'',
				'export — project a module\'s command defs ([effects]-bearing [?def]s) to',
				'the MCP tools/list array (2025-06-18 entries: inputSchema/outputSchema,',
				'annotation hints, _meta with the Tier-1/Tier-2 addresses, schema ids,',
				'and cap: requirements) — the offline registration lane. The projection',
				'is the SAME CX adapter the live server uses (cx-platform/tools +',
				'cx-platform/mcp-server); a projection failure (a command without a',
				'[fn-doc][summary], malformed source) exits 2 with the [err …] on',
				'stderr — never a silently empty or partial tool set.',
			]
			run:     run_tools
		},
		SubcommandSpec{
			name:    'address'
			summary: 'Content-address stability drill — re-derive stored pins against a tree.'
			help:    [
				'Usage: cx address recheck [--tree=DIR] PINS.cx',
				'',
				'recheck — governance.md §9.5b (RULED: AD-3). Tier-1 content addresses are',
				'stable across PATCH versions; through 1.0 a MINOR may move them ONLY as a',
				'declared canonicalization repair. This is the drill that makes such a',
				'repair safe to adopt: a stale pin and a MOVED address both surface as one',
				'CXER4879 refusal during an upgrade, and this tells them apart.',
				'',
				'Reads a pins document ([pins [pin address=… path=…]…]) and reports each',
				'pin as resolved, moved to=<new address>, or unresolved. `path` is',
				'optional and is what makes `moved` decidable — from an address alone, a',
				'moved document and a deleted one are the same observation.',
				'',
				'Exit 0 every pin resolved; 1 any moved or unresolved; 2 usage/load',
				'failure — the cx schema compat convention.',
			]
			run:     cli.run_address
		},
		SubcommandSpec{
			name:    'hash'
			summary: 'SHA-256 hex of the strict-canonical bytes.'
			help:    [
				'Usage: cx hash [FILE]',
				'',
				'SHA-256 hex digest of the strict-canonical bytes — the content address of',
				'the document. Reads FILE, or stdin if absent.',
			]
			run:     cli.run_hash
		},
		SubcommandSpec{
			name:    'eq'
			summary: 'Exit 0 iff strict-canonical(A) == strict-canonical(B).'
			help:    [
				'Usage: cx eq A.cx B.cx',
				'',
				'Compares the strict-canonical forms of two documents.',
				'Exit 0 if equal, 1 if they differ, 2 on error.',
			]
			run:     cli.run_eq
		},
		SubcommandSpec{
			name:    'diff'
			summary: 'Semantic diff (walks the strict-canonical forms).'
			help:    [
				'Usage: cx diff [--format=unified|json|summary] [--no-color] A.cx B.cx',
				'',
				'Semantic diff over the strict-canonical forms.',
				'  --format=unified|json|summary   (default unified)',
				'  --no-color                      disable ANSI color in unified output',
				'  --color[=always|never|auto]     color policy (default auto: TTY only)',
				'Exit 0 if data-equivalent, 1 if the documents differ, 2 on error.',
			]
			run:     cli.run_diff
		},
		SubcommandSpec{
			name:    'lint'
			summary: 'Style + correctness warnings.'
			help:    [
				'Usage: cx lint [opts] [FILE]',
				'',
				'Style + correctness warnings. Reads FILE, or stdin if absent.',
				'  --format=text|json|summary      (default text)',
				'  --fail-on=info|warn|error|none  exit-1 threshold (default error)',
				'  --disable=ID1,ID2               suppress specific checks',
				'  --only=ID                       run a single check',
				'  --config=PATH | --no-config     lint config (nearest .cxlint.cx is',
				'                                  auto-discovered when neither is given)',
				'Exit 0 if no findings at/above --fail-on, 1 if any, 2 on error.',
			]
			run:     run_lint_resolving
		},
		SubcommandSpec{
			name:    'imports'
			summary: 'List a file\'s imports against its calls; --fix adds, removes and sorts its [?lib] lines.'
			help:    imports_help
			run:     run_imports
		},
		SubcommandSpec{
			name:    'validate'
			summary: 'Validate a document against a CX schema (.cxs).'
			help:    [
				'Usage: cx validate FILE --schema=SCHEMA.cxs [opts]',
				'',
				'Validates FILE against the schema.',
				'  --fail-on=info|warn|error|none  exit-1 threshold (default error)',
				'  --mode=open|strict|closed       override the schema-mode directive',
				'  --apply-defaults                insert schema-default attribute values',
				'Exit 0 if no diagnostics at/above --fail-on, 1 if any,',
				'2 on I/O / schema-load failure.',
			]
			run:     cli.run_validate
		},
		SubcommandSpec{
			name:    'eval'
			summary: 'Evaluate a CX program (alias of the default run action; prefer `cx FILE`).'
			help:    [
				'Usage: cx eval [--data=INPUT.cx] [--target=FMT] [--allow-*] PROGRAM.cx [args...]',
				'',
				'Evaluates a CX program — an alias of the default run action; prefer the',
				'plain `cx PROGRAM.cx` spelling. Flags bind BEFORE the program resource;',
				'everything after it is the program\'s argv (PYE-2, exactly as the run',
				'surface).',
				"  -e 'PROGRAM' | --expression     inline program",
				"  -d 'INPUT' | --data-text        inline input document",
				'  --data=FILE|-                   input document from a file (or stdin: -)',
				'  --target=text|cx|json|yaml|xml|csv|tsv   output rendering (default text)',
				'  --allow-<cap>[=SCOPE] / --allow-common / --allow-all   capability grants (see cx --help)',
				'  --strict                        enforce declared ::T / [returns T] annotations (code.md §12.7)',
				'  --manual-clock                  run sched under the deterministic :manual clock (stdlib_sched.md §3.3)',
			]
			run:     run_eval
		},
		SubcommandSpec{
			name:    'primer'
			summary: 'Print the LLM onboarding primer for THIS binary (#938).'
			help:    [
				'Usage: cx primer',
				'',
				'Prints the CX primer for the installed version on stdout: the surface',
				'taught through runnable examples, a ring decision table, the core',
				'idioms, and the anti-patterns that Lisp/Clojure/shell priors produce.',
				'',
				'CX post-dates every language model training set, so an assistant needs',
				'this context supplied. Point one at `cx primer` before it writes CX.',
				'',
				'The text is embedded at build time from the generated docs/llm/primer.md,',
				'so it always matches this binary — no checkout and no network needed.',
				'Every code example in it is a conformance fixture whose output was',
				'RE-RECORDED by running this toolchain, so it cannot drift from behavior.',
				'',
				'Output is byte-identical to docs/llm/primer.md (pipe it freely). If the',
				'binary and the embedded document were built at different versions, a',
				'warning goes to stderr and stdout is unaffected.',
				'',
				'See also: AGENTS.md in the repo root, and /llms.txt on the site.',
			]
			run:     run_primer
		},
		SubcommandSpec{
			name:    'version'
			summary: 'Version / build info (same output as -v / --version).'
			help:    [
				'Usage: cx version [--embedded]',
				'',
				'Prints expanded version / build info — version, commit, build date,',
				'GC model, V-fork gitlink — exactly as `cx -v` / `cx --version` do.',
				'Exists as a verb so `cx version` can never fall through to the run',
				'surface: on a case-insensitive filesystem at the repo root the bare',
				'word used to resolve to ./VERSION and evaluate it as a program (#426).',
				'',
				'--embedded prints one line per module whose text the binary carries',
				'(each `bundled` and `synthesized` name of `cx stdlib list`):',
				'  <module> <sha256 of the text `cx stdlib source` prints> [<repo>@<sha>]',
				'the repository and its sha as the build stamped them, so a copied',
				'binary still names the text it carries.',
			]
			run:     run_version
		},
		SubcommandSpec{
			name:    'select'
			summary: 'CXPath query over a document (matches in canonical CX).'
			help:    [
				"Usage: cx select 'PATH' [FILE]",
				'',
				'Evaluates the CXPath expression PATH against the document read from',
				'FILE (or stdin if `-` / absent), which is bound as $doc (and $input).',
				"PATH is a CXPath value expression (spec/03-approved/core/code.md §5.5): '\$doc/…'-anchored,",
				"document-rooted '/…', or descendant '//…'; predicates apply.",
				'',
				'Matches print one per line, in document order, in canonical CX.',
				'Attribute-axis matches materialize as [name value] fields; a single',
				'plain child-chain attribute read prints its typed scalar value.',
				'A pure read — needs (and accepts) no capability grants.',
				'Exit 0 if at least one node matched, 1 if the match set is empty,',
				'2 on error (usage, unreadable FILE, document/path parse error).',
			]
			run:     run_select
		},
		SubcommandSpec{
			name:    'diagram'
			summary: 'Render a CX program as a diagram (mermaid/svg/png).'
			help:    [
				'Usage: cx diagram PROGRAM.cx [--format=mermaid|svg|png] [-o OUT]',
				'                             [--direction=lr|tb] [--detail=full|condensed]',
				'                             [--allow-subprocess]',
				'',
				'Renders a CX program as a diagram. Output goes to stdout by default;',
				'-o PATH writes a file (recommended for svg/png). Every format embeds the',
				'original source bytes, so the diagram reverse-parses to the same AST.',
				'',
				'svg and png render through graphviz `dot`, so they REQUIRE an explicit',
				'--allow-subprocess grant (--allow-common / --allow-all also carry it);',
				'without it the command refuses with CXER0271 rather than substituting a',
				'diagram nobody asked for. With the grant but no `dot` on PATH, the',
				'dot-less 1x1 envelope is emitted — it still carries the source and still',
				'reverse-parses. mermaid is pure text and needs no capability.',
			]
			run:     run_diagram
		},
		SubcommandSpec{
			name:    'test'
			summary: 'Run the test-* functions of *_test.cx files (test.md §2.3).'
			help:    [
				'Usage: cx test [PATH…] [--allow-<cap>…]',
				'',
				'Runs every [?def test-NAME …] in each test file and reports one line per',
				'test — PASS, or FAIL naming the err — then a summary; exits 1 when any',
				'test fails or a file does not load. A PATH that is a directory (default:',
				'the working directory) is searched recursively for *_test.cx. A test',
				'passes when it returns without an err. A [?const test-NAME-cases (…)]',
				'of [case A B …] runs the test once per case, reported test-NAME[i].',
				'The runner grants nothing: a test that reads a fixture needs the',
				'--allow-read its command line carries.',
			]
			run:     run_test
		},
		SubcommandSpec{
			name:    'code-diagram'
			summary: 'Mermaid diagram of a CX source (flowchart / erDiagram).'
			help:    [
				'Usage: cx code-diagram [FILE|-] [--view=auto|erd|cfg|seq|effects|instance] [--level=min|compact|full]',
				'',
				'Auto-detecting Mermaid emitter: flowchart TD for code sources, erDiagram',
				'for data sources. Reads FILE, or stdin if `-` / absent.',
				'  --level=min|compact|full   detail level (default compact)',
				'  --view=VIEW                subject (default auto): auto, erd, cfg, seq,',
				'                             effects or instance',
				'',
				'--view=effects renders the EFFECT/CAPABILITY graph instead: which of the',
				'nine capabilities the program reaches, through which call path, and which',
				'only under a branch. What it cannot resolve statically — a dynamic [?eval],',
				'an unresolvable callee, an unreadable [?lib] — is rendered as an explicit',
				'unknown edge, never omitted. Reachability is syntactic and the resource',
				'scope (which file, which host) is never shown: it answers "it can read",',
				'not "it reads /etc/passwd".',
				'',
				'--view=erd|cfg|seq forces that reading of the source (one it cannot',
				'carry refuses CXER0282). --view=instance draws the OCCURRENCE graph the',
				'playground draws: every element and directive in document order as one',
				'box under the box that contains it, its attributes (and a lone scalar',
				'body) as a name/value table, an operator-headed element as `head arg arg`.',
				'--level=min shows the names and nesting only; compact caps each box at 10',
				'rows and 4 arguments; full shows all. At most 200 boxes are drawn, and the',
				'graph says so when it stops.',
			]
			run:     run_code_diagram
		},
		SubcommandSpec{
			name:    'code-tree'
			summary: 'Tree View JSON of a CX source.'
			help:    [
				'Usage: cx code-tree [FILE|-]',
				'',
				'Prints the Tree View JSON rendering of a CX source.',
				'Reads FILE, or stdin if `-` / absent.',
			]
			run:     cli.run_code_tree
		},
		SubcommandSpec{
			name:    'table'
			summary: 'Table API over [table[...]] blocks (info / dump / load).'
			help:    [
				'Usage: cx table <verb> [args...]',
				'',
				'Public Table API surface over [table[...]] blocks.',
				'  cx table info FILE          column/row counts, types, byte size',
				'  cx table dump FILE [--to=cx|parquet|arrow] [--output=FILE]',
				'  cx table load FILE [--from=cx|parquet|arrow] [--to=cx] [--output=FILE]',
				'FILE may be omitted to read stdin. Parquet/Arrow I/O needs libcx_arrow',
				'built with -d cx_arrow_files.',
			]
			run:     run_table
		},
		SubcommandSpec{
			name:    'build'
			summary: 'One executable that runs a program (cx build PROG.cx -o OUT).'
			help:    [
				'Usage: cx build [--native] [RUN-FLAGS] PROG.cx -o OUT [-- ARG...]',
				'',
				'Writes OUT, one executable that runs PROG as `cx [RUN-FLAGS] PROG.cx ARGS...`',
				'does: the arguments OUT is started with reach the program ($env:argv,',
				'whose first member is OUT\'s path). RUN-FLAGS are the run surface\'s own',
				'(--allow-read, --allow-net=HOST, --data=FILE, --json, ...), recorded at',
				'build time. OUT also takes capability grants when it runs, ahead of its',
				'own arguments, as cx does (`OUT --allow-read notes.txt`; `--` ends them):',
				'a recorded grant is a default, not a ceiling. A program that does not',
				'parse is refused here. `OUT --version`',
				'alone prints the program, the cx version and the commit that built OUT.',
				'OUT carries the program and the modules it loads by path ([?lib \'./x.cx\'],',
				'followed through their own), not the files it reads; it runs anywhere on',
				'the same OS and architecture as the cx that built it.',
				'',
				'--native links into OUT the C the native backend generates for PROG\'s hot',
				'definitions during one training run of PROG at build time (a C compiler',
				'and the link kit beside cx, or CX_NATIVE_KIT). `-- ARG...` gives that',
				'training run its arguments ($env:argv) and it reads the build\'s standard',
				'input (none at a terminal); OUT takes its own when it runs. The training',
				'run loads PROG\'s own modules as OUT will, from the closure the build',
				'carries, not the disk: they need no read grant, as under `cx build`.',
				'',
				'Examples:',
				'  cx build --allow-read wc.cx -o wc && ./wc notes.txt',
				'  cx build --native nbody.cx -o nbody -- 1000 && ./nbody 50000000',
			]
			run:     run_build
		},
		SubcommandSpec{
			name:    'scaffold'
			summary: 'Typed, commented skeleton on stdout (config/data/doc/log/table).'
			help:    [
				'Usage: cx scaffold <kind>',
				'',
				'Drops a typed, commented skeleton on stdout.',
				'kind: config | data | doc | log | table',
				'',
				'Examples:',
				'  cx scaffold config > my_config.cx',
				'  cx scaffold table | cx --json',
			]
			run:     run_scaffold
		},
		SubcommandSpec{
			name:    'xap'
			summary: 'XAP project tooling — scaffold a project (`init`), a composition pattern (`scaffold`), and check (`check-surface`).'
			help:    [
				'Usage: cx xap init NAME [--dir DIR] [--client]',
				'       cx xap scaffold PATTERN [--dir DIR]',
				'       cx xap compat [--rename=KIND/OLD=NEW]... OLD.feature.cxd NEW.feature.cxd',
				'       cx xap check-surface [DIR]',
				'',
				'init scaffolds a XAP project: two base features, one composite',
				'that joins them, the xap wiring layer, and a surface. The result',
				'composes through the W1-W6 gate as generated — nothing to fix',
				'before it runs.',
				'',
				'  --dir DIR   where to create it (default: ./NAME)',
				'  --client    also scaffold NAME-web-client/ as a SEPARATE',
				'              project (N-CLIENT-2: a XAP never embeds its',
				'              renderer). Emits the client SPEC + document shell,',
				'              NOT a runnable server — views are yours to write.',
				'',
				"scaffold emits one COMPOSITION PATTERN's declaration skeleton",
				'from the closed set of seven (composition.md §3) — the flow',
				'document, the feature and gateway declarations and the deployment',
				'binding the pattern states, with an authoring TODO wherever the',
				'pattern fixes no value, never a guess. An unknown pattern is',
				'refused with the seven named. `cx xap scaffold --help` lists them.',
				'Unlike init, the result does not run as generated: a composition',
				'pattern is a shape, and the names and deployment facts are yours.',
				'',
				'check-surface verifies every *.surface.cxd in DIR (default .) is',
				'a faithful DERIVATION of the xap + feature specs beside it — the',
				'classes the shape schema cannot see (unknown intent, unenabled',
				'feature, nonexistent shown field). Exit 1 on any problem.',
				'',
				'Then:',
				'  cx --allow-read DIR/compose.cx      # the gate + bare-term resolution',
				'  cx xap check-surface DIR            # the surface derivation check',
			]
			run:     run_xap
		},
		SubcommandSpec{
			name:    'flow'
			summary: 'cx-platform/flow: the local profile (run / validate / simulate / status / diagram) and the standalone runner (serve).'
			help:    flow_cli_usage
			run:     run_flow
		},
		SubcommandSpec{
			name:    'integration'
			summary: 'cx-platform/flow: the integration record — check / runs / drift / map / page / field / compile (one routing row to the module defs).'
			help:    integration_cli_usage
			run:     run_integration
		},
		SubcommandSpec{
			name:    'migration'
			summary: 'The migration kit: new / status / check / scenarios / measure-check / manifests / pin (one routing row to the kit module defs).'
			help:    migration_cli_usage
			run:     run_migration
		},
		SubcommandSpec{
			name:    'secrets'
			summary: 'cx-platform/secrets: the keystore client verbs (put / rotate / list) — a value is never printed, never read from argv.'
			help:    secrets_cli_usage
			run:     run_secrets
		},
		SubcommandSpec{
			// The front door's vcx/cmd/deps.v (module main, linked in by
			// sync-cmd-split): the embedded scripts/deps_sync.cx run by this
			// binary's evaluator (RULED: DEPSV-1, RS-7, K7c).
			name:    'deps'
			summary: 'The repository dependency pins: sync deps/<repo>/ to each deps.cxd sha, or --check it — a stale pin or a drifted checkout is refused, never warned.'
			help:    deps_cli_usage
			run:     run_deps
		},
		SubcommandSpec{
			name:    'demo'
			summary: 'Self-contained showcase (no file I/O, no network, < 1s).'
			help:    [
				'Usage: cx demo',
				'',
				'Self-contained showcase: typed round-trip, a [table[...]] block to CSV,',
				'a CX program, and the format comparison. No file I/O, no network; runs',
				'in under a second. Takes no arguments.',
			]
			run:     run_demo
		},
		SubcommandSpec{
			name:    'lock'
			summary: 'Generate / verify cx.lock from [?lib] directives.'
			help:    [
				'Usage: cx lock [opts] [FILE...]',
				'',
				"Generates / verifies cx.lock from a project's [?lib] directives.",
				'FILE may be one or more .cx sources; defaults to every *.cx in cwd.',
				'  --check          verify the existing cx.lock matches; exit 1 on drift',
				'  --update NAME    refresh a single module entry, keep the rest verbatim',
				'  --output PATH    write to PATH instead of the cx.lock beside the first FILE',
			]
			run:     run_cx_lock
		},
		SubcommandSpec{
			name:    'lsp'
			summary: 'Language server (LSP) on stdio.'
			help:    [
				'Usage: cx lsp [--verbose]',
				'',
				'Runs the CX language server on stdio — the entry point the editor',
				'integrations (VS Code, Neovim) spawn.',
				'  --verbose   trace protocol messages on stderr (silent by default)',
			]
			run:     run_lsp
		},
	]
	// Platform-profile verbs (store/fabric daemons + operator helpers) exist
	// only under `-d cx_platform` (I4, spec §4) — the entries live with their
	// implementations behind the same gate (platform_verbs_d_cx_platform.v).
	$if cx_platform ? {
		list << platform_subcommands()
	}
	return list
}

// absent_platform_verbs names the platform-profile verb words for the
// refusal below. Kept in sync with platform_subcommands() by the profile
// corpus gate (a verb word must never fall through to the run surface and
// evaluate a same-named FILE — the #426 lesson, extended to profiles).
const absent_platform_verbs = ['store-serve', 'fabric-serve', 'store-health',
	'store-rotate-kek', 'store-mint-principal', 'store-operator', 'shell']

// retired_verbs — verb words that once shipped and were deliberately removed
// (RULED: CO-6). Each maps to the one-line what-replaced-it answer; the guard
// above surfaces it instead of "unknown subcommand". Keep entries FOREVER —
// the cost is a map entry, the benefit is every stale document and habit
// getting the truthful answer.
const retired_verbs = {
	'store-token': 'the bearer/RBAC plane is gone; store credentials are XSP-AUTH principals granted in the daemon config ([xsp [grants ...]]). Mint one offline with `cx store-mint-principal` (#969).'
}

// is_verb_shaped reports whether a bare argv[0] token could have been MEANT
// as a subcommand word rather than as a program path (#970). Every registered
// subcommand name is a plain word with optional hyphens — `lint`, `version`,
// `code-diagram`, `store-rotate-kek` — never a path and never dotted. A token
// carrying a path separator or a dot (`./tool`, `lib/tool.cx`, `tool.cx`) was
// unambiguously meant as a RESOURCE, so a missing one keeps the missing-file
// diagnostic; only a verb-shaped miss is reported as an unknown subcommand.
fn is_verb_shaped(arg string) bool {
	return arg != '' && !arg.contains('/') && !arg.contains('\\') && !arg.contains('.')
}

// is_registered_subcommand_word reports whether `arg` NAMES a subcommand of
// this binary — one in the dispatch registry, or one this profile does not
// carry (`absent_platform_verbs`). Used at the RESOURCE position
// of the bare run surface (#1530, RULED: TRAP-1): a token that names a verb
// was meant as a verb, and reading it as a filename is the silent misread the
// defect is about. Verb-SHAPE alone is not enough here — argv[0] can afford
// the shape reading because nothing else explains a bare unknown word, but at
// the resource position an unknown extensionless word is a plausible script,
// so only a token that actually names a verb is refused. A RETIRED verb is
// deliberately NOT included: it names nothing this binary dispatches, the
// decision's words are "a known subcommand name", and #970's
// argv0-only reading of a retired word after a flag stays as it was.
fn is_registered_subcommand_word(arg string) bool {
	if !is_verb_shaped(arg) {
		return false
	}
	for sc in g_subcommands {
		if arg == sc.name {
			return true
		}
	}
	return arg in absent_platform_verbs
}

// profile_refusal — a platform verb word reached a non-platform cx: refuse
// loudly BY NAME, never file-argument fall-through (cmd_data precedent).
fn profile_refusal(what string) {
	eprintln('cx: ${what} is not available in the ${compiled_profile()} profile — this artifact has no Ring-2 platform code (by construction).')
	eprintln('install the platform profile for store/fabric daemons and operator verbs (https://cxhome.org/install).')
	exit(2)
}

// run_version implements the `cx version` verb — identical output to
// `cx -v` / `cx --version`. A verb (not only a flag) so the bare word can
// never fall through to the run surface and evaluate a ./VERSION file on a
// case-insensitive filesystem (#426 item b).
fn run_version(args []string) {
	if args.len == 1 && args[0] == '--embedded' {
		print_embedded_modules()
		exit(0)
	}
	if args.len > 0 {
		eprintln('cx version: takes no arguments but --embedded')
		exit(2)
	}
	print_version()
	exit(0)
}

// print_subcommand_help prints the registered `cx <name> --help` body on
// stdout — the uniform -h/--help handler for every subcommand.
fn print_subcommand_help(sc SubcommandSpec) {
	for line in sc.help {
		println(line)
	}
}

// The registry-derived `--from` / `--to` lists moved to the shared Ring-0 CLI
// layer as cli.convert_text_format_names (RULED: CR-3, #1130): the data-profile
// binary needs the same lists, and a second copy of a derivation is how the two
// profiles' help came to disagree about what they could read.

fn usage_text() string {
	// Capability flags derive from the accepted set (code.capability_names),
	// the --from/--to lists from the codec registry, and the subcommand
	// catalog from the dispatch table — no hand-maintained copies.
	mut allow_flags := code.capability_names().map('--allow-' + it)
	allow_flags << '--allow-common'
	allow_flags << '--allow-all'
	mut b := []string{}
	b << 'Usage:'
	b << '  cx [flags] FILE.cx [args...]   Run a CX resource (the default action): parse'
	b << '                            and evaluate. A pure-data document evaluates to'
	b << '                            itself. Everything after FILE is the PROGRAM\'s'
	b << '                            argv ($env:argv, argv[0]=FILE) — cx flags go'
	b << '                            BEFORE the file, program args after (the'
	b << '                            interpreter convention; shebang-identical).'
	b << '  cx [flags] - [args...]    Run a program from stdin (a pipe into bare `cx`'
	b << '                            with no FILE also evaluates stdin).'
	b << "  cx [flags] -e 'PROGRAM' [args...]   Run an inline program (also --expression)."
	b << '  cx <subcommand> [args]    One of the subcommands below.'
	b << '  cx -v | --version         Version / build info.'
	b << '  cx -h | --help            This help.'
	b << ''
	b << 'Run flags (the default action; flags bind BEFORE the resource):'
	b << '  --cx (default) | --xml | --json | --yaml | --csv | --tsv   render the RESULT'
	b << '  --data=FILE|-             separate data input: loaded via the data reading'
	b << '                            and bound as $doc/$input before evaluation; the'
	b << '                            caller input WINS over the program\'s data roots.'
	b << '  --strict                  enforce declared ::T / [returns T] annotations at'
	b << '                            call boundaries + [?pipe] stage flow (code.md §12.7;'
	b << '                            default OFF erases annotations — documentation only).'
	b << '  --manual-clock            run sched under the deterministic :manual clock so'
	b << '                            [$sched:test-clock-advance] works (stdlib_sched.md'
	b << '                            §3.3). Default is the production :wall clock, where'
	b << '                            armed timers fire at blocking points instead.'
	b << '  --plans                   write each plan record (cx:plan-report) to STDERR as its'
	b << '                            comprehension over columns finishes: the pass that ran,'
	b << '                            each clause\'s kernel; the result is unchanged.'
	b << '  Unknown flags BEFORE FILE are hard usage errors (exit 2) — nothing is'
	b << '  ignored; AFTER FILE a cx-flag spelling is the PROGRAM\'s argv and warns'
	b << '  once on stderr, unless the program\'s [argspec] declares it.'
	b << '  Capabilities are deny-by-default (spec/03-approved/core/security.md); grant explicitly:'
	b << '    ' + allow_flags[..5].join(' ')
	b << '    ' + allow_flags[5..10].join(' ')
	b << '    ' + allow_flags[10..].join(' ')
	b << '    (three grants take an enforced scope: --allow-net=host[:port],'
	b << '     --allow-read=PATH and --allow-write=PATH. A PATH is a directory-component'
	b << '     subtree root — --allow-read=/data admits /data/x and refuses /database;'
	b << '     the flag repeats and the roots union; a bare grant is the whole'
	b << '     filesystem. A resource suffix on any OTHER capability is a usage error,'
	b << '     not a narrowing: that scoping is unimplemented, #1059.)'
	b << '    --probe is the preset for looking around without changing anything:'
	b << '     it expands to --allow-read=. --allow-clock, so a probe that writes or'
	b << '     reaches the network refuses with the ordinary capability error.'
	b << '    --allow-common is the common working set WITHOUT secret-reveal, keychain and ffi;'
	b << '    --allow-all additionally grants secret-reveal, which declassifies secrets,'
	b << '    keychain, which reads the OS keychain (env.md §3.6), and ffi, which calls'
	b << '    a C library in process (ffi.md §4).'
	b << ''
	b << 'Convert flags (the data reading; an explicit --from selects it):'
	b << '  cx --from=FMT [--to=FMT] [--compact] [--lossless] [--include-root=DIR] [FILE]'
	b << '    --from: ' + cli.convert_text_format_names('from').join('|')
	b << '            (.xml/.json/.yaml/.toml/.md files auto-detect their format)'
	b << '    --to:   ' + cli.convert_text_format_names('to').join('|')
	b << '  Projection shorthands: --ast --cx --xml --json --yaml --toml --md --csv'
	b << '                         --tsv --psv --cxcol'
	b << '  --compact              minimised output'
	b << '  --lossless             emit round-trip-preserving output (conversions.md'
	b << '                         0.2/2.2.1): xml carries cx: markers; json/yaml'
	b << '                         carry the \$tag structure envelope plus a `cx:type`'
	b << '                         sidecar / `!!cx:T` tags — element docs re-import'
	b << '                         byte-identically (cx/xml/json/yaml targets; other'
	b << '                         lanes reject the flag)'
	b << '  --include-root=DIR     resolve [?cx include=...] against DIR first'
	b << ''
	b << 'Subcommands (`cx <subcommand> --help` for details):'
	// The summary column is DERIVED from the widest registered name, not a
	// hardcoded width: `store-mint-principal` (#969) outgrew the old 17-column
	// pad and rendered its summary unaligned in `cx --help` AND in the
	// generated LLM doc tree. One table, one column, no constant to forget.
	mut verb_col := 0
	for sc in g_subcommands {
		if sc.name.len > verb_col {
			verb_col = sc.name.len
		}
	}
	for sc in g_subcommands {
		b << '  ${sc.name}${' '.repeat(verb_col - sc.name.len)} ${sc.summary}'
	}
	return b.join('\n') + '\n'
}

fn print_usage_and_exit(exit_code int) {
	// --help goes to stdout (exit 0); the no-input usage nudge goes to stderr.
	text := usage_text()
	if exit_code == 0 {
		print(text)
	} else {
		eprint(text)
	}
	exit(exit_code)
}
