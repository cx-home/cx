// cx_lock.v — `cx lock` CLI subcommand (Phase 2.18).
//
// Generates / updates / verifies `cx.lock` from a project's [?lib]
// directives and spec/03-approved/core/lockfile.md.
//
// Surface:
//
//   cx lock [FILE...]           — generate/update cx.lock from FILEs
//                                  (or every *.cx in cwd if none).
//   cx lock --check [FILE...]   — verify existing cx.lock matches the
//                                  resolved state; exits 1 on drift.
//   cx lock --update NAME [FILE...]
//                              — refresh a single module's entry.
//   cx lock --output PATH      — write to PATH instead of the cx.lock
//                                  beside the first FILE (./cx.lock when
//                                  no FILE is given).
//
// Resolution rules (Phase 2.18):
//
//   - file_path resolver  → :resolved is the resolver string verbatim
//                            (e.g. `./local-helpers.cx`). No :sri.
//
//   - registered_name resolver:
//       a. If the name is in the bundled surface — either bundled namespace,
//          `cx-stdlib/*` or `cx-platform/*`, per code.bundled_stdlib_names(),
//          or a bare namespace parent (RULED: 1427-h) — emit
//          :resolved "bundled:<cx_bundled_stdlib_version>" with no :sri.
//       b. Otherwise the resolver is a non-bundled registered name —
//          if an existing cx.lock entry pinned it, preserve the
//          :resolved + :sri + :version fields (the lock-file is the
//          source of truth for these). If no prior entry exists, the
//          loader cannot pin the bytes from `cx lock` alone — emit
//          a placeholder :resolved equal to the resolver string and
//          let the user fill in the canonical URL (warn on stdout).
//
//   - https_url resolver  → :resolved is the URL itself; :sri is
//                            preserved from any existing cx.lock
//                            entry, else FETCHED (below).
//
// Fetch + sri (https://github.com/cx-home/cx-core-code/issues/348): every
// row whose bytes come over https — an https:// resolver, or a registered
// name the prior lock maps to an https:// :resolved — and that carries no
// :sri is fetched once through the loader's transport (TLS verify always on),
// and its :sri (sha384, lockfile.md §4.4's producer default) is written; the
// verified bytes go into the (url, sri) cache. A row that already has its
// :sri keeps it — the lock is the source of truth and is not refreshed
// behind the user's back (lockfile.md §9), so a second run changes nothing
// and a remote file that changed after the lock is refused at load
// (CXER0209). `--update NAME` re-fetches NAME's row. The fetch grants itself
// `net` scoped to the hosts it fetches from and `env` (SSL_CERT_FILE /
// SSL_CERT_DIR); a fetch that fails writes no lockfile and exits 2.
//
// Reach (https://github.com/cx-home/cx-core-code/issues/357, lockfile.md
// §1): the rows are those of the [?lib] lines of the FILEs given, of every
// local path-form library they reach (read off disk), and of every https
// library a fetched library imports, to a fixpoint — a library two deep gets
// its row and its :sri like one the program names. A fetched library's
// imports are read from the module cache, where its fetch put it. With no --output the
// lockfile is written beside the first FILE (lockfile.md §2), where the run
// reads it.
//
// --check returns:
//   - exit 0 if every directly-scanned `[?lib]` resolves to a cx.lock
//     entry whose :resolved + :sri + :version matches the freshly-
//     computed value (or the preserved entry, for HTTPS), and every
//     https row carries its :sri. --check never fetches.
//   - exit 1 otherwise; prints a unified diff-style report of the
//     mismatches.
//   - exit 2 on I/O or parse failure.
//
// Cross-references:
// lockfile shape, generate/update CLI surface.
//   - spec/03-approved/core/lockfile.md §3 (format), §4 (module entries), §7 (worked
//     example).
//   - vcx/cx/lockfile_reader.v — read side (Phase 2.12 Part 3).
//   - vcx/code/stdlib_bundle.v — bundled-stdlib resolver names.

module main

import os
import cx
import code

struct CxLockOpts {
mut:
	check       bool
	update_name string
	output_path string
	files       []string
	// --pin-schema NAME=FILE.cxs — bind NAME to the schema file's
	// content-hash in the [schemas] block (stream 16 W4; names are
	// hints, hashes are identity). Repeatable.
	pin_schemas []string
}

