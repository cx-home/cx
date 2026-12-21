module code

import cx

// namespace_migrate.v — the #1427 namespace cutover sweep (RULED: 1427-b,
// 1427-i): `cx-stdlib/<ring-2 module>` becomes `cx-platform/<module>`, and
// `cx-stdlib/http` splits into the Ring-1 `cx-stdlib/http-client` and the
// Ring-2 `cx-platform/http`.
//
// The rename set is NOT written here. It is DERIVED from
// registry/modules.cxd — the one place a module's ring is declared
// (RULED: 1427-f) — so the tool and the placement check can never disagree
// about which module is Ring 2.
//
// DESIGN — the discipline of predicate_migrate.v (#110) and let_collapse.v
// (#361), which is the only discipline this repo allows for a CX rewrite:
// character-anchored byte surgery keyed on the `[?lib` DIRECTIVE and the
// string literal that follows it, never a regex over CX syntax, with a
// fail-closed parse oracle on whole-program files. Every other byte is
// verbatim.
//
// The scan deliberately does NOT skip string interiors. A module's own
// `[?def]` documentation carries `[example [code """[?lib 'cx-stdlib/store']
// …"""]]`, and `guide-check` substring-matches those example bodies against
// the module's `.cxd`; a pass that rewrote the element but not the example
// would split that match in two. `[?lib` inside a `[#…#]` doc block or a `#`
// comment is rewritten for the same reason — the prose names the namespace
// the program uses.
//
// THE http SPLIT. `[?lib 'cx-stdlib/http']` binds the prefix `http`, and the
// verbs reached through that prefix decide the program's ring:
//   • only client/codec verbs  → `[?lib 'cx-stdlib/http-client' as=http]`
//     (the alias keeps every call site byte-identical)
//   • any serve verb           → `[?lib 'cx-platform/http']`
//   • BOTH                     → both imports, the client one aliased
//     `<alias>-client`, and the client QNames in that window re-prefixed.
// The window a decision is taken over is the enclosing raw block `[#…#]` or
// triple-quoted string when the import sits inside one (a `.cxd` case, a
// `[?def]` example), and the whole file otherwise.

// ── registry/modules.cxd, read once ──────────────────────────────────────
// ModuleRow is one `[module …]` row: where the surface IS, and — in the
// `_to` fields — where #1427 puts it. Both this file's rewrite plan and the
// bundled-surface canary in vcx/tests read the registry through here, so
// neither can drift from the other's idea of what the declaration says.
pub struct ModuleRow {
pub:
	name       string
	ring       string
	ns         string
	ns_to      string
	kind       string
	spec       string
	spec_to    string
	corpus     string
	corpus_to  string
	source     string
	source_to  string
	code       string
	code_to    string
	half       string
	suite_ring string
	status     string
}

// parse_module_registry returns the `[module …]` rows and the `[move …]`
// pairs of registry/modules.cxd, in file order.
pub fn parse_module_registry(reg_src string) !([]ModuleRow, map[string]string) {
	doc := cx.parse(reg_src) or { return error('module registry does not parse: ${err}') }
	mut rows := []ModuleRow{}
	mut moves := map[string]string{}
	mut saw_registry := false
	for node in doc.elements {
		if !node.is_element() || node.element_head().name != 'module-registry' {
			continue
		}
		saw_registry = true
		for r in node.element().items {
			if !r.is_element() {
				continue
			}
			mut a := map[string]string{}
			for at in r.element().attrs {
				a[at.name] = cx.scalar_value_str_public(at.value)
			}
			match r.element_head().name {
				'move' {
					from := a['from'] or { '' }
					to := a['to'] or { '' }
					if from != '' && to != '' {
						moves[from] = to
					}
				}
				'module' {
					// A row with no name is not a row; the registry's own
					// lint is what says so, and skipping it here keeps this
					// parser from inventing a surface called ''.
					name := a['name'] or { '' }
					if name != '' {
						rows << ModuleRow{
							name: name
							ring: a['ring'] or { '' }
							ns: a['ns'] or { 'none' }
							ns_to: a['ns-to'] or { '' }
							kind: a['kind'] or { 'module' }
							spec: a['spec'] or { 'none' }
							spec_to: a['spec-to'] or { '' }
							corpus: a['corpus'] or { 'none' }
							corpus_to: a['corpus-to'] or { '' }
							source: a['source'] or { 'none' }
							source_to: a['source-to'] or { '' }
							code: a['code'] or { 'none' }
							code_to: a['code-to'] or { '' }
							half: a['half'] or { 'none' }
							suite_ring: a['suite-ring'] or { '' }
							status: a['status'] or { 'current' }
						}
					}
				}
				else {}
			}
		}
	}
	if !saw_registry {
		return error('module registry carries no [module-registry …] element (wrong file?)')
	}
	return rows, moves
}

// NsSplit is one `[split from= to= verb-prefix=]` declaration: a family of
// verbs leaving a module for a module of its own (RULED: RS-15). It is the
// third kind of move this tool knows, and the only one that cannot be read
// off a `[module]` row — a row states where a surface IS, and a split states
// that HALF of one surface's verbs are now another's. Like a `-to` column it
// is transient: the sweep that consumes it is the commit that deletes it, so
// a declaration cannot outlive the rewrite it describes.
pub struct NsSplit {
pub:
	from        string   // the resolver name the verbs leave
	to          string   // the resolver name they arrive under
	verb_prefix string   // the prefix that marks them, STRIPPED on arrival
	verbs       []string // …or the verbs by name, which keep their names
}

