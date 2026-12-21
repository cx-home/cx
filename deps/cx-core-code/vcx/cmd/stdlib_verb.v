module main

// cx stdlib — the module-inventory verb family (#1368, RULED: 1368-a).
//
// The standard library reaches a program through FOUR registration paths, and
// until this verb existed only three of them were enumerable from outside the
// binary:
//
//   1. `stdlib/<name>.cx`            — a committed file (BUNDLE_SET)
//   2. `<name>_stdlib_builtin`       — native dispatch (DISPATCH_SET)
//   3. `x/<name>.cx`                 — the experimental tier
//   4. `register_bundled_codecs`     — SYNTHESIZED codec module surfaces
//
// Path 4 has no file on disk: `code.codec_module_source` builds the source
// text from the codec name at registration time, so the five modules it
// registers (`cx`, `xml`, `yaml`, `toml`, `md`) were invisible to every gate
// and every doc grader, all of which glob the filesystem. `stdlib-catalog-gate`
// could hold `SPEC_SET == (BUNDLE_SET ∪ DISPATCH_SET)` while five `[?lib
// 'cx-stdlib/…']`-resolvable modules shipped outside its accounting entirely —
// not exempted, unseen.
//
// So the graders stop reading the filesystem for these and read the LOADER:
//
//   cx stdlib list                   every registered module, with its origin
//                                    and, for one this build does not wholly
//                                    contain, `not in this build: <profile>
//                                    profile` (cx-private#1813 §21)
//   cx stdlib list --synthesized     SYNTH_SET — path 4's names, one per line
//   cx stdlib list --codecs          the registry-derived basis SYNTH_SET is
//                                    checked against (cx.text_codec_module_names)
//   cx stdlib source MODULE          the exact source the loader registers,
//                                    disk-backed or synthesized alike
//
// `--codecs` is what makes the accounting a CHECK rather than a listing
// (1368-a rider ii): it is derived from the codec registry — full text
// contract, not a dialect — by a different function than the one that
// enumerates the synthesized modules, so a name dropped from the enumeration
// reds the gate instead of quietly shrinking the surface.
//
// Exit 0 on success; 2 on usage error or an unknown module (the `cx schema
// compat` / `cx address` convention).

import cx
import code
import crypto.sha256

fn run_stdlib(args []string) {
	if args.len == 0 {
		eprintln('Usage: cx stdlib list [--synthesized|--codecs]')
		eprintln('       cx stdlib source MODULE')
		eprintln('Sub-verbs: list (enumerate registered modules), source (print a module\'s registered source)')
		exit(2)
	}
	match args[0] {
		'list' { run_stdlib_list(args[1..]) }
		'source' { run_stdlib_source(args[1..]) }
		else {
			eprintln("cx stdlib: unknown sub-verb '${args[0]}' (expected: list, source)")
			exit(2)
		}
	}
}

// stdlib_module_origin classifies one registered resolver name into the
// registration path it came from. The classification is derived from the same
// enumerators the loader itself uses — never from a second list kept here.
//
// `bundled_stdlib_names()` holds FULL resolver names across both halves of the
// bundle (`cx-stdlib/strings`, `cx-platform/http`, and since RS-4
// `cx-platform/xap`), so the name is looked up whole: comparing its short
// segment against that list matched nothing, and the listing printed no
// module `bundled` at all (#1626).
fn stdlib_module_origin(name string) string {
	if name in code.bundled_stdlib_names() {
		return 'bundled'
	}
	if name.starts_with('cx-stdlib/') {
		short := name.all_after('cx-stdlib/')
		if short in code.bundled_codec_module_names() {
			return 'synthesized'
		}
		return 'registered'
	}
	return 'package'
}

