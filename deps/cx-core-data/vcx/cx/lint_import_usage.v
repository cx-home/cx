module cx

// lint_import_usage.v — CX-L015: an unused `[?lib]` (cx-private#1813 §25,
// GAPS-1, mirrors cx-home/cx-examples#19; and #1821 §15, gap-291, GAPS-2 — the
// wave-2 union folds the two letters' one rule into this one scan, under the
// id #1821 gave it; CX-L013 is #1821 §13's unbound variable, lint_l013.v).
//
// The owner's ruling on cx-home/cx-examples#19: imports stay EXPLICIT, as
// enterprise practice expects, and the tools carry the burden. Half of that
// burden is saying when an import is dead weight — an empty program is about
// 46 MiB, the same program importing eight modules about 60 MiB — and the other
// half is `cx imports` (vcx/cmd/imports_verb.v in cx-core-code), which lists
// what a file uses and adds, sorts and removes `[?lib]` lines from what it
// calls. Both read the one scan below, so the finding and the rewrite can never
// disagree about which import is unused.
//
// USE. A `[?lib]` binds a prefix (its `:as`/`as=` alias, else the resolver's
// last segment without `.cx` — code.md §12.1.1, `lib_bound_name`), and a module
// is reached only through that prefix: `[$p:member …]`, the value `$p:member`,
// or — the CX-L011 mistake, still a reference to the module — the bare head
// `[p:member …]`. An import whose prefix the file never spells as `p:member` is
// unused. The scan is over the program TOKENS, so comments and string literals
// never count, and `[?def]` bodies (raw source in the program reading) count
// like any other text. A `[?quote …]` template that names `p:member` counts as
// a use: the rule errs toward keeping an import, never toward breaking a file.
// Info severity: an unused import is legal, costs memory and load time, and
// loading a module can be the point of a file (a flow environment's imports);
// `cx imports --check` is the enforcing tool, and `[?cx lint-disable=CX-L015]`
// or `--disable=CX-L015` keeps one deliberately.

// ProgramImport is one `[?lib]` directive of a program, as written.
pub struct ProgramImport {
pub:
	resolver  string // the resolver string, unquoted (`cx-stdlib/strings`)
	prefix    string // the prefix it binds (code.md §12.1.1)
	text      string // the directive's source text, `[?lib …]` verbatim
	start     int    // byte offset of its `[`
	end       int    // byte offset one past its closing `]`
	line      int    // 1-based line of its `[`
	col       int    // 1-based column of its `[`
	top_level bool   // not nested inside any other form
	used      bool   // the file spells `prefix:member` somewhere
}

// ImportUsage is what a program imports and which module prefixes it spells.
pub struct ImportUsage {
pub:
	imports []ProgramImport
	// called is every prefix the file CALLS or references as a value —
	// `[$p:member …]` / `$p:member` — in first-use order.
	called []string
	// referenced is every prefix spelled as `p:member` at all (a call, a
	// value, or a bare head).
	referenced map[string]bool
}

// program_import_usage scans `src` for its `[?lib]` directives and the module
// prefixes it spells. A source the program lexer refuses answers an error.
pub fn program_import_usage(src string) !ImportUsage {
	toks := tokenize(src)!
	mut referenced := map[string]bool{}
	mut called := []string{}
	// the unqualified `$name` reads — an `[only …]` import is reached through
	// the names it refers (code.md §12.1.2), not through its prefix
	mut bare_reads := map[string]bool{}
	import_usage_scan(toks, mut referenced, mut called, mut bare_reads)
	// The `[?lib` directives: each `.directive_name` `lib` token opens one, and
	// its span runs to the matching `]` — bracket-matched over the same stream.
	mut imports := []ProgramImport{}
	mut stack := []int{}
	mut lib_depth := map[int]int{}
	for i, t in toks {
		match t.kind {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
				if t.kind == .directive_name && t.text == 'lib' {
					lib_depth[i] = stack.len
				}
				stack << i
			}
			.rbrack, .rparen, .rbrace {
				if stack.len == 0 {
					return error('unbalanced `${t.text}` at ${t.pos.line}:${t.pos.col}')
				}
				oi := stack.pop()
				if depth := lib_depth[oi] {
					open := toks[oi]
					end := t.pos.offset + 1
					text := src[open.pos.offset..end]
					lib := parse_lib(text) or { continue }
					prefix := lib_bound_name(lib)
					mut used := referenced[prefix]
					if !used {
						// cx-core-data#40: `[only a [b as=c]]` refers a and c
						only_names := lib.only_imports or { []string{} }
						for name in only_names {
							if bare_reads[name] {
								used = true
							}
						}
						for alias, _ in lib.only_aliases {
							if bare_reads[alias] {
								used = true
							}
						}
					}
					imports << ProgramImport{
						resolver:  lib.resolver_source
						prefix:    prefix
						text:      text
						start:     open.pos.offset
						end:       end
						line:      open.pos.line
						col:       open.pos.col
						top_level: depth == 0
						used:      used
					}
				}
			}
			else {}
		}
	}
	return ImportUsage{
		imports:    imports
		called:     called
		referenced: referenced
	}
}