// NsPlan is the derived rewrite plan.
pub struct NsPlan {
pub mut:
	// old resolver name → new resolver name, for the plain renames.
	rename map[string]string
	// the http split; http_from == '' disables it.
	http_from   string
	http_client string
	http_serve  string
	// the SERVE half of http — the eleven verbs whose `$http-*` primitive
	// is implemented under vcx/platform (stdlib_http_serve.v,
	// http_h2_serve_notd_wasm32_emcc.v, serve_file.v). That list is not a
	// taste: it is where the dispatch already sits, which is what makes
	// `cx-platform/http` the module those verbs belong to and
	// `cx-stdlib/http-client` the module the other twenty-four do.
	serve_verbs []string
	// old artifact path → new artifact path, for the LINK pass (1427-a,
	// 1427-c, 1427-g). Derived the same way the rename set is: a row's
	// `spec=` / `corpus=` / `source=` name where the artifact IS and the
	// matching `-to` names where #1427 puts it, so the pair is the move.
	// Every prose link, every V comment citation and every script literal
	// that spells one of these paths is rewritten from the same
	// declaration the placement check reads, so a link and a placement can
	// never disagree.
	paths map[string]string
	// the verb-family splits, in registry order (RULED: RS-15).
	splits []NsSplit
	// retired resolver name → the spelling that replaced it (RULED: RS-4).
	// NOT derived from the registry: it is the loader's own refusal table
	// (stdlib_bundle.v, `retired_bundled_names`), so the sweep rewrites
	// exactly the names the binary refuses. Unlike `rename` it reaches ONLY
	// syntax — a `[?lib]` resolver literal, and a registry row's `ns=` — and
	// never a name written as a word: `cx-xap: serving tenant …` in a log
	// line is the product's name, not an import.
	retired map[string]string
}

// parse_module_splits returns the `[split …]` declarations of
// registry/modules.cxd, in file order. It is its own read rather than a
// third return value of parse_module_registry, so the two callers of that
// function keep the signature they were written against.
pub fn parse_module_splits(reg_src string) ![]NsSplit {
	doc := cx.parse(reg_src) or { return error('module registry does not parse: ${err}') }
	mut out := []NsSplit{}
	for node in doc.elements {
		if !node.is_element() || node.element_head().name != 'module-registry' {
			continue
		}
		for r in node.element().items {
			if !r.is_element() || r.element_head().name != 'split' {
				continue
			}
			mut a := map[string]string{}
			for at in r.element().attrs {
				a[at.name] = cx.scalar_value_str_public(at.value)
			}
			from := a['from'] or { '' }
			to := a['to'] or { '' }
			prefix := a['verb-prefix'] or { '' }
			verbs := (a['verbs'] or { '' }).fields()
			if from == '' || to == '' || (prefix == '' && verbs.len == 0) {
				return error('migrate-namespace: a [split …] needs from=, to= and either verb-prefix= or verbs= (got from=`${from}` to=`${to}` verb-prefix=`${prefix}` verbs=${verbs.len})')
			}
			if prefix != '' && verbs.len > 0 {
				return error('migrate-namespace: a [split …] states its verbs ONE way — verb-prefix= (stripped on arrival) or verbs= (a list, names kept), never both: ${from}')
			}
			if from == to {
				return error('migrate-namespace: a [split …] whose from= and to= are the same name moves nothing: ${from}')
			}
			out << NsSplit{
				from:        from
				to:          to
				verb_prefix: prefix
				verbs:       verbs
			}
		}
	}
	return out
}

// ns_plan_from_registry derives the plan from registry/modules.cxd: every
// row that declares `ns-to=cx-platform` renames out of `cx-stdlib/`, and the
// `http` row is the split. A row with no `ns-to` is not moving, and a row
// whose namespace is already its own (`cx-x`) is not a `cx-stdlib/` spelling
// at all — 1427-b renames `cx-stdlib/X` and nothing else. The reverse
// direction, `ns-to=cx-stdlib`, is RS-5's membership move INTO Ring 1 and
// renames `<ns>/X` to `cx-stdlib/X` from whichever namespace the row holds.
pub fn ns_plan_from_registry(reg_src string) !NsPlan {
	rows, moves := parse_module_registry(reg_src)!
	mut plan := NsPlan{
		rename: map[string]string{}
		serve_verbs: ['serve', 'listen', 'accept-iter', 'exchange-request', 'respond', 'stop',
			'sse', 'sse-publish', 'send-event', 'heartbeat', 'stream-open']
		paths: map[string]string{}
		splits: parse_module_splits(reg_src)!
		retired: retired_bundled_names()
	}
	// `[move from= to=]` — an artifact this cutover moves that no module row
	// implies. The link pass reads them; the placement check walks `module`
	// rows only and never sees them.
	for from, to in moves {
		if from != '' && to != '' && from != to {
			plan.paths[from] = to
		}
	}
	mut saw_http_client := false
	for r in rows {
		ns_add_path_moves(mut plan, r.spec, r.spec_to)
		ns_add_path_moves(mut plan, r.corpus, r.corpus_to)
		ns_add_path_moves(mut plan, r.source, r.source_to)
		if r.kind != 'module' {
			continue
		}
		// RS-5 (ledger/rulings_2026_09_21_repo_split_1589.md): a row that
		// declares `ns-to=cx-stdlib` moves INTO Ring 1 — from `cx-platform/`
		// for a membership move, from `cx-x/` for a graduation — and its
		// rename is read from the namespace the row holds TODAY. The row is
		// taken out of the platform reading below on purpose: a row leaving
		// cx-platform would otherwise also be read as a spent 1427-b rename
		// INTO it, and the two edit sets would swap the token back and forth.
		if r.ns_to == 'cx-stdlib' {
			if r.ns != 'none' && r.ns != 'cx-stdlib' {
				plan.rename['${r.ns}/${r.name}'] = 'cx-stdlib/${r.name}'
			}
			continue
		}
		// The row states the destination TWO ways across the cutover, and the
		// tool must read both: BEFORE the moves a Ring-2 row is
		// `ns=cx-stdlib ns-to=cx-platform`, and AFTER them the `-to` column
		// is spent and the row simply reads `ns=cx-platform`. 1427-j says an
		// open branch runs this tool once before its own merge — which is
		// AFTER the cutover, against the post-cutover registry — so a plan
		// derived from `ns-to` alone would refuse to build exactly when the
		// branch that needs it runs it.
		if r.ns_to == 'cx-platform' || r.ns == 'cx-platform' {
			if r.name == 'http' {
				plan.http_from = 'cx-stdlib/http'
				plan.http_serve = 'cx-platform/http'
			} else {
				plan.rename['cx-stdlib/${r.name}'] = 'cx-platform/${r.name}'
			}
		}
		if r.ns == 'cx-stdlib' && r.name == 'http-client' {
			plan.http_client = 'cx-stdlib/http-client'
			saw_http_client = true
		}
	}
	if plan.http_from != '' && !saw_http_client {
		return error('migrate-namespace: the registry declares a Ring-2 `http` but no Ring-1 `http-client` row — the split has no destination')
	}
	if plan.rename.len == 0 && plan.http_from == '' && plan.splits.len == 0 {
		return error('migrate-namespace: the registry declares no cx-platform module — nothing to migrate (wrong file?)')
	}
	return plan
}