fn run_stdlib_list(args []string) {
	mut mode := 'all'
	for arg in args {
		match arg {
			'--synthesized' { mode = 'synthesized' }
			'--codecs' { mode = 'codecs' }
			else {
				eprintln("cx stdlib list: unknown flag '${arg}' (expected: --synthesized, --codecs)")
				exit(2)
			}
		}
	}
	if mode == 'codecs' {
		for n in cx.text_codec_module_names() {
			println(n)
		}
		return
	}
	if mode == 'synthesized' {
		mut names := code.bundled_codec_module_names().clone()
		names.sort()
		for n in names {
			println(n)
		}
		return
	}
	table := code.new_seeded_module_table()
	mut names := table.registered_sources.keys()
	names.sort()
	// cx-private#1813 §21 (RULED: GAPS-1): a module whose natives THIS build
	// compiles out is marked in a third column naming the build that carries
	// it — read off the same `-d` gates that compile the natives out
	// (code.module_build_note), so the listing is the running build's own and
	// a platform build, which contains every module, prints two columns.
	for n in names {
		note := code.module_build_note(n)
		if note == '' {
			println('${n}\t${stdlib_module_origin(n)}')
		} else {
			println('${n}\t${stdlib_module_origin(n)}\t${note}')
		}
	}
}

fn run_stdlib_source(args []string) {
	if args.len != 1 {
		eprintln('Usage: cx stdlib source MODULE')
		eprintln('MODULE is a resolver name (`cx-stdlib/xml`, `cx-platform/tools`) or its short form (`xml`).')
		exit(2)
	}
	// A bare `xml` is the short form of `cx-stdlib/xml` — the spelling the
	// gates and the doc graders carry, which is the module's catalog name.
	table := code.new_seeded_module_table()
	mut key := args[0]
	if key !in table.registered_sources && !key.contains('/') {
		key = 'cx-stdlib/${key}'
	}
	src := table.registered_sources[key] or {
		eprintln("cx stdlib source: no registered module '${args[0]}' (try: cx stdlib list)")
		exit(2)
	}
	print(stdlib_printed_source(src))
}

// cx_embed_repos is the build's stamp of the repository checkouts the module
// texts are embedded from — `<repo>@<sha>[-dirty]`, comma-joined — and
// cx_embed_owners the repository each embedded module comes from —
// `<module>:<repo>`, comma-joined (vcx/Makefile CX_EMBED_REPOS /
// CX_EMBED_OWNERS, https://github.com/cx-home/cx-private/issues/2166).
const cx_embed_repos = $d('cx_embed_repos', '')
const cx_embed_owners = $d('cx_embed_owners', '')

// stamp_pairs splits a comma-joined `<key><sep><value>` stamp into a map.
fn stamp_pairs(stamp string, sep string) map[string]string {
	mut m := map[string]string{}
	for pair in stamp.split(',') {
		if pair.contains(sep) {
			m[pair.all_before(sep)] = pair.all_after(sep)
		}
	}
	return m
}

// stdlib_printed_source is exactly what `cx stdlib source` prints for a
// registered source: the text, newline-terminated.
fn stdlib_printed_source(src string) string {
	if src.ends_with('\n') {
		return src
	}
	return src + '\n'
}

// embedded_module_repo names the repository a module's text came from, at the
// sha the build stamped: a registered embed by its owner (cx_embed_owners);
// core's own modules, and the codec surfaces core synthesizes, by
// cx_core_commit. '' when the build recorded none.
fn embedded_module_repo(name string, owners map[string]string, shas map[string]string) string {
	if repo := owners[name] {
		sha := shas[repo] or { return '' }
		return '${repo}@${sha}'
	}
	if name in code.product_registered_sources() || cx_core_commit == 'unknown' {
		return ''
	}
	return 'cx-core-code@${cx_core_commit}'
}

// print_embedded_modules is `cx version --embedded`: one line per module the
// binary carries the text of — every `bundled` and `synthesized` name `cx
// stdlib list` prints, in its order — `<module> <sha256> [<repo>@<sha>]`,
// the sha256 of exactly what `cx stdlib source <module>` prints.
fn print_embedded_modules() {
	shas := stamp_pairs(cx_embed_repos, '@')
	owners := stamp_pairs(cx_embed_owners, ':')
	table := code.new_seeded_module_table()
	mut names := table.registered_sources.keys()
	names.sort()
	for n in names {
		origin := stdlib_module_origin(n)
		if origin != 'bundled' && origin != 'synthesized' {
			continue
		}
		src := table.registered_sources[n] or { continue }
		h := sha256.hexhash(stdlib_printed_source(src))
		repo := embedded_module_repo(n, owners, shas)
		if repo == '' {
			println('${n} ${h}')
		} else {
			println('${n} ${h} ${repo}')
		}
	}
}
