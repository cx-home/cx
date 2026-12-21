module main

// `cx imports` — the import tooling (cx-private#1813 §25; RULED: GAPS-1).
//
// The owner's ruling on cx-home/cx-examples#19 (1a, 2026-10-04): imports stay
// EXPLICIT, as enterprise practice expects, and the tools carry the burden.
// Builtins need no import; every `cx-stdlib/*` module does, and a program that
// calls `[$strings:lower …]` without one is refused. So the tool that reads a
// file's calls also writes its `[?lib]` lines:
//
//   cx imports FILE...            list what each file imports and calls, one
//                                 module per line: RESOLVER<TAB>PREFIX<TAB>
//                                 used | unused | missing
//   cx imports --fix [-w] FILE... add a `[?lib 'cx-stdlib/<m>']` for every
//                                 `[$m:fn …]` call whose prefix names a
//                                 bundled cx-stdlib module and no import binds,
//                                 remove every unused import, sort the block
//   cx imports --check FILE...    exit 1 when --fix would change a file
//   cx imports --alias [-w|--check] FILE...
//                                 rewrite every `[?lib … :as NAME]` in any text
//                                 file (a program, a corpus, a doc) to the one
//                                 spelling `as=NAME` (cx-private#1834)
//
// WHAT IS READ is cx-core-data's `cx.program_import_usage` — the same scan
// `cx lint`'s CX-L015 (an unused `[?lib]`) reads, so the finding and the
// rewrite never disagree about which import is unused. A module is "bundled"
// when this binary's loader registers `cx-stdlib/<prefix>` (the bundle and the
// synthesized codec surfaces, `cx stdlib list`'s own source).
//
// WHAT IS WRITTEN is the `[?lib]` lines and nothing else (section 26 of the
// letter: a formatter that rewrites imports must not reflow the file). Each
// kept directive keeps its own text byte for byte; the block is sorted by
// resolver and stands where the first `[?lib]` stood, or — a file with none —
// above the first form (after a leading `[?cx …]` header line). Every other
// byte of the file is untouched. The rewrite is FAIL-CLOSED: a `[?lib]` that
// shares a line with other code, or sits inside another form, is refused with
// exit 2 at its position, never reflowed to make room.
//
// Exit 0 success (and `--check` finding nothing to change); 1 `--check` found a
// change; 2 usage, an unreadable file, a file the program reader refuses, or a
// `[?lib]` the rewrite will not touch.

import code
import cx
import os
import strings

const imports_help = [
	'Usage: cx imports FILE...',
	'       cx imports --fix [-w] FILE...',
	'       cx imports --check FILE...',
	'',
	'The import tooling: imports stay explicit, and this verb keeps the [?lib]',
	'lines in step with what the file calls.',
	'',
	'With no flag, lists each module the file imports or calls, one per line',
	'as RESOLVER<TAB>PREFIX<TAB>STATUS, sorted by resolver: used (imported and',
	'called), unused (imported, never spelled PREFIX:member — cx lint reports',
	'it as CX-L015), missing (called as [$PREFIX:fn …] with no import binding',
	'PREFIX, where cx-stdlib/PREFIX is a bundled module).',
	'',
	'  --fix     print the file with the missing cx-stdlib imports added, the',
	'            unused ones removed and the [?lib] block sorted by resolver;',
	'            only the [?lib] lines change, every other byte is kept',
	'  -w        with --fix, write the result back (required for several FILEs)',
	'  --check   exit 1, naming each change, when --fix would change a file',
	'  --alias   rewrite each [?lib … :as NAME] to [?lib … as=NAME] in any text',
	'            file (a program, a .cxd corpus, a document): the directive is',
	'            read by the [?lib] parser, and one it refuses is left as it',
	'            is and named; with -w writes back, with --check exits 1 when',
	'            a file holds one (--fix normalises the same way)',
	'',
	'A [?lib] sharing its line with other code, or inside another form, is',
	'refused by --fix and --check (exit 2) rather than reflowed.',
	'Exit 0 ok, 1 --check found a change, 2 usage or an unreadable/refused file.',
]