// ns_plan_retired is the plan `cx --migrate-namespace --retired` runs: the
// retirement table and nothing else. It reads no registry, which is the
// point — a component repository holds no `registry/modules.cxd`, and what it
// owes at a pin bump is exactly the names the new binary refuses (RS-8: the
// mover ships the tool, the consumer runs it on its own tree).
pub fn ns_plan_retired() NsPlan {
	return NsPlan{
		rename:  map[string]string{}
		paths:   map[string]string{}
		retired: retired_bundled_names()
	}
}

// ns_add_path_moves records old→new for one dimension of one row: the
// column names where the artifact is, the `-to` where #1427 puts it, and a
// row with no `-to` is not moving that artifact at all. Nothing is derived:
// a path this pass rewrites is a path the registry spelled out, which is
// what keeps a link and a placement from ever disagreeing.
//
// Either field may name several whitespace-separated files (a row's `code=`
// does), and either may be the explicit `none` a row uses to spell an
// absence — a row whose artifact does not exist yet spells that column
// `none`, and `none` is not a move of anything that exists. (A row declared
// AHEAD of its artifacts says so with `status=planned` and names the
// destination in the column itself; there is nothing for this pass to
// rewrite there either, since no old path exists.)
fn ns_add_path_moves(mut plan NsPlan, from_field string, to_field string) {
	froms := from_field.fields().filter(it != '' && it != 'none')
	tos := to_field.fields().filter(it != '' && it != 'none')
	if froms.len == 0 || tos.len == 0 {
		return
	}
	for i, from in froms {
		if i >= tos.len {
			break
		}
		to := tos[i]
		if from == to {
			continue
		}
		// Two rows moving the same artifact to different places is a
		// registry mistake, not a rewrite; the first one wins and the
		// placement check is what catches the row that lost.
		if from in plan.paths {
			continue
		}
		plan.paths[from] = to
	}
}

struct NsEdit {
	from int
	to   int
	repl string
}

// ── the LINK pass ────────────────────────────────────────────────────────
// An artifact PATH is a path in every file kind that spells it — a prose
// link, a V comment citation, a shell glob, a Makefile prerequisite — so
// this pass is fixed-string and runs over all of them, ahead of whatever
// namespace pass the file kind gets. The boundary check is what makes it
// idempotent and keeps one path from eating a longer one that starts with
// it.
pub fn migrate_paths(src string, plan NsPlan) string {
	mut edits := []NsEdit{}
	for old, new in plan.paths {
		mut at := 0
		for {
			idx := src.index_after(old, at) or { break }
			end := idx + old.len
			if ns_path_continues(src, end) {
				at = end
				continue
			}
			edits << NsEdit{
				from: idx
				to: end
				repl: new
			}
			at = end
		}
	}
	if edits.len == 0 {
		return src
	}
	mut ordered := edits.clone()
	ordered.sort(a.from > b.from)
	mut out := src
	mut last := src.len + 1
	for e in ordered {
		if e.to > last {
			continue
		}
		out = out[..e.from] + e.repl + out[e.to..]
		last = e.from
	}
	return out
}

// ns_path_continues — does the byte at `at` carry the path further, so the
// match that ended there was only a PREFIX of a longer path?
//
// A name byte or a `/` always does. A `.` does only when a name byte follows
// it: `…/store.md.bak` is a different file and must not be rewritten, but
// `…/store.cxd.` at the end of a sentence is the path plus punctuation, and
// treating that period as part of the name is how a prose citation silently
// survives the cutover. Most of the paths this pass rewrites are cited in
// prose, so that case is the common one, not the edge.
fn ns_path_continues(src string, at int) bool {
	if at >= src.len {
		return false
	}
	c := src[at]
	if is_ns_name_byte(c) || c == `/` {
		return true
	}
	if c == `.` {
		return at + 1 < src.len && is_ns_name_byte(src[at + 1])
	}
	return false
}