fn parse_cx_lock_opts(args []string) CxLockOpts {
	mut o := CxLockOpts{
		output_path: ''
	}
	mut i := 0
	for i < args.len {
		a := args[i]
		match true {
			a == '--check' {
				o.check = true
				i++
			}
			a == '--update' {
				if i + 1 >= args.len {
					eprintln('cx lock: --update requires a module name')
					exit(2)
				}
				o.update_name = args[i + 1]
				i += 2
			}
			a.starts_with('--update=') {
				o.update_name = a[9..]
				i++
			}
			a == '--output' {
				if i + 1 >= args.len {
					eprintln('cx lock: --output requires a path')
					exit(2)
				}
				o.output_path = args[i + 1]
				i += 2
			}
			a.starts_with('--output=') {
				o.output_path = a[9..]
				i++
			}
			a.starts_with('--pin-schema=') {
				o.pin_schemas << a['--pin-schema='.len..]
				i++
			}
			a == '--pin-schema' {
				if i + 1 >= args.len {
					eprintln('cx lock: --pin-schema requires NAME=FILE.cxs')
					exit(2)
				}
				o.pin_schemas << args[i + 1]
				i += 2
			}
			a.starts_with('--') {
				eprintln('cx lock: unknown flag ${a}')
				print_cx_lock_usage()
				exit(2)
			}
			else {
				o.files << a
				i++
			}
		}
	}
	return o
}

fn print_cx_lock_usage() {
	eprintln('Usage: cx lock [opts] [FILE...]')
	eprintln('       cx lock --check [FILE...]')
	eprintln('       cx lock --update NAME [FILE...]')
	eprintln('       cx lock --output PATH [FILE...]')
	eprintln('       cx lock --pin-schema NAME=FILE.cxs [FILE...]')
	eprintln('')
	eprintln('Generates / verifies cx.lock from a project\'s [?lib] directives.')
	eprintln('FILE may be one or more *.cx source files; defaults to *.cx in cwd.')
	eprintln('--pin-schema binds NAME to the schema file\'s content-hash in the')
	eprintln('[schemas] block (repeatable; validate-against resolves these pins).')
}