// ImportsPlan is one file's listing and its rewrite.
struct ImportsPlan {
	rows    []string // RESOLVER\tPREFIX\tSTATUS, sorted
	changes []string // what --fix changes, human lines ('' = nothing)
	fixed   string   // the rewritten source (== the input when nothing changes)
}

fn run_imports(args []string) {
	mut fix := false
	mut write := false
	mut check := false
	mut alias := false
	mut files := []string{}
	for a in args {
		match a {
			'--fix' {
				fix = true
			}
			'-w' {
				write = true
			}
			'--check' {
				check = true
			}
			'--alias' {
				alias = true
			}
			else {
				if a.starts_with('-') && a != '-' {
					eprintln("cx imports: unknown flag '${a}'")
					eprintln(imports_help[0])
					exit(2)
				}
				files << a
			}
		}
	}
	if alias {
		if files.len == 0 || fix || (write && check) {
			for l in imports_help[..3] {
				eprintln(l)
			}
			exit(2)
		}
		run_imports_alias(files, write, check)
		return
	}
	if files.len == 0 || (fix && check) || (write && !fix) || (fix && !write && files.len != 1) {
		for l in imports_help[..3] {
			eprintln(l)
		}
		exit(2)
	}
	bundled := imports_bundled_prefixes()
	mut any_change := false
	for f in files {
		src := os.read_file(f) or {
			eprintln('cx imports: ${f}: ${err}')
			exit(2)
		}
		plan := imports_plan(src, bundled, fix || check) or {
			eprintln('cx imports: ${f}: ${err.msg()}')
			exit(2)
		}
		if check {
			if plan.changes.len > 0 {
				any_change = true
				for c in plan.changes {
					eprintln('${f}: ${c}')
				}
			}
			continue
		}
		if fix {
			if write {
				if plan.fixed != src {
					os.write_file(f, plan.fixed) or {
						eprintln('cx imports: ${f}: ${err}')
						exit(2)
					}
				}
			} else {
				print(plan.fixed)
			}
			continue
		}
		for r in plan.rows {
			if files.len > 1 {
				println('${f}\t${r}')
			} else {
				println(r)
			}
		}
	}
	if any_change {
		exit(1)
	}
}

// imports_bundled_prefixes maps each prefix a `cx-stdlib/<prefix>` module this
// binary registers to its resolver — the modules `--fix` may add.
fn imports_bundled_prefixes() map[string]string {
	table := code.new_seeded_module_table()
	mut out := map[string]string{}
	for name, _ in table.registered_sources {
		if name.starts_with('cx-stdlib/') {
			short := name.all_after('cx-stdlib/')
			if !short.contains('/') {
				out[short] = name
			}
		}
	}
	return out
}