// ── the PROSE pass ───────────────────────────────────────────────────────
// A namespace is spelled in two ways, and only one of them is CX syntax. The
// `[?lib]` directive is the one a program LOADS through, and `ns_edits` owns
// it. The other is the name itself, written in a spec's title and prose, in a
// module's `[; … ]` header comment, in a README table — `cx-stdlib/authz` as
// a word. 1427-a requires a moved spec's prose to name the module's new
// namespace, so the cutover reaches those too, and 1427-i already named the
// mechanism for an occurrence that is a NAME rather than CX syntax: the
// fixed-string token replace the V-literal pass uses. It is written once,
// here, and shared by the V, CX and document routes.
//
// The token boundary (`ns_token_spans`) is what keeps `cx-stdlib/http` from
// eating `cx-stdlib/http-client`, which is also what makes a second pass a
// no-op: nothing this pass emits still starts with `cx-stdlib/<ring-2 name>`.
//
// `http` is the 1427-e split and is not a plain rename, so it is decided the
// same way the directive is: by the verbs used in the WINDOW around the
// mention — the enclosing raw block or triple-quoted string, the whole file
// otherwise. Prose that names no client verb is prose about the module that
// keeps the name.
fn migrate_namespace_prose(src string, plan NsPlan) string {
	mut edits := []NsEdit{}
	for old, new in plan.rename {
		edits << ns_token_edits(src, old, new)
	}
	// A split's CALL SITES are anchored on `[?lib]` and were rewritten by the
	// text pass before this one runs, so what is left here is the other
	// spelling: a QName written as a NAME — `$xsp:auth-hello` in a spec
	// sentence, a fixture-plan table cell, a V comment citing the verb it
	// implements. 1427-i's answer for a name rather than syntax is the
	// fixed-string token replace, and it is the answer here too. It is
	// idempotent for the same reason the rest of this pass is: what it emits
	// (`$xsp-auth:hello`) no longer starts with the token it matched.
	edits << ns_split_token_edits(src, plan)
	if plan.http_from != '' {
		for e in ns_token_spans(src, plan.http_from) {
			win_from, win_to := ns_window(src, e.from)
			window := src[win_from..win_to]
			has_serve, has_client := ns_http_usage(window, 'http', plan.serve_verbs)
			target := if has_serve || !has_client { plan.http_serve } else { plan.http_client }
			edits << NsEdit{
				from: e.from
				to: e.to
				repl: target
			}
		}
	}
	if edits.len == 0 {
		return src
	}
	mut ordered := edits.clone()
	ordered.sort(a.from > b.from)
	mut out := src
	for e in ordered {
		out = out[..e.from] + e.repl + out[e.to..]
	}
	return out
}

// ── the RETIRED pass (RULED: RS-4) ──────────────────────────────────────
// A retired resolver name is rewritten where it is SYNTAX and nowhere else:
//
//   • the resolver literal of a `[?lib …]` directive — in a program, a raw
//     block, a fence, a triple-quoted example, a V string literal. The anchor
//     is the directive head: `[?lib`, whitespace, then the literal, quoted
//     '…' or "…", or \'…\' / \"…\" inside a V literal of the same quote.
//     The literal must be the WHOLE retired name, so `cx-xapper` and
//     `cx-fabric/extra` are not it.
//   • in a document (a `.cxd` row, a page), an `ns=` attribute whose value is
//     a retired name, which takes the NAMESPACE of the new spelling —
//     `[module name=fabric ns=cx-fabric]` becomes `ns=cx-platform`.
//
// A line that carries `migrate-namespace: keep` is left alone, and a file
// that carries `migrate-namespace: keep-file` is left alone whole. That is not a
// convenience: a corpus case that pins the REFUSAL of a retired spelling
// (xap-serve-011, fabric-041) must survive every later run of this tool over
// the tree it sits in, and 1427-j has open branches run the tool before they
// merge.
//
// No byte-level parse is pretended here beyond the head: the literal after
// `[?lib` is the whole of what the directive names, so there is nothing for a
// bracket matcher to add — and a bracket matcher is exactly what an escaped
// \' inside a V literal defeats.
const ns_keep_marker = 'migrate-namespace: keep'

// ns_keep_file_marker — the same, for a whole file: a file carrying it has no
// retired site to rewrite. It exists for the corpus that grades THIS pass
// (conformance/migrate_namespace.cxd) and its grader, whose inputs are
// retired spellings by construction — a run of the tool over the tree must
// not rewrite the fixtures that prove what the tool does.
const ns_keep_file_marker = 'migrate-namespace: keep-file'

// NsSite is one rewritten site, for the run's per-site report.
pub struct NsSite {
pub:
	line int    // 1-based line of the site in the file as it was read
	kind string // `[?lib]` or `ns=`
	old  string
	new  string
}

// ns_line_of — the 1-based line holding byte `off`, and whether that line
// carries the keep marker.
fn ns_line_of(src string, off int) (int, bool) {
	mut line := 1
	mut start := 0
	for i := 0; i < off && i < src.len; i++ {
		if src[i] == `\n` {
			line++
			start = i + 1
		}
	}
	mut end := off
	for end < src.len && src[end] != `\n` {
		end++
	}
	return line, src[start..end].contains(ns_keep_marker)
}

fn is_ns_space(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\r`
}

// ns_retired_lib_edits — the `[?lib]` literals naming a retired resolver.
fn ns_retired_lib_edits(src string, retired map[string]string) ([]NsEdit, []NsSite) {
	mut edits := []NsEdit{}
	mut sites := []NsSite{}
	if retired.len == 0 {
		return edits, sites
	}
	mut at := 0
	for {
		i := src.index_after('[?lib', at) or { break }
		at = i + 5
		mut j := i + 5
		if j >= src.len || !is_ns_space(src[j]) {
			continue
		}
		for j < src.len && is_ns_space(src[j]) {
			j++
		}
		mut escaped := false
		if j < src.len && src[j] == `\\` {
			escaped = true
			j++
		}
		if j >= src.len || (src[j] != `'` && src[j] != `"`) {
			continue
		}
		quote := src[j]
		start := j + 1
		mut k := start
		for k < src.len && src[k] != quote && src[k] != `\\` && src[k] != `\n` {
			k++
		}
		if k >= src.len {
			break
		}
		closed := if escaped {
			src[k] == `\\` && k + 1 < src.len && src[k + 1] == quote
		} else {
			src[k] == quote
		}
		if !closed {
			continue
		}
		name := src[start..k]
		at = k
		to := retired[name] or { continue }
		line, keep := ns_line_of(src, i)
		if keep {
			continue
		}
		edits << NsEdit{
			from: start
			to:   k
			repl: to
		}
		sites << NsSite{
			line: line
			kind: '[?lib]'
			old:  name
			new:  to
		}
	}
	return edits, sites
}