// run_cx_lock is the `cx lock` subcommand entry point — dispatched
// from cmd/main.v under the `lock` arm.
pub fn run_cx_lock(args []string) {
	mut opts := parse_cx_lock_opts(args)

	// Resolve source files.
	source_files := if opts.files.len > 0 {
		opts.files.clone()
	} else {
		discover_cx_files('.')
	}
	if source_files.len == 0 {
		eprintln('cx lock: no .cx source files supplied and none found in cwd')
		exit(2)
	}
	// lockfile.md §2: the lockfile sits beside the program's top-level .cx
	// file, and that is where the run reads it (module_lock_dir): with no
	// --output, `cx lock f/app.cx` writes f/cx.lock, not ./cx.lock
	// (https://github.com/cx-home/cx-core-code/issues/357).
	if opts.output_path == '' {
		opts.output_path = os.join_path(os.dir(source_files[0]), 'cx.lock')
	}

	// Scan every source for [?lib] directives.
	mut libs := []cx.LibNode{}
	mut lib_dirs := []string{} // the directory of the file each [?lib] sits in
	mut lib_top := []bool{} // the [?lib] is a line of a FILE given to cx lock
	for f in source_files {
		src := os.read_file(f) or {
			eprintln('cx lock: cannot read ${f}: ${err}')
			exit(2)
		}
		scanned := scan_lib_directives(src) or {
			eprintln('cx lock: parse error in ${f}: ${err}')
			exit(2)
		}
		for l in scanned {
			libs << l
			lib_dirs << os.dir(f)
			lib_top << true
		}
	}

	// Read existing cx.lock if present (used to preserve HTTPS :sri /
	// :version and non-bundled :resolved values).
	mut prior := map[string]cx.ModuleLock{}
	if os.exists(opts.output_path) {
		lf := cx.read_lockfile(opts.output_path) or {
			eprintln('cx lock: cannot read existing ${opts.output_path}: ${err}')
			exit(2)
		}
		for ml in lf.modules {
			prior[ml.name] = ml
		}
	}

	// lockfile.md §1: a row for every module reachable from the program, not
	// only its own [?lib] lines — a local path-form library's imports are
	// read off disk here; a fetched library's below, once its row is pinned.
	cx_lock_follow_local(mut libs, mut lib_dirs, mut lib_top)

	// Compute the desired lockfile entries.
	mut entries := []cx.ModuleLock{}
	mut seen := map[string]bool{}
	for li, lib in libs {
		name := lib.resolver_source
		// a path-form [?lib] inside a local library names a file relative
		// to THAT library; a row keyed by its text would pin the wrong file
		// for a program-level import of the same text — it is followed
		// (cx_lock_follow_local), not written
		if lib.resolver_kind == .file_path && !lib_top[li] {
			continue
		}
		if name in seen {
			continue
		}
		seen[name] = true

		// --update NAME : only refresh the named module; keep all
		// others verbatim from the prior lockfile.
		if opts.update_name != '' && name != opts.update_name {
			if existing := prior[name] {
				entries << existing
				continue
			}
		}

		entry := resolve_lib_to_module_lock(lib, prior) or {
			eprintln('cx lock: cannot resolve [?lib] `${name}`: ${err}')
			exit(2)
		}
		entries << entry
	}

	// Include any prior entries for modules referenced only transitively
	// (i.e. not in our scanned `libs` list but already pinned in the
	// previous lockfile). Phase 2.18 keeps these byte-identical;
	// transitive-graph closure check + unpinned-dep detection
	// (CXER0211) is the Phase 2.x graft per status.md row 2.14.
	for k, ml in prior {
		if k in seen {
			continue
		}
		entries << ml
		seen[k] = true
	}

	// https rows with no :sri (and NAME's row under --update): fetch, write
	// the sri. --check fetches nothing; an unpinned https row is drift.
	if opts.check {
		for ml in entries {
			if cx_lock_https_target(ml) != '' && !cx_lock_has_sri(ml) {
				eprintln('cx lock --check: `${ml.name}` is fetched over https and has no sri — run `cx lock` to pin it')
				exit(1)
			}
		}
	} else {
		cx_lock_pin_https(mut entries, opts.update_name)
	}
	// The libraries the fetched libraries import, to a fixpoint.
	cx_lock_follow_https(mut entries, mut seen, prior, opts.check)
	if opts.check {
		for ml in entries {
			if cx_lock_https_target(ml) != '' && !cx_lock_has_sri(ml) {
				eprintln('cx lock --check: `${ml.name}` is fetched over https and has no row with an sri — run `cx lock` to pin it')
				exit(1)
			}
		}
	}

	// Schema pins: prior [schemas] entries carry forward verbatim
	// (pins are AUTHORED state, not derivable from source scanning);
	// --pin-schema NAME=FILE.cxs adds or re-pins by name.
	mut pins := []cx.SchemaLock{}
	if os.exists(opts.output_path) {
		if plf := cx.read_lockfile(opts.output_path) {
			pins = plf.schemas.clone()
		}
	}
	for spec_arg in opts.pin_schemas {
		eq := spec_arg.index('=') or {
			eprintln('cx lock: --pin-schema takes NAME=FILE.cxs, got `${spec_arg}`')
			exit(2)
		}
		pname := spec_arg[..eq]
		pfile := spec_arg[eq + 1..]
		if pname == '' || pfile == '' {
			eprintln('cx lock: --pin-schema takes NAME=FILE.cxs, got `${spec_arg}`')
			exit(2)
		}
		ptext := os.read_file(pfile) or {
			eprintln('cx lock: --pin-schema ${pname}: cannot read ${pfile}: ${err}')
			exit(2)
		}
		phash := cx.schema_content_hash(ptext) or {
			eprintln('cx lock: --pin-schema ${pname}: ${pfile}: ${err}')
			exit(2)
		}
		hex := phash.hex()
		mut replaced := false
		for mut existing_pin in pins {
			if existing_pin.name == pname {
				existing_pin.hash = hex
				replaced = true
			}
		}
		if !replaced {
			pins << cx.SchemaLock{
				name: pname
				hash: hex
			}
		}
	}
	pins.sort(a.name < b.name)

	new_text := emit_cx_lock(entries, pins)

	if opts.check {
		// Compare freshly-computed text against existing file.
		if !os.exists(opts.output_path) {
			eprintln('cx lock --check: ${opts.output_path} does not exist')
			exit(1)
		}
		existing := os.read_file(opts.output_path) or {
			eprintln('cx lock --check: cannot read ${opts.output_path}: ${err}')
			exit(2)
		}
		if existing.trim_space() != new_text.trim_space() {
			eprintln('cx lock --check: ${opts.output_path} is out of date')
			eprintln('---- expected (computed) ----')
			eprintln(new_text)
			eprintln('---- actual (on disk) ----')
			eprintln(existing)
			exit(1)
		}
		exit(0)
	}

	os.write_file(opts.output_path, new_text) or {
		eprintln('cx lock: cannot write ${opts.output_path}: ${err}')
		exit(2)
	}
}