// imports_plan reads one source: its listing rows and, when `rewrite`, the
// rewritten text (refusing a `[?lib]` the rewrite will not touch).
fn imports_plan(src string, bundled map[string]string, rewrite bool) !ImportsPlan {
	u := cx.program_import_usage(src) or {
		return error('not a readable CX program: ${err.msg()}')
	}
	mut bound := map[string]bool{}
	for imp in u.imports {
		bound[imp.prefix] = true
	}
	mut missing := []string{} // resolvers to add
	mut missing_prefix := map[string]string{}
	for p in u.called {
		if p in bound {
			continue
		}
		if res := bundled[p] {
			if res !in missing {
				missing << res
				missing_prefix[res] = p
			}
		}
	}
	// rows: every import, then every missing module, sorted by resolver
	mut rows := []string{}
	for imp in u.imports {
		status := if imp.used { 'used' } else { 'unused' }
		rows << '${imp.resolver}\t${imp.prefix}\t${status}'
	}
	for res in missing {
		rows << '${res}\t${missing_prefix[res]}\tmissing'
	}
	rows.sort()
	if !rewrite {
		return ImportsPlan{
			rows:  rows
			fixed: src
		}
	}
	// ── the rewrite: only whole [?lib] lines ─────────────────────────────────
	mut removals := [][]int{} // [line_start, line_end) per directive
	for imp in u.imports {
		if !imp.top_level {
			return error('${imp.line}:${imp.col}: this [?lib] sits inside another form; cx imports rewrites only [?lib] lines at the top level')
		}
		mut ls := imp.start
		for ls > 0 && src[ls - 1] != `\n` {
			ls--
		}
		mut le := imp.end
		for le < src.len && (src[le] == ` ` || src[le] == `\t` || src[le] == `\r`) {
			le++
		}
		lead := src[ls..imp.start]
		if lead.trim(' \t') != '' || (le < src.len && src[le] != `\n`) {
			return error('${imp.line}:${imp.col}: this [?lib] shares its line with other code; cx imports rewrites only [?lib] lines, never the code beside them — put it on a line of its own')
		}
		if le < src.len {
			le++ // the newline
		}
		removals << [ls, le]
	}
	mut kept := []cx.ProgramImport{}
	mut changes := []string{}
	for imp in u.imports {
		if imp.used {
			kept << imp
		} else {
			changes << "remove [?lib '${imp.resolver}'] (unused, ${imp.line}:${imp.col})"
		}
	}
	for res in missing {
		changes << "add [?lib '${res}'] (called as ${missing_prefix[res]}:…)"
	}
	mut block := []ImportLine{}
	for i, imp in kept {
		block << ImportLine{
			resolver: imp.resolver
			order:    i
			text:     imp.text
		}
	}
	for i, res in missing {
		block << ImportLine{
			resolver: res
			order:    kept.len + i
			text:     "[?lib '${res}']"
		}
	}
	mut sorted := block.clone()
	sorted.sort_with_compare(fn (a &ImportLine, b &ImportLine) int {
		if a.resolver < b.resolver {
			return -1
		}
		if a.resolver > b.resolver {
			return 1
		}
		return a.order - b.order
	})
	// the same imports in a different order is a change too
	if changes.len == 0 {
		for i in 0 .. sorted.len {
			if sorted[i].order != i {
				changes << 'sort the [?lib] block by resolver'
				break
			}
		}
	}
	// one spelling for the alias (cx-private#1834): --fix writes as=NAME
	alias_fix := imports_alias_fix(src)
	for c in alias_fix.changes {
		changes << c
	}
	if changes.len == alias_fix.changes.len {
		return ImportsPlan{
			rows:    rows
			changes: changes
			fixed:   alias_fix.fixed
		}
	}
	mut text := ''
	for l in sorted {
		text += l.text + '\n'
	}
	insert_at := if removals.len > 0 { removals[0][0] } else { imports_insert_point(src) }
	mut out := []u8{cap: src.len + text.len}
	mut pos := 0
	mut inserted := false
	for r in removals {
		if !inserted && insert_at <= r[0] {
			out << src[pos..insert_at].bytes()
			out << text.bytes()
			pos = insert_at
			inserted = true
		}
		out << src[pos..r[0]].bytes()
		pos = r[1]
	}
	if !inserted {
		out << src[pos..insert_at].bytes()
		out << text.bytes()
		pos = insert_at
	}
	out << src[pos..].bytes()
	return ImportsPlan{
		rows:    rows
		changes: changes
		fixed:   imports_alias_fix(out.bytestr()).fixed
	}
}

struct ImportLine {
	resolver string
	order    int
	text     string
}

// imports_insert_point is where the first import goes in a file with none: the
// start of the line holding the first form, or the line after a leading
// `[?cx …]` header directive. Comments above the first form stay above it.
fn imports_insert_point(src string) int {
	toks := cx.tokenize(src) or { return 0 }
	if toks.len == 0 {
		return 0
	}
	first := toks[0]
	mut at := first.pos.offset
	if first.kind == .directive_name && first.text == 'cx' {
		mut depth := 0
		for t in toks {
			match t.kind {
				.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
					depth++
				}
				.rbrack, .rparen, .rbrace {
					depth--
					if depth == 0 {
						at = t.pos.offset + 1
						for at < src.len && src[at] != `\n` {
							at++
						}
						if at < src.len {
							at++
						}
						return at
					}
				}
				else {}
			}
		}
		return 0
	}
	for at > 0 && src[at - 1] != `\n` {
		at--
	}
	return at
}