// ns_retired_attr_edits — a document's `ns=` attributes naming a retired
// resolver. The value may be bare or quoted; the byte before `ns=` must end a
// token, so `xmlns=` and `data-ns=` are not it.
fn ns_retired_attr_edits(src string, retired map[string]string) ([]NsEdit, []NsSite) {
	mut edits := []NsEdit{}
	mut sites := []NsSite{}
	mut at := 0
	for {
		i := src.index_after('ns=', at) or { break }
		at = i + 3
		if i > 0 && !is_ns_space(src[i - 1]) && src[i - 1] != `[` {
			continue
		}
		mut v := i + 3
		mut quote := u8(0)
		if v < src.len && (src[v] == `'` || src[v] == `"`) {
			quote = src[v]
			v++
		}
		mut e := v
		for e < src.len && is_ns_name_byte(src[e]) {
			e++
		}
		if quote != 0 {
			if e >= src.len || src[e] != quote {
				continue
			}
		} else if e < src.len && !is_ns_space(src[e]) && src[e] != `]` {
			continue
		}
		name := src[v..e]
		to := retired[name] or { continue }
		line, keep := ns_line_of(src, i)
		if keep {
			continue
		}
		ns := to.all_before_last('/')
		edits << NsEdit{
			from: v
			to:   e
			repl: ns
		}
		sites << NsSite{
			line: line
			kind: 'ns='
			old:  name
			new:  ns
		}
	}
	return edits, sites
}

// ns_retired_pass returns the file with every retired site rewritten, and the
// sites in file order. `doc` admits the `ns=` reading, which is a registry
// row's and never a program's.
fn ns_retired_pass(src string, plan NsPlan, doc bool) (string, []NsSite) {
	if src.contains(ns_keep_file_marker) {
		return src, []NsSite{}
	}
	mut edits, mut sites := ns_retired_lib_edits(src, plan.retired)
	if doc {
		ae, asites := ns_retired_attr_edits(src, plan.retired)
		edits << ae
		sites << asites
	}
	if edits.len == 0 {
		return src, sites
	}
	mut ordered := edits.clone()
	ordered.sort(a.from > b.from)
	mut out := src
	for e in ordered {
		out = out[..e.from] + e.repl + out[e.to..]
	}
	sites.sort(a.line < b.line)
	return out, sites
}

// migrate_retired_sites reports the retired sites a file carries, in file
// order, with the same scan that rewrites them — so the report and the
// rewrite cannot describe different edits. `kind` is the file route: `v`,
// `cx` or `doc`.
pub fn migrate_retired_sites(src string, plan NsPlan, kind string) []NsSite {
	_, sites := ns_retired_pass(src, plan, kind == 'doc')
	return sites
}

// migrate_namespace rewrites a whole CX program and refuses to emit a
// result that no longer parses.
pub fn migrate_namespace(src string, plan NsPlan) !string {
	retired, _ := ns_retired_pass(src, plan, false)
	out := migrate_paths(migrate_namespace_prose(migrate_namespace_text(retired, plan)!,
		plan), plan)
	if out == src {
		return src
	}
	prog_canon(out) or {
		return error('migrate-namespace: rewrite no longer parses as a program (refusing to emit): ${err}')
	}
	return out
}

// migrate_namespace_doc rewrites a `.cxd` fixture document or a `.md`
// page. Both carry CX inside raw blocks, fences and quoted strings rather
// than as one program, so there is no whole-file parse oracle; the
// conformance and docs steps are the backstop.
pub fn migrate_namespace_doc(src string, plan NsPlan) !string {
	retired, _ := ns_retired_pass(src, plan, true)
	return migrate_paths(migrate_namespace_prose(migrate_namespace_text(retired, plan)!,
		plan), plan)
}

// migrate_namespace_text is the shared pass.
fn migrate_namespace_text(src string, plan NsPlan) !string {
	edits := ns_edits(src, plan)!
	if edits.len == 0 {
		return src
	}
	mut ordered := edits.clone()
	ordered.sort(a.from > b.from)
	mut out := src
	mut last := src.len + 1
	mut applied := NsEdit{
		from: -1
		to:   -1
	}
	for e in ordered {
		// Two `[?lib]` heads whose window is the WHOLE FILE — a `.md` page
		// that imports the same module twice — each report the same QName
		// sites, so the same edit is produced twice. An exact duplicate is
		// a no-op, not a conflict; only a genuine OVERLAP is refused.
		if e.from == applied.from && e.to == applied.to && e.repl == applied.repl {
			continue
		}
		if e.to > last {
			return error('migrate-namespace: overlapping rewrites at byte ${e.from} (refusing to emit)')
		}
		out = out[..e.from] + e.repl + out[e.to..]
		last = e.from
		applied = e
	}
	return out
}