// discover_cx_files lists every `*.cx` file in `dir` (non-recursive)
// in lexicographic order — used when no positional FILE args are
// supplied to `cx lock`.
fn discover_cx_files(dir string) []string {
	mut out := []string{}
	entries := os.ls(dir) or { return out }
	for name in entries {
		if !name.ends_with('.cx') {
			continue
		}
		// Skip cx.lock itself (which ends with .cx by extension? no,
		// it's cx.lock — but defensive).
		if name == 'cx.lock' {
			continue
		}
		out << os.join_path(dir, name)
	}
	out.sort()
	return out
}

// scan_lib_directives scans a CX source string for top-level `[?lib]`
// directives and parses each via `cx.parse_lib`. Mirrors the
// bracket-balanced + comment-tolerant scanner in
// vcx/code/module_loader.v but is exported here so the CLI can avoid
// running the full two-pass loader (which would also recurse into
// HTTPS resolvers — Phase 2.x graft).
fn scan_lib_directives(source string) ![]cx.LibNode {
	mut out := []cx.LibNode{}
	src := source.bytes()
	mut i := 0
	for i < src.len {
		c := src[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			i++
			continue
		}
		if i + 1 < src.len && c == `[` && src[i + 1] == `;` {
			// CX block comment `[; … ]` — skip depth-aware over nested `[`…`]`.
			// Body is OPAQUE prose, so NOT quote-shielded (an apostrophe must not
			// open a string span and swallow the close). Mirrors
			// module_loader_scan_directives and the reader's read_until_close.
			// (`[- a b]` is the subtraction operator post-migration, not a comment.)
			mut depth := 1
			i += 2
			for i < src.len && depth > 0 {
				if src[i] == `[` {
					depth++
				} else if src[i] == `]` {
					depth--
				}
				i++
			}
			continue
		}
		if c != `[` {
			i++
			continue
		}
		// Find the close `]` for this directive.
		end := find_close_bracket_quote_shielded(src, i)!
		text := src[i..end + 1].bytestr()
		if text.starts_with('[?lib') && text.len > 5
			&& (text[5] == ` ` || text[5] == `\t` || text[5] == `\n`
			|| text[5] == `\r` || text[5] == `]`) {
			n := cx.parse_lib(text) or {
				return error('parse_lib failed for `${text}`: ${err}')
			}
			out << n
		}
		i = end + 1
	}
	return out
}

fn find_close_bracket_quote_shielded(src []u8, start int) !int {
	if start >= src.len || src[start] != `[` {
		return error('scanner asked to balance non-`[` byte at position ${start}')
	}
	mut depth := 0
	mut i := start
	mut in_str := u8(0)
	for i < src.len {
		b := src[i]
		if in_str != 0 {
			if b == `\\` && i + 1 < src.len {
				i += 2
				continue
			}
			if b == in_str {
				in_str = 0
			}
			i++
			continue
		}
		if b == `'` || b == `"` {
			in_str = b
			i++
			continue
		}
		if b == `[` {
			depth++
		} else if b == `]` {
			depth--
			if depth == 0 {
				return i
			}
		}
		i++
	}
	return error('unbalanced `[` starting at position ${start}')
}

// resolve_lib_to_module_lock computes the cx.lock `[module]` entry
// for one `[?lib]` directive, consulting any existing `prior` entries
// for fields the CLI cannot otherwise reconstruct (HTTPS :sri,
// non-bundled :resolved).
fn resolve_lib_to_module_lock(lib cx.LibNode, prior map[string]cx.ModuleLock) !cx.ModuleLock {
	name := lib.resolver_source
	match lib.resolver_kind {
		.file_path {
			return cx.ModuleLock{
				name:     name
				resolved: name
			}
		}
		.registered_name {
			// Is this a bundled-stdlib resolver?
			if is_bundled_stdlib_name(name) {
				return cx.ModuleLock{
					name:     name
					resolved: 'bundled:${code.cx_bundled_stdlib_version}'
				}
			}
			// Non-bundled registered name — preserve from prior lockfile
			// if available; otherwise emit a placeholder.
			if existing := prior[name] {
				return existing
			}
			eprintln('cx lock: warning — registered name `${name}` has no prior cx.lock entry; emitting placeholder :resolved')
			return cx.ModuleLock{
				name:     name
				resolved: name
			}
		}
		.https_url {
			// HTTPS — preserve :sri + :version from prior if any.
			if existing := prior[name] {
				return existing
			}
			// no prior row: the pin pass fetches it and writes its sri
			return cx.ModuleLock{
				name:     name
				resolved: name
			}
		}
		.pkg_url {
			// pkg: refs are self-locking — the reference IS the resolution
			// (registry-verified at load; the #hash form pins exactly, and a
			// deployment doc's pins are the lockfile of record — distribution
			// spec §6.2).
			return cx.ModuleLock{
				name:     name
				resolved: name
			}
		}
	}
}