// ── `--alias`: one spelling for the [?lib] alias (cx-private#1834) ─────────
//
// `[?lib]` took its alias two ways, `as=NAME` (code.md §12.1.1) and the legacy
// `:as NAME`. The rewrite to the one spelling is PARSER-DRIVEN (1177-a's
// migration rule: never a regex over CX syntax): each `[?lib` occurrence's
// span — to its first `]` outside a quoted string — is read by cx.parse_lib,
// and only a directive the parser accepts AND whose alias it reports is
// rewritten; the rewritten span is parsed again and must answer the same
// resolver, alias and :only list, or the site is left alone and named. A span
// the parser refuses (a `[?lib` inside a V string with escaped quotes, prose
// that only mentions the form) is never touched. Every byte outside the
// `:as NAME` token pair is kept, so a corpus, a document or a test file can be
// rewritten in place.

struct AliasFix {
	fixed   string
	changes []string // 'L:C :as NAME → as=NAME'
	skipped []string // 'L:C <why>' — a `[?lib` span holding `:as` the parser refused
}

fn run_imports_alias(files []string, write bool, check bool) {
	mut any_change := false
	mut total := 0
	for f in files {
		src := os.read_file(f) or {
			eprintln('cx imports: ${f}: ${err}')
			exit(2)
		}
		r := imports_alias_fix(src)
		for sk in r.skipped {
			eprintln('${f}:${sk}')
		}
		if r.changes.len == 0 {
			continue
		}
		total += r.changes.len
		if check {
			any_change = true
			for c in r.changes {
				eprintln('${f}:${c}')
			}
			continue
		}
		if write {
			os.write_file(f, r.fixed) or {
				eprintln('cx imports: ${f}: ${err}')
				exit(2)
			}
			println('${f}: ${r.changes.len} rewritten')
		} else {
			print(r.fixed)
		}
	}
	if write && files.len > 1 {
		println('cx imports --alias: ${total} rewritten')
	}
	if any_change {
		exit(1)
	}
}

// imports_lib_span_end answers the index of the `]` closing the `[?lib` span
// that starts at `start`: the first `]` outside a quoted string, or -1 when a
// newline-free scan of 400 bytes finds none (prose, not a directive).
fn imports_lib_span_end(src string, start int) int {
	// A `[?lib` written inside a host-language string (a V test's
	// '[?lib \'cx-platform/xap\' as=xap]') quotes its resolver with ESCAPED
	// quotes: the span's quotes are then the two-byte `\'` / `\"`.
	mut j := start + 5
	for j < src.len && (src[j] == ` ` || src[j] == `\t`) {
		j++
	}
	if j + 1 < src.len && src[j] == `\\` && (src[j + 1] == `'` || src[j + 1] == `"`) {
		mut inq := false
		mut k := j
		for k < src.len && k < start + 400 {
			if src[k] == `\\` && k + 1 < src.len && (src[k + 1] == `'` || src[k + 1] == `"`) {
				inq = !inq
				k += 2
				continue
			}
			if src[k] == `\n` {
				return -1
			}
			if !inq && src[k] == `]` {
				return k
			}
			k++
		}
		return -1
	}
	mut q := u8(0)
	mut i := start + 5
	for i < src.len && i < start + 400 {
		ch := src[i]
		if q != 0 {
			if ch == `\\` {
				i += 2
				continue
			}
			if ch == q {
				q = 0
			}
		} else if ch == `'` || ch == `"` {
			q = ch
		} else if ch == `]` {
			return i
		}
		i++
	}
	return -1
}

fn imports_line_col(src string, idx int) (int, int) {
	mut line := 1
	mut last_nl := -1
	for i in 0 .. idx {
		if src[i] == `\n` {
			line++
			last_nl = i
		}
	}
	return line, idx - last_nl
}