// ns_edits walks the source for `[?lib` directives and produces the byte
// edits. Nothing else in the file is looked at.
fn ns_edits(src string, plan NsPlan) ![]NsEdit {
	s := src.bytes()
	mut edits := []NsEdit{}
	mut i := 0
	for i + 5 <= s.len {
		if !(s[i] == `[` && src[i..i + 5] == '[?lib') {
			i++
			continue
		}
		// `[?lib` must be a whole token: the next byte is whitespace or `]`.
		if i + 5 < s.len && !is_ns_sep(s[i + 5]) {
			i++
			continue
		}
		close := match_bracket(s, i) or {
			// an unbalanced `[?lib` is not this tool's to diagnose; the
			// file's own parse step says so.
			i++
			continue
		}
		// the first quoted literal inside the element is the resolver name.
		mut q := i + 5
		for q < close && s[q] != `'` && s[q] != `"` {
			q++
		}
		if q >= close {
			i = close + 1
			continue
		}
		quote := s[q]
		mut e := q + 1
		for e < close && s[e] != quote {
			e++
		}
		if e >= close {
			i = close + 1
			continue
		}
		path := src[q + 1..e]
		if sp := ns_split_for(plan, path) {
			split_edits := ns_split_edits(src, i, close, q, e, quote, sp, plan)
			if split_edits.len > 0 {
				edits << split_edits
				i = close + 1
				continue
			}
			// The split owes this window nothing — it reaches no leaving
			// verb — so the import falls through to whatever plain rename
			// the row itself declares. Both halves of `authz` move in one
			// sweep, and a decide-only program must still take the Ring-1
			// namespace.
		}
		if renamed := plan.rename[path] {
			edits << NsEdit{
				from: q + 1
				to: e
				repl: renamed
			}
			i = close + 1
			continue
		}
		if plan.http_from != '' && path == plan.http_from {
			head := src[i..close + 1]
			alias := ns_alias_of(head, path)
			win_from, win_to := ns_window(src, i)
			window := src[win_from..win_to]
			has_serve, has_client := ns_http_usage(window, alias, plan.serve_verbs)
			if has_serve && has_client {
				client_alias := '${alias}-client'
				rest := src[e + 1..close] // whatever follows the literal in the head
				mut repl := '[?lib ${rune(quote)}${plan.http_serve}${rune(quote)}${rest}]'
				repl += '\n[?lib ${rune(quote)}${plan.http_client}${rune(quote)} as=${client_alias}]'
				edits << NsEdit{
					from: i
					to: close + 1
					repl: repl
				}
				for qn in ns_qname_sites(window, alias) {
					if qn.verb in plan.serve_verbs {
						continue
					}
					edits << NsEdit{
						from: win_from + qn.from
						to: win_from + qn.to
						repl: client_alias
					}
				}
			} else if has_serve || !has_client {
				edits << NsEdit{
					from: q + 1
					to: e
					repl: plan.http_serve
				}
			} else {
				mut repl := plan.http_client
				edits << NsEdit{
					from: q + 1
					to: e
					repl: repl
				}
				if !ns_head_binds_alias(head) {
					edits << NsEdit{
						from: close
						to: close
						repl: ' as=${alias}'
					}
				}
			}
		}
		i = close + 1
	}
	return edits
}

// ns_split_for — the split declaration whose `from` this resolver name is,
// or none. A name is at most one split's source: two declarations taking the
// same module apart would each need to know the other's verbs, and the
// registry states one move at a time.
fn ns_split_for(plan NsPlan, path string) ?NsSplit {
	for sp in plan.splits {
		if sp.from == path {
			return sp
		}
	}
	return none
}

// ns_split_edits — the byte edits one `[?lib '<from>' …]` head owes a split.
//
// The decision is taken over the same WINDOW the http split uses (the
// enclosing raw block or triple-quoted string; the whole file otherwise),
// because that window is the program the import belongs to. Three outcomes,
// and they are the three the verbs decide:
//
//   • the window reaches only the leaving family → the import IS the new
//     module: the whole head is replaced, and the alias it bound goes with
//     it, because every call site in the window is about to be re-prefixed
//   • it reaches both families → the head stays exactly as written and a
//     second `[?lib '<to>']` is inserted after it, so the verbs that did not
//     leave keep resolving through the author's own alias
//   • it reaches neither, or only the verbs that stay → nothing is owed
//
// The arriving module binds its own last segment as the prefix (`xsp-auth`)
// rather than inheriting the alias, which is what makes `[$xsp:auth-hello]`
// read `[$xsp-auth:hello]` afterwards: the QName rewrite is ONE edit per
// site, spanning the alias, the colon and the prefix the verb sheds.
fn ns_split_edits(src string, head_at int, close int, q int, e int, quote u8, sp NsSplit, plan NsPlan) []NsEdit {
	head := src[head_at..close + 1]
	alias := ns_alias_of(head, sp.from)
	win_from, win_to := ns_window(src, head_at)
	window := src[win_from..win_to]
	sites := ns_qname_sites(window, alias)
	mut has_leaving := false
	mut has_staying := false
	for qn in sites {
		if qn.verb == '' {
			continue
		}
		if ns_split_leaves(sp, qn.verb) {
			has_leaving = true
		} else {
			has_staying = true
		}
	}
	if !has_leaving {
		return []NsEdit{}
	}
	to_alias := sp.to.all_after_last('/')
	mut edits := []NsEdit{}
	if has_staying {
		// The import that stays keeps the author's alias and takes whatever
		// plain rename its own row declares, so one sweep moves both halves.
		if renamed := plan.rename[sp.from] {
			edits << NsEdit{
				from: q + 1
				to:   e
				repl: renamed
			}
		}
		edits << NsEdit{
			from: close + 1
			to:   close + 1
			repl: '\n[?lib ${rune(quote)}${sp.to}${rune(quote)}]'
		}
	} else {
		edits << NsEdit{
			from: head_at
			to:   close + 1
			repl: '[?lib ${rune(quote)}${sp.to}${rune(quote)}]'
		}
	}
	for qn in sites {
		if !ns_split_leaves(sp, qn.verb) {
			continue
		}
		edits << NsEdit{
			from: win_from + qn.from
			to:   win_from + qn.to + 1 + sp.verb_prefix.len
			repl: '${to_alias}:'
		}
	}
	return edits
}

// ns_split_leaves — is this verb one of the ones moving? A split states its
// verbs one way or the other: a PREFIX, which the arriving module sheds, or a
// LIST, whose names are unchanged on the far side.
fn ns_split_leaves(sp NsSplit, verb string) bool {
	if sp.verb_prefix != '' {
		return verb.starts_with(sp.verb_prefix)
	}
	return verb in sp.verbs
}