// import_usage_is_name reports whether `s` can be an import prefix: a plain name, no
// sigil, no path.
fn import_usage_is_name(s string) bool {
	if s.len == 0 {
		return false
	}
	c0 := s[0]
	if !((c0 >= `a` && c0 <= `z`) || (c0 >= `A` && c0 <= `Z`) || c0 == `_`) {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c == `_` || c == `-` || c == `.`) {
			return false
		}
	}
	return true
}

fn check_l015_unused_import(input string, mut findings []Finding) {
	// A pure-data document declares no `[?lib]`; only a program has imports.
	if !input.contains('[?lib') {
		return
	}
	u := program_import_usage(input) or { return }
	for imp in u.imports {
		if imp.used {
			continue
		}
		findings << Finding{
			check:      'CX-L015'
			severity:   .info
			message:    "[?lib '${imp.resolver}'] is never used — nothing in this file calls `${imp.prefix}:…`"
			line:       imp.line
			col:        imp.col
			suggestion: 'remove the import; `cx imports --fix FILE` removes unused [?lib] lines (and adds missing ones)'
		}
	}
}

// import_usage_scan reads one token stream's references into the usage sets:
// prefixed names (`str:upper`), which of them are called (`$str:upper`), and
// the bare `$name` reads. A `[?str]` template is ONE string token whose holes
// hold program text, so each hole is tokenized and scanned the same way
// (cx-private#1843 §10: a call inside a hole is a use — CX-L015 and
// `cx imports --fix` used to drop the [?lib] it needs).
fn import_usage_scan(toks []ProgramToken, mut referenced map[string]bool, mut called []string, mut bare_reads map[string]bool) {
	for i, t in toks {
		if t.kind == .dollar && i + 1 < toks.len && toks[i + 1].kind == .ident
			&& toks[i + 1].pos.offset == t.pos.offset + 1 && !toks[i + 1].text.contains(':') {
			bare_reads[toks[i + 1].text] = true
		}
		if t.kind == .directive_name && t.text == 'str' && i + 1 < toks.len {
			tmpl := toks[i + 1].text
			b := tmpl.bytes()
			mut j := 0
			for j < b.len {
				if b[j] == `{` {
					if j + 1 < b.len && b[j + 1] == `{` {
						j += 2
						continue
					}
					end := str_hole_end(b, j) or { break }
					if htoks := tokenize(tmpl[j + 1..end]) {
						import_usage_scan(htoks, mut referenced, mut called, mut bare_reads)
					}
					j = end + 1
					continue
				}
				j++
			}
		}
	}
	for i, t in toks {
		mut prefix := ''
		if t.kind in [ProgramTokenKind.ident, .bare_value] && t.text.contains(':')
			&& !t.text.starts_with(':') && !t.text.contains('::') {
			prefix = t.text.all_before(':')
		} else if t.kind == .ident && i + 2 < toks.len && toks[i + 1].kind == .colon
			&& toks[i + 1].pos.offset == t.pos.offset + t.text.len
			&& toks[i + 2].kind == .ident
			&& toks[i + 2].pos.offset == toks[i + 1].pos.offset + 1 {
			prefix = t.text
		}
		if prefix == '' || !import_usage_is_name(prefix) {
			continue
		}
		referenced[prefix] = true
		if i > 0 && toks[i - 1].kind == .dollar && toks[i - 1].pos.offset + 1 == t.pos.offset {
			if prefix !in called {
				called << prefix
			}
		}
	}
}