// imports_alias_rewrite_span replaces the `:as NAME` modifier of one parsed
// span (outside quotes) with `as=NAME`, or answers none when the span holds
// no `:as` token.
fn imports_alias_rewrite_span(span string) ?string {
	mut q := u8(0)
	mut i := 0
	for i < span.len {
		ch := span[i]
		if q != 0 {
			if ch == `\\` {
				i += 2
				continue
			}
			if ch == q {
				q = 0
			}
			i++
			continue
		}
		if ch == `'` || ch == `"` {
			q = ch
			i++
			continue
		}
		if ch == `:` && i + 3 <= span.len && span[i..i + 3] == ':as' && i + 3 < span.len
			&& (span[i + 3] == ` ` || span[i + 3] == `\t` || span[i + 3] == `\n`) {
			mut j := i + 3
			for j < span.len && (span[j] == ` ` || span[j] == `\t` || span[j] == `\n`) {
				j++
			}
			k := j
			for j < span.len && span[j] != ` ` && span[j] != `\t` && span[j] != `\n` && span[j] != `]`
				&& span[j] != `:` {
				j++
			}
			if j == k {
				return none
			}
			return span[..i] + 'as=' + span[k..j] + span[j..]
		}
		i++
	}
	return none
}

// imports_alias_name answers the NAME of a span's `:as NAME` pair (its first,
// outside quotes): the rewrite of the span to as=NAME must bind exactly it.
fn imports_alias_name(span string) string {
	r := imports_alias_rewrite_span(span) or { return '' }
	i := r.index('as=') or { return '' }
	mut j := i + 3
	for j < r.len && r[j] != ` ` && r[j] != `\t` && r[j] != `\n` && r[j] != `]` && r[j] != `:` {
		j++
	}
	return r[i + 3..j]
}

fn imports_alias_fix(src string) AliasFix {
	mut out := strings.new_builder(src.len)
	mut changes := []string{}
	mut skipped := []string{}
	mut i := 0
	for {
		at := src.index_after('[?lib', i) or { break }
		if at + 5 >= src.len || !(src[at + 5] == ` ` || src[at + 5] == `\t` || src[at + 5] == `\n`) {
			out.write_string(src[i..at + 5])
			i = at + 5
			continue
		}
		end := imports_lib_span_end(src, at)
		if end < 0 {
			out.write_string(src[i..at + 5])
			i = at + 5
			continue
		}
		raw := src[at..end + 1]
		out.write_string(src[i..at])
		i = end + 1
		// an escaped-quote span is read unescaped; the rewrite touches only
		// the `:as NAME` pair, which holds no quote, so it maps back verbatim
		escaped := raw.contains("\\'") || raw.contains('\\"')
		span := if escaped { raw.replace("\\'", "'").replace('\\"', '"') } else { raw }
		new_span0 := imports_alias_rewrite_span(span) or {
			out.write_string(raw)
			continue
		}
		new_span := if escaped { new_span0.replace("'", "\\'").replace('"', '\\"') } else { new_span0 }
		if escaped && span.replace("'", "\\'").replace('"', '\\"') != raw {
			l0, c0 := imports_line_col(src, at)
			skipped << '${l0}:${c0} a [?lib] mixing escaped and bare quotes — left as it is'
			out.write_string(raw)
			continue
		}
		l, c := imports_line_col(src, at)
		// The REWRITTEN span is what the parser reads: once the legacy `:as`
		// is refused (cx-core-data, #1834) the original no longer parses, so
		// the check is that the one-spelling form parses and binds exactly
		// the name the `:as` pair named — the rest of the span is unchanged
		// by construction.
		want := imports_alias_name(span)
		again := cx.parse_lib(new_span0) or {
			skipped << '${l}:${c} the rewritten [?lib] does not parse (${err.msg()}) — left as it is'
			out.write_string(raw)
			continue
		}
		a1 := again.alias or { '' }
		if a1 == '' || a1 != want {
			skipped << '${l}:${c} the rewrite would change the directive — left as it is'
			out.write_string(raw)
			continue
		}
		out.write_string(new_span)
		changes << '${l}:${c} :as ${a1} → as=${a1}'
	}
	out.write_string(src[i..])
	return AliasFix{
		fixed:   out.str()
		changes: changes
		skipped: skipped
	}
}