fn is_ns_sep(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `]`
}

fn is_ns_name_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c == `_`
		|| c == `-`
}

// ns_head_binds_alias — does this `[?lib …]` head already bind a prefix
// explicitly? Both spellings exist in the tree: `as=NAME` and `:as NAME`.
fn ns_head_binds_alias(head string) bool {
	return head.contains(' as=') || head.contains(':as ')
}

// ns_lib_head_span returns the `[?lib …]` element containing `off`, bounded to
// [lo, hi) so a scan inside a V string literal cannot walk out of it and claim
// a bracket belonging to the surrounding V code. Returns (-1, -1) when the
// token is not inside one — a bare `cx-stdlib/http` in prose or in a comment,
// which the token rewrite still reaches and which binds nothing.
fn ns_lib_head_span(src string, off int, lo int, hi int) (int, int) {
	mut i := off
	for i >= lo {
		if src[i] == `[` && i + 5 <= hi && src[i..i + 5] == '[?lib' {
			break
		}
		if src[i] == `]` && i != off {
			return -1, -1
		}
		i--
	}
	if i < lo {
		return -1, -1
	}
	mut j := off
	for j < hi && src[j] != `]` {
		j++
	}
	if j >= hi {
		return -1, -1
	}
	return i, j + 1
}

// ns_alias_of returns the prefix the import binds: the explicit one when
// the head carries it, otherwise the resolver name's last segment.
fn ns_alias_of(head string, path string) string {
	if idx := head.index(':as ') {
		mut j := idx + 4
		for j < head.len && (head[j] == ` ` || head[j] == `\t`) {
			j++
		}
		mut k := j
		for k < head.len && is_ns_name_byte(head[k]) {
			k++
		}
		if k > j {
			return head[j..k]
		}
	}
	if idx := head.index(' as=') {
		mut j := idx + 4
		mut k := j
		for k < head.len && is_ns_name_byte(head[k]) {
			k++
		}
		if k > j {
			return head[j..k]
		}
	}
	return path.all_after_last('/')
}

// ns_window returns the span a usage decision is taken over: the innermost
// raw block `[#…#]` or triple-quoted string containing `off`, and the whole
// source when it is in neither. A `.cxd` case and a `[?def]` example are
// each their own program; the file they sit in is not.
fn ns_window(src string, off int) (int, int) {
	s := src.bytes()
	mut best_from := 0
	mut best_to := src.len
	mut found := false
	// raw blocks
	mut i := 0
	for i + 1 < s.len {
		if s[i] == `[` && s[i + 1] == `#` {
			from := i + 2
			mut j := from
			for j + 1 < s.len && !(s[j] == `#` && s[j + 1] == `]`) {
				j++
			}
			if from <= off && off < j {
				if !found || from > best_from {
					best_from = from
					best_to = j
					found = true
				}
			}
			i = if j + 2 > i { j + 2 } else { i + 2 }
			continue
		}
		i++
	}
	// triple-quoted strings
	i = 0
	for i + 2 < s.len {
		if s[i] == `"` && s[i + 1] == `"` && s[i + 2] == `"` {
			from := i + 3
			mut j := from
			for j + 2 < s.len && !(s[j] == `"` && s[j + 1] == `"` && s[j + 2] == `"`) {
				j++
			}
			if from <= off && off < j {
				if !found || from > best_from {
					best_from = from
					best_to = j
					found = true
				}
			}
			i = j + 3
			continue
		}
		i++
	}
	return best_from, best_to
}

struct NsQName {
	from int // byte offset of the prefix inside the window
	to   int
	verb string
}

// ns_qname_sites finds every `$<alias>:<verb>` in the window and reports
// the span of the PREFIX plus the verb it reaches.
fn ns_qname_sites(window string, alias string) []NsQName {
	s := window.bytes()
	mut out := []NsQName{}
	mut i := 0
	for i < s.len {
		if s[i] != `$` {
			i++
			continue
		}
		start := i + 1
		mut j := start
		for j < s.len && is_ns_name_byte(s[j]) {
			j++
		}
		if j >= s.len || s[j] != `:` {
			i = if j > i { j } else { i + 1 }
			continue
		}
		if window[start..j] != alias {
			i = j + 1
			continue
		}
		mut k := j + 1
		for k < s.len && is_ns_name_byte(s[k]) {
			k++
		}
		out << NsQName{
			from: start
			to: j
			verb: window[j + 1..k]
		}
		i = k
	}
	return out
}

// ns_http_usage — does this window reach the serve half, the client half,
// or both, through `alias`?
fn ns_http_usage(window string, alias string, serve_verbs []string) (bool, bool) {
	mut has_serve := false
	mut has_client := false
	for qn in ns_qname_sites(window, alias) {
		if qn.verb in serve_verbs {
			has_serve = true
		} else if qn.verb != '' {
			has_client = true
		}
	}
	return has_serve, has_client
}