// cx_lock_https_target answers the url a row's bytes are fetched from, or ''
// when they are not fetched over https (file, bundled, pkg:, a placeholder).
fn cx_lock_https_target(ml cx.ModuleLock) string {
	if ml.resolved.starts_with('https://') {
		return ml.resolved
	}
	return ''
}

fn cx_lock_has_sri(ml cx.ModuleLock) bool {
	if _ := ml.integrity {
		return true
	}
	return false
}

// cx_lock_url_host answers the host:port an https url dials (443 when the url
// names no port) — the scope of the `net` grant the fetch runs under.
fn cx_lock_url_host(url string) string {
	rest := url.all_after('https://')
	mut auth := rest.all_before('/').all_before('?').all_before('#')
	if auth.contains('@') {
		auth = auth.all_after_last('@')
	}
	if auth.starts_with('[') {
		if auth.contains(']:') {
			return auth
		}
		return '${auth}:443'
	}
	if auth.contains(':') {
		return auth
	}
	return '${auth}:443'
}

// cx_lock_pin_https fetches each row that comes over https and has no :sri —
// or, under --update NAME, NAME's row only (fetched again even when pinned) —
// and writes the sri of the bytes it got. Exits 2 when a fetch fails, before
// anything is written.
fn cx_lock_pin_https(mut entries []cx.ModuleLock, update_name string) {
	mut want := []int{}
	mut hosts := []string{}
	for i, ml in entries {
		url := cx_lock_https_target(ml)
		if url == '' {
			continue
		}
		if update_name != '' {
			if ml.name != update_name {
				continue
			}
		} else if cx_lock_has_sri(ml) {
			continue
		}
		want << i
		h := cx_lock_url_host(url)
		if h !in hosts {
			hosts << h
		}
	}
	if want.len == 0 {
		return
	}
	code.caps_set_list(['net', 'env']) or {
		eprintln('cx lock: ${err}')
		exit(2)
	}
	code.caps_set_net_hosts(hosts)
	for i in want {
		url := cx_lock_https_target(entries[i])
		sri := code.module_lock_fetch(url, 'sha384') or {
			eprintln('cx lock: cannot fetch `${url}` for `${entries[i].name}`: ${err.msg()}')
			exit(2)
		}
		entries[i].integrity = sri
	}
	code.caps_set_empty()
}

// cx_lock_follow_local appends the [?lib] lines of every local path-form
// library the scanned lines reach, read off disk relative to the file that
// imports it (code.md §12.1: a path-form resolver is relative to the
// importing module's directory), to a fixpoint; each appended line is marked
// not top-level. A path that does not read is left to the load to refuse.
fn cx_lock_follow_local(mut libs []cx.LibNode, mut lib_dirs []string, mut lib_top []bool) {
	mut read := map[string]bool{}
	mut i := 0
	for i < libs.len {
		lib := libs[i]
		dir := lib_dirs[i]
		i++
		if lib.resolver_kind != .file_path {
			continue
		}
		path := lib.resolver_source
		full := os.norm_path(if os.is_abs_path(path) { path } else { os.join_path(dir, path) })
		if full in read {
			continue
		}
		read[full] = true
		src := os.read_file(full) or { continue }
		scanned := scan_lib_directives(src) or { continue }
		for l in scanned {
			libs << l
			lib_dirs << os.dir(full)
			lib_top << false
		}
	}
}