// ── the V string-literal pass ────────────────────────────────────────────
// The `cx-stdlib/<x>` inside a V string literal is a PATH TOKEN, not CX
// syntax: the file around it is V, so there is no CX parse to anchor on and
// none is pretended. The replacement is fixed-string and boundary-checked —
// the byte after the token must not continue a name, so `cx-stdlib/http`
// can never eat `cx-stdlib/http-client` on a second run (idempotence).
//
// `cx-stdlib/http` still takes the split decision, and takes it the same
// way: over the enclosing V string literal when the token sits inside one,
// which is the program the literal carries.
pub fn migrate_namespace_v(src_in string, plan NsPlan) !string {
	// The retired pass runs first and on its own: its anchor is the `[?lib`
	// head, which it reads in every quoting a V literal can give it, and what
	// it emits is no key of `rename`.
	src, _ := ns_retired_pass(src_in, plan, false)
	mut edits := []NsEdit{}
	for old, new in plan.rename {
		edits << ns_token_edits(src, old, new)
	}
	// A V file names a split's verbs in the comment above the dispatch arm
	// that implements them (`// [$xsp:auth-hello OPTS] → M1`). That is the
	// same NAME spelling the prose pass takes, and a comment left citing a
	// call that no longer resolves is the drift this sweep exists to close.
	edits << ns_split_token_edits(src, plan)
	if plan.http_from != '' {
		for e in ns_token_spans(src, plan.http_from) {
			from_v, to_v := ns_v_literal_window(src, e.from)
			window := src[from_v..to_v]
			head_from, head_to := ns_lib_head_span(src, e.from, from_v, to_v)
			// The prefix the import BINDS decides which half the literal
			// uses, and it is not always `http`: `[?lib 'cx-stdlib/http'
			// :as h]` with `[$h:post …]` is client-only, and reading the
			// window for `http:` QNames saw none, called it server-side and
			// sent it to cx-platform — where `$h:post` resolves nothing. The
			// CX pass always read the real alias; this one now does too.
			alias := if head_from < 0 {
				'http'
			} else {
				ns_alias_of(src[head_from..head_to], plan.http_from)
			}
			has_serve, has_client := ns_http_usage(window, alias, plan.serve_verbs)
			target := if has_serve || !has_client { plan.http_serve } else { plan.http_client }
			edits << NsEdit{
				from: e.from
				to: e.to
				repl: target
			}
			// The CX pass gives a client-only import `as=http` so the call
			// sites do not move (1427-e). The V pass owed the same program
			// and did not give it: it rewrote the token and left
			// `[?lib 'cx-stdlib/http-client']` beside `[$http:get …]`, an
			// import that resolves with call sites that do not — the
			// E_NO_CALLABLE the post-merge run on 100989e09 found. An
			// explicit alias is the author's and is kept; a serving literal
			// gains nothing, because the serve half kept the name `http`.
			if target != plan.http_client || head_from < 0 {
				continue
			}
			if ns_head_binds_alias(src[head_from..head_to]) {
				continue
			}
			edits << NsEdit{
				from: head_to - 1
				to: head_to - 1
				repl: ' as=http'
			}
		}
	}
	if edits.len == 0 {
		return migrate_paths(src, plan)
	}
	mut ordered := edits.clone()
	ordered.sort(a.from > b.from)
	mut out := src
	for e in ordered {
		out = out[..e.from] + e.repl + out[e.to..]
	}
	return migrate_paths(out, plan)
}

fn ns_token_edits(src string, old string, new string) []NsEdit {
	mut out := []NsEdit{}
	for e in ns_token_spans(src, old) {
		out << NsEdit{
			from: e.from
			to: e.to
			repl: new
		}
	}
	return out
}

// ns_split_token_edits — the split's NAME spelling, for the passes that see
// prose rather than syntax (the .md/.cxd prose pass and the V pass, whose
// files carry the verb in a comment). `$<from>:<prefix>` becomes `$<to>:`.
fn ns_split_token_edits(src string, plan NsPlan) []NsEdit {
	mut out := []NsEdit{}
	for sp in plan.splits {
		from_alias := sp.from.all_after_last('/')
		to_alias := sp.to.all_after_last('/')
		if sp.verb_prefix != '' {
			// A PREFIX split: `$xsp:auth-` opens every leaving verb, so one
			// token covers the family and the shed prefix is the span.
			for e in ns_token_spans_raw(src, '\$${from_alias}:${sp.verb_prefix}') {
				out << NsEdit{
					from: e.from
					to:   e.to
					repl: '\$${to_alias}:'
				}
			}
			continue
		}
		// A LIST split: only the named verbs move, and `$authz:` alone would
		// take the ones that stay. Each verb is its own token, and the byte
		// after it must not continue a name — `check` must not eat
		// `checkpoint`.
		for v in sp.verbs {
			for e in ns_token_spans(src, '\$${from_alias}:${v}') {
				out << NsEdit{
					from: e.from
					to:   e.to
					repl: '\$${to_alias}:${v}'
				}
			}
		}
	}
	return out
}

// ns_token_spans_raw — every occurrence of `tok`, with NO trailing boundary
// check. `ns_token_spans` refuses a match a name byte continues, because a
// module name is a whole token there; a split's QName prefix is deliberately
// the OPENING of a longer name (`$xsp:auth-` ahead of `hello`), so the
// boundary rule that keeps `cx-stdlib/http` off `cx-stdlib/http-client` would
// reject every match here.
fn ns_token_spans_raw(src string, tok string) []NsEdit {
	mut out := []NsEdit{}
	mut at := 0
	for {
		idx := src.index_after(tok, at) or { break }
		end := idx + tok.len
		out << NsEdit{
			from: idx
			to:   end
			repl: ''
		}
		at = end
	}
	return out
}

fn ns_token_spans(src string, tok string) []NsEdit {
	mut out := []NsEdit{}
	mut at := 0
	for {
		idx := src.index_after(tok, at) or { break }
		end := idx + tok.len
		if end < src.len && is_ns_name_byte(src[end]) {
			at = end
			continue
		}
		out << NsEdit{
			from: idx
			to: end
			repl: ''
		}
		at = end
	}
	return out
}

// ns_v_literal_window — the V string literal containing `off`, or the whole
// file when the token is not inside one (a comment, say).
fn ns_v_literal_window(src string, off int) (int, int) {
	s := src.bytes()
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `'` || c == `"` {
			from := i + 1
			mut j := from
			for j < s.len && s[j] != c {
				if s[j] == `\\` && j + 1 < s.len {
					j += 2
					continue
				}
				j++
			}
			if from <= off && off < j {
				return from, j
			}
			i = j + 1
			continue
		}
		i++
	}
	return 0, src.len
}