// cx_lock_follow_https reads the bytes of every pinned https row from the
// (url, sri) cache (code.module_lock_cached_bytes; a row pinned in this run
// was cached by its fetch), scans their [?lib] lines and adds a row for each
// https library, registered name or pkg: reference they name that has none
// yet (from the prior lock when it has one), pins the new https rows, and
// repeats until no row is added (lockfile.md §1: "every transitive HTTPS
// module reachable from the program";
// https://github.com/cx-home/cx-core-code/issues/357). A path-form [?lib]
// inside a fetched library is relative to its address, not to the project,
// and is not written. The walk fetches nothing itself: a row that was pinned
// before and whose bytes are not in the cache is kept as it is, with a
// warning — `cx lock --update NAME` fetches it, and its imports with it.
// Under --check nothing is pinned: a new row stays without an sri and the
// caller reports it as drift.
fn cx_lock_follow_https(mut entries []cx.ModuleLock, mut seen map[string]bool, prior map[string]cx.ModuleLock, check bool) {
	mut walked := map[string]bool{}
	for {
		mut added := false
		mut i := 0
		for i < entries.len {
			ml := entries[i]
			i++
			url := cx_lock_https_target(ml)
			sri := ml.integrity or { '' }
			if url == '' || sri == '' || '${url} ${sri}' in walked {
				continue
			}
			walked['${url} ${sri}'] = true
			src := code.module_lock_cached_bytes(url, sri) or {
				eprintln('cx lock: warning — `${ml.name}` is pinned but its bytes are not in the module cache, so the libraries it imports are not followed; `cx lock --update ${ml.name}` fetches it')
				continue
			}
			scanned := scan_lib_directives(src) or {
				eprintln('cx lock: parse error in `${url}` (`${ml.name}`): ${err}')
				exit(2)
			}
			for lib in scanned {
				name := lib.resolver_source
				if lib.resolver_kind == .file_path || name in seen {
					continue
				}
				seen[name] = true
				entry := resolve_lib_to_module_lock(lib, prior) or {
					eprintln('cx lock: cannot resolve [?lib] `${name}` (imported by `${ml.name}`): ${err}')
					exit(2)
				}
				entries << entry
				added = true
			}
		}
		if !added {
			return
		}
		if !check {
			cx_lock_pin_https(mut entries, '')
		}
	}
}

fn is_bundled_stdlib_name(name string) bool {
	for n in code.bundled_stdlib_names() {
		if n == name {
			return true
		}
	}
	// Also match a bare bundled-namespace parent per stdlib/README.md §2 and
	// platform/README.md §2. #1427-b split the bundled surface into TWO
	// namespaces, and 1427-h says the lockfile carries one `bundled:` row per
	// namespace a program actually IMPORTS — so both parents resolve here,
	// and a program that reaches only Ring 1 still gets no cx-platform row
	// (there is no `[?lib]` to write one for).
	if name == 'cx-stdlib' || name == 'cx-platform' {
		return true
	}
	return false
}

// emit_cx_lock renders the lockfile in the wire form documented by
// vcx/cx/lockfile_reader.v (attribute syntax: `name="value"`).
// The shape mirrors spec/03-approved/core/lockfile.md §7 worked example, except
// attribute syntax follows the existing CX-data grammar [55] rather
// than the editorial `:name VALUE` form.
fn emit_cx_lock(entries []cx.ModuleLock, pins []cx.SchemaLock) string {
	mut b := []string{}
	b << '[cx.lock version="1"'
	b << '  [modules'
	for i, ml in entries {
		mut parts := []string{}
		parts << '    [module name=${quote_attr(ml.name)} resolved=${quote_attr(ml.resolved)}'
		if v := ml.version {
			parts << '      version=${quote_attr(v)}'
		}
		if s := ml.integrity {
			parts << '      sri=${quote_attr(s)}'
		}
		// Close the entry — terminating `]` on its own indent so the
		// emitted file matches the §7 worked-example shape closely.
		joined := parts.join('\n') + ']'
		// Trailing punctuation: last entry closes [modules] too.
		if i == entries.len - 1 {
			b << joined + ']'
		} else {
			b << joined
		}
	}
	if entries.len == 0 {
		// Empty [modules] block — close it.
		b[b.len - 1] = b[b.len - 1] + ']'
	}
	if pins.len > 0 {
		b << '  [schemas'
		for i, pin in pins {
			line := '    [schema name=${quote_attr(pin.name)} hash=${quote_attr(pin.hash)}]'
			if i == pins.len - 1 {
				b << line + ']'
			} else {
				b << line
			}
		}
	}
	b << ']'
	return b.join('\n') + '\n'
}

fn quote_attr(s string) string {
	// Backslash-escape embedded `"` chars; the lockfile is a CX-data
	// document so double-quoted attribute values follow the standard
	// CX string-literal escaping rules.
	mut out := '"'
	for c in s {
		match c {
			`"` { out += '\\"' }
			`\\` { out += '\\\\' }
			else { out += c.ascii_str() }
		}
	}
	out += '"'
	return out
}
