@[has_globals]
module code

import os

// module_keep.v — cx-private#2052: the defs of each carried module a built
// executable's program can name.
//
// A module scope registered a closure for every def of the module (a stub and
// its LazyDef in a built executable: about 400 bytes a def), and a built
// program calls a few of them: fasta carries 162 defs and names 16. `cx build`
// computes, from the texts it carries, the defs the program's code can name
// (module_kept_defs) and writes them into the payload (payload_keep_key); the
// executable's ensure_module_scope registers those and no other. The module's
// heads stay whole, so whatever reads a module's declarations (its members,
// its docs, a refusal's list) reads what it read before.
//
// The set is closed under every way a def is reached from the program's text:
//   - a ROOT is the program's text (its strings and the comments inside its
//     forms too; not a top-level `[; … ]` comment: keep_program_roots) and
//     every top-level form of every carried module that is neither a [?def],
//     a doc form (`[module-doc …]`, `[fn-doc …]`), a `[; … ]` comment nor a
//     `[# … #]` prose block: its [?lib]s (an `[only …]` alias), its consts,
//     every other directive and plain form;
//   - a def is kept when its name occurs as a whole word (bounded by
//     characters that are not letters, digits, '-' or '_') in a root or in
//     the [?def] form of a kept def of ANY carried module — its body, its
//     clauses ([compensates …], a `validate-with`), its parameter defaults;
//   - a def whose name has any other character is always kept.
// A name occurs in the text that calls it in every form a call takes: `$name`,
// `$alias:name`, a string naming it. A call built at run time from pieces of a
// string goes through an eval entry (`[?eval]`, `cx:eval`, `cx:eval-tree`,
// `cx:render`): a program whose roots or kept defs name one keeps every def
// (module_kept_defs answers none).

pub const payload_keep_key = '\x00module-keep'

// KeptNames: one carried module's kept defs (g_payload_keep)
struct KeptNames {
	names []string
}

// g_payload_keep: a built executable's kept defs, module payload key -> names
// (set_bundled_modules); empty everywhere else, where every def is registered
__global g_payload_keep = map[string]KeptNames{}

// module_keep_set installs a built executable's kept defs (set_bundled_modules)
fn module_keep_set(keep map[string][]string) {
	mut m := map[string]KeptNames{}
	for k, names in keep {
		m[k] = KeptNames{
			names: names
		}
	}
	g_payload_keep = m.move()
}

const keep_eval_words = ['eval', 'eval-tree', 'render']

fn keep_name_char(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
		|| c == `-` || c == `_`
}

// keep_words adds to `out` every maximal run of name characters in `text`
fn keep_words(text string, mut out map[string]bool) {
	mut i := 0
	for i < text.len {
		if !keep_name_char(text[i]) {
			i++
			continue
		}
		j := i
		for i < text.len && keep_name_char(text[i]) {
			i++
		}
		out[text[j..i]] = true
	}
}

fn keep_plain_name(name string) bool {
	if name.len == 0 {
		return false
	}
	for c in name {
		if !keep_name_char(c) {
			return false
		}
	}
	return true
}

// keep_def_name is the name a `[?def NAME …]` span declares
fn keep_def_name(text string) string {
	mut i := '[?def'.len
	for i < text.len && (text[i] == ` ` || text[i] == `\t` || text[i] == `\n` || text[i] == `\r`) {
		i++
	}
	j := i
	for i < text.len && text[i] != ` ` && text[i] != `\t` && text[i] != `\n` && text[i] != `\r`
		&& text[i] != `[` && text[i] != `]` && text[i] != `(` {
		i++
	}
	return text[j..i]
}

fn keep_doc_span(text string) bool {
	return text.starts_with('[module-doc') || text.starts_with('[fn-doc') || text.starts_with('[#')
		|| text.starts_with('[;')
}

struct KeepDef {
	key  string
	name string
	text string
}

// keep_program_roots answers the program's text without its top-level
// `[; … ]` comments (cx-home/cx-core-code#268): a comment calls nothing, and a
// word of its prose kept the def of that name — reverse-complement's run.cx
// says "the graded case calls main directly", which kept `main`, the regex
// path's entry, and through it the module's two compiled patterns. The scan is
// the module loader's (module_loader_scan_spans: a `[;` between top-level forms
// is a comment, depth-aware over nested brackets); everything else — the forms,
// their strings and the comments inside them, a bare token, a `#` line — stays.
// A text the scan refuses is answered whole, and so is one with a quote
// between its top-level forms: a bare string there may hold a `[;` that opens
// no comment.
fn keep_program_roots(prog_src string) string {
	spans := module_loader_scan_spans(prog_src) or { return prog_src }
	mut out := []u8{cap: prog_src.len}
	mut at := 0
	for sp in spans {
		if sp.start < at || sp.start + sp.text.len > prog_src.len {
			return prog_src
		}
		if !keep_gap(prog_src[at..sp.start], mut out) {
			return prog_src
		}
		out << sp.text.bytes()
		at = sp.start + sp.text.len
	}
	if !keep_gap(prog_src[at..], mut out) {
		return prog_src
	}
	return out.bytestr()
}

// keep_gap appends GAP (the text between two top-level forms) without its
// `[; … ]` comments; a `#` line is taken whole, as the scan reads it. false
// when the gap holds a quote outside a comment and a `#` line.
fn keep_gap(gap string, mut out []u8) bool {
	mut i := 0
	for i < gap.len {
		c := gap[i]
		if c == `#` {
			for i < gap.len && gap[i] != `\n` {
				out << gap[i]
				i++
			}
			continue
		}
		if c == `[` && i + 1 < gap.len && gap[i + 1] == `;` {
			mut depth := 1
			i += 2
			for i < gap.len && depth > 0 {
				if gap[i] == `[` {
					depth++
				} else if gap[i] == `]` {
					depth--
				}
				i++
			}
			out << ` `
			continue
		}
		if c == `'` || c == `"` || c == `\`` {
			return false
		}
		out << c
		i++
	}
	return true
}

// keep_const_name is the name a `[?const NAME …]` span declares
fn keep_const_name(text string) string {
	mut i := '[?const'.len
	for i < text.len && (text[i] == ` ` || text[i] == `\t` || text[i] == `\n` || text[i] == `\r`) {
		i++
	}
	j := i
	for i < text.len && text[i] != ` ` && text[i] != `\t` && text[i] != `\n` && text[i] != `\r`
		&& text[i] != `[` && text[i] != `]` && text[i] != `(` {
		i++
	}
	return text[j..i]
}

// module_kept_defs answers, for each carried module (its payload key -> its
// text) that has a def the program cannot name, the sorted names of the defs
// it can; a module whose every def is kept has no entry. none when the program
// can build a call at run time (an eval entry is named): every def is kept.
pub fn module_kept_defs(prog_src string, modules map[string]string) ?map[string][]string {
	keep, _ := module_kept_defs_unread(prog_src, modules, map[string][]string{})?
	return keep
}

// module_kept_defs_unread is module_kept_defs with the consts nothing reads
// (cx-home/cx-core-code#268, const_unread.v): PURE names, by module payload
// key, the consts whose evaluation the --native training run found without
// effect (const_unread_record). Such a const is a root only once its name
// occurs, as a def is kept: in the program, in another root, in a kept def or
// in a const that is read. The second answer is the consts of PURE no text
// names, by module payload key (sorted): the executable does not evaluate
// them, and the defs only they name are not kept.
pub fn module_kept_defs_unread(prog_src string, modules map[string]string, pure map[string][]string) ?(map[string][]string, map[string][]string) {
	mut defs := []KeepDef{}
	// the pure consts: read (kept) once named, as a def
	mut consts := []KeepDef{}
	mut roots := []KeepDef{}
	mut total := map[string]int{}
	mut ctx := KeepCtx{}
	for key, text in modules {
		if key.starts_with('\x00') {
			continue
		}
		spans := module_loader_scan_spans(text) or {
			// a module the scan refuses is refused by its load: nothing is narrowed
			return none
		}
		for sp in spans {
			if sp.kind == .def {
				name := keep_def_name(sp.text)
				defs << KeepDef{
					key:  key
					name: name
					text: sp.text
				}
				total[key]++
			} else if sp.kind == .const_ && key in pure && keep_plain_name(keep_const_name(sp.text))
				&& keep_const_name(sp.text) in pure[key] {
				consts << KeepDef{
					key:  key
					name: keep_const_name(sp.text)
					text: sp.text
				}
			} else if !keep_doc_span(sp.text) {
				roots << KeepDef{
					key:  key
					text: sp.text
				}
			}
		}
	}
	if keep_alias_on {
		ctx = keep_ctx_of(prog_src, modules, defs)
	}
	mut words := map[string]bool{}
	ctx.scan(keep_program_roots(prog_src), '', -1, mut words)
	for r in roots {
		ctx.scan(r.text, r.key, -1, mut words)
	}
	mut kept := []bool{len: defs.len}
	mut read := []bool{len: consts.len}
	mut changed := true
	for changed {
		changed = false
		for i, d in defs {
			if kept[i] {
				continue
			}
			if !keep_plain_name(d.name) || d.name in words || ctx.named(d.key, d.name) {
				kept[i] = true
				changed = true
				ctx.scan(d.text, d.key, keep_def_name_at(d.text), mut words)
			}
		}
		for i, c in consts {
			if read[i] {
				continue
			}
			if c.name in words {
				read[i] = true
				changed = true
				ctx.scan(c.text, c.key, -1, mut words)
			}
		}
	}
	for w in keep_eval_words {
		if w in words || w in ctx.seen {
			return none
		}
	}
	mut out := map[string][]string{}
	mut n := map[string]int{}
	for i, d in defs {
		if kept[i] {
			n[d.key]++
		}
	}
	for i, d in defs {
		if kept[i] && n[d.key] < total[d.key] {
			out[d.key] << d.name
		}
	}
	for key, _ in total {
		if n[key] == 0 {
			// a carried module none of whose defs is named: its scope is empty
			out[key] = []string{}
		}
	}
	for key, mut names in out {
		names.sort()
		out[key] = names
	}
	mut unread := map[string][]string{}
	for i, c in consts {
		if !read[i] && c.name !in unread[c.key] {
			unread[c.key] << c.name
		}
	}
	for key, mut names in unread {
		names.sort()
		unread[key] = names
	}
	return out, unread
}

// cx-home/cx-core-code#268: a call names the module its def is in.
//
// A def was kept when its bare name stood as a word in any root or kept def
// of ANY module, so reverse-complement's `[$str:replace …]` kept cx-stdlib/re's
// `replace` (and strings' own `split-limit` kept re's), whose text calls
// `$re-replace`: the build linked RE2 into a program that calls no pattern
// (seven resident pages of an idle 4.4 MB on box-2 arm64). Three readings of a
// word now name less than every module:
//   - `$alias:name`, where every `[?lib … as=alias]` of the closure (the
//     program's and every carried module's, a doc example's too) names one
//     and the same carried module, that module has a def `name` and writes no
//     `[only …]`: the def of THAT module (the alias reads its module's own
//     members: scope_alias_member_ptr);
//   - `$name` in a text of a module that has a def `name` and writes no
//     `[only …]`: the module's own def (a bare name reads the module's scope);
//   - the name a kept `[?def name …]` declares, where it declares it: no call.
// Every other word — a plain word, a string's, a `$name` no def of its module
// has, an alias two [?lib]s give two modules, any `[?lib` form this file does
// not read — names every module's def of that name, as before.
// CX_KEEP_ALIAS=0 at the build reads every word that way (the A/B arm).
const keep_alias_on = os.getenv('CX_KEEP_ALIAS') != '0'

struct KeepCtx {
mut:
	// alias -> the one carried module (payload key) every [?lib] gives it
	aliases map[string]string
	// module payload key -> its def names; no entry for a module that writes
	// `[only`
	own map[string]map[string]bool
	// the defs named in their module: '<key>\x01<name>'
	tw map[string]bool
	// every word a scanned text holds (the eval entries are read here)
	seen map[string]bool
}

fn (c &KeepCtx) named(key string, name string) bool {
	return c.tw.len > 0 && '${key}\x01${name}' in c.tw
}

// keep_def_name_at is the offset of the name a `[?def NAME …]` span declares
fn keep_def_name_at(text string) int {
	mut i := '[?def'.len
	for i < text.len && (text[i] == ` ` || text[i] == `\t` || text[i] == `\n` || text[i] == `\r`) {
		i++
	}
	return i
}

// keep_lib_aliases adds each `[?lib 'SOURCE' … ]` of TEXT to SRCS (alias ->
// the sources it is given); false when a form is one this scan does not read
fn keep_lib_aliases(text string, mut srcs map[string][]string) bool {
	mut at := 0
	for {
		i := text.index_after('[?lib', at) or { break }
		at = i + 5
		mut j := at
		if j < text.len && keep_name_char(text[j]) {
			// another directive whose name begins with lib
			continue
		}
		for j < text.len && text[j] in [` `, `\t`, `\n`, `\r`] {
			j++
		}
		if j >= text.len || text[j] !in [`'`, `"`] {
			return false
		}
		q := text[j]
		j++
		s0 := j
		for j < text.len && text[j] != q {
			j++
		}
		if j >= text.len {
			return false
		}
		source := text[s0..j]
		j++
		r0 := j
		for j < text.len && text[j] != `]` && text[j] != `[` {
			j++
		}
		if j >= text.len {
			return false
		}
		rest := text[r0..j].trim_space()
		mut alias := ''
		if rest == '' {
			if text[j] == `[` && !text[j..].starts_with('[only') {
				return false
			}
			alias = source
			if idx := alias.last_index('/') {
				alias = alias[idx + 1..]
			}
			if alias.ends_with('.cx') {
				alias = alias[..alias.len - 3]
			}
		} else if rest.starts_with('as=') && keep_plain_name(rest[3..]) {
			alias = rest[3..]
		} else {
			return false
		}
		if source !in srcs[alias] {
			srcs[alias] << source
		}
	}
	return true
}

// keep_ctx_of reads the closure's aliases and each module's own def names
fn keep_ctx_of(prog_src string, modules map[string]string, defs []KeepDef) KeepCtx {
	mut ctx := KeepCtx{}
	mut srcs := map[string][]string{}
	mut ok := keep_lib_aliases(prog_src, mut srcs)
	mut only := map[string]bool{}
	for key, text in modules {
		if key.starts_with('\x00') {
			continue
		}
		ok = ok && keep_lib_aliases(text, mut srcs)
		if text.contains('[only') {
			only[key] = true
		}
	}
	for d in defs {
		if d.key in only || !keep_plain_name(d.name) {
			continue
		}
		if d.key !in ctx.own {
			ctx.own[d.key] = map[string]bool{}
		}
		ctx.own[d.key][d.name] = true
	}
	if !ok {
		return ctx
	}
	for alias, ss in srcs {
		if ss.len != 1 {
			continue
		}
		key := 'bundled:${ss[0]}'
		if key in modules {
			ctx.aliases[alias] = key
		}
	}
	return ctx
}

// scan reads TEXT (of module KEY; '' the program) into WORDS — the words that
// name a def of every module — and c.tw, the defs it names in one module.
// HEAD: the offset of the name a kept def's own `[?def` declares, -1 for none.
fn (mut c KeepCtx) scan(text string, key string, head int, mut words map[string]bool) {
	mut i := 0
	for i < text.len {
		if !keep_name_char(text[i]) {
			i++
			continue
		}
		j := i
		for i < text.len && keep_name_char(text[i]) {
			i++
		}
		w := text[j..i]
		if !keep_alias_on {
			words[w] = true
			continue
		}
		c.seen[w] = true
		if j == head {
			continue
		}
		if j > 0 && text[j - 1] == `$` {
			if i + 1 < text.len && text[i] == `:` && keep_name_char(text[i + 1]) {
				if mk := c.aliases[w] {
					mut e := i + 1
					for e < text.len && keep_name_char(text[e]) {
						e++
					}
					m := text[i + 1..e]
					if mk in c.own && m in c.own[mk] {
						c.tw['${mk}\x01${m}'] = true
						c.seen[m] = true
						words[w] = true
						i = e
						continue
					}
				}
			}
			if key in c.own && w in c.own[key] {
				c.tw['${key}\x01${w}'] = true
				continue
			}
		}
		words[w] = true
	}
}

// keep_alias_build_off: CX_KEEP_ALIAS=0 at the build
pub fn keep_alias_build_off() bool {
	return !keep_alias_on
}

// module_fill_texts answers, for each carried module (MODULES: payload key ->
// text), the text a built executable can run of it: of a module with a kept
// set (KEEP, module_kept_defs) its kept defs and its top-level forms that are
// no def, no doc form and no const the executable does not evaluate (UNREAD);
// of every other module its whole text. The build reads the natives,
// directives and codecs it links from these (cx-home/cx-core-code#268): a def
// the executable does not register cannot call a native, so reverse-complement
// — which imports cx-stdlib/re for an entry its run never names — links no
// RE2. A module the scan refuses is answered whole.
pub fn module_fill_texts(modules map[string]string, keep map[string][]string, unread map[string][]string) map[string]string {
	mut out := map[string]string{}
	for key, text in modules {
		if key.starts_with('\x00') || key !in keep {
			out[key] = text
			continue
		}
		spans := module_loader_scan_spans(text) or {
			out[key] = text
			continue
		}
		mut want := map[string]bool{}
		for n in keep[key] {
			want[n] = true
		}
		dead := unread[key] or { []string{} }
		mut parts := []string{}
		for sp in spans {
			if sp.kind == .def {
				if keep_def_name(sp.text) in want {
					parts << sp.text
				}
			} else if sp.kind == .const_ && keep_const_name(sp.text) in dead {
				continue
			} else if !keep_doc_span(sp.text) {
				parts << sp.text
			}
		}
		out[key] = parts.join('\n')
	}
	return out
}

// module_keep_encode / module_keep_decode: the payload's text of a kept set —
// a line a module, its key then its names, '\x01'-separated
pub fn module_keep_encode(keep map[string][]string) string {
	mut keys := keep.keys()
	keys.sort()
	mut lines := []string{cap: keys.len}
	for k in keys {
		mut parts := [k]
		parts << keep[k]
		lines << parts.join('\x01')
	}
	return lines.join('\n')
}

pub fn module_keep_decode(text string) map[string][]string {
	mut out := map[string][]string{}
	for line in text.split('\n') {
		if line == '' {
			continue
		}
		parts := line.split('\x01')
		out[parts[0]] = parts[1..].clone()
	}
	return out
}

// module_kept_names answers the kept defs of a built executable's module
// NAME (keyed as module_image_for keys its image), none when every def is
// registered
fn module_kept_names(name string) ?[]string {
	if g_payload_keep.len == 0 {
		return none
	}
	if k := g_payload_keep[bundled_payload_key(name)] {
		return k.names
	}
	if k := g_payload_keep[module_bundle_key(name)] {
		return k.names
	}
	return none
}

// cx-home/cx-core-code#268: the text of each kept def, next to the index.
//
// A carried module's heads point into its text, and a lazy def's first call
// parses its [?def] form there (def_full): a built program that calls five
// defs of cx-stdlib/env, io and strings read a 16 KB page of each module's
// text for a few hundred bytes of it (n-body: three __LINKEDIT pages of module
// text, le/le_trace3 on native-268/stack-r52 47fa4daec, box-2 arm64). `cx
// build` now writes the [?def] text of every kept def (module_kept_defs) into
// one payload entry (payload_def_texts_key) that sorts among the header
// entries the start reads anyway, and a module loaded from its image takes a
// kept def's source from there (module_heads_from_image). The text is the
// same bytes as the module's span (its length is checked against the head's),
// so what parses is what parsed before.
//
// The entry: a header line of the decimal byte length of the index, the index
// (a line a def: its module's payload key, its name, the offset and length of
// its text in the blob, '\x01'-separated), then the blob of texts end to end.
// The start reads the index; a text only at its def's first call.

pub const payload_def_texts_key = '\x00module-def-texts'

// DefTexts: one carried module's kept def texts, name -> text (views into the
// payload entry; g_payload_def_texts)
struct DefTexts {
	texts map[string]string
}

// g_payload_def_texts: a built executable's kept def texts, module payload key
// -> its defs (set_bundled_modules); empty everywhere else
__global g_payload_def_texts = map[string]DefTexts{}

// module_kept_texts answers the payload entry of the kept defs' texts: for
// each module of KEEP with a kept set, the [?def] span of each kept name in its
// text (MODULES). '' when no def is kept.
pub fn module_kept_texts(keep map[string][]string, modules map[string]string) string {
	mut keys := keep.keys()
	keys.sort()
	mut index := []string{}
	mut blob := []u8{}
	for k in keys {
		names := keep[k]
		if names.len == 0 {
			continue
		}
		text := modules[k] or { continue }
		spans := module_loader_scan_spans(text) or { continue }
		mut want := map[string]bool{}
		for n in names {
			want[n] = true
		}
		mut seen := map[string]bool{}
		for sp in spans {
			if sp.kind != .def {
				continue
			}
			name := keep_def_name(sp.text)
			if name !in want || name in seen {
				continue
			}
			seen[name] = true
			index << '${k}\x01${name}\x01${blob.len}\x01${sp.text.len}'
			blob << sp.text.bytes()
		}
	}
	if index.len == 0 {
		return ''
	}
	ix := index.join('\n')
	return '${ix.len}\n${ix}${blob.bytestr()}'
}

// module_def_texts_decode answers the entry's texts, module key -> name ->
// text, each a view into ENTRY (no copy); an entry that does not decode
// answers none, and every module then reads its own text
pub fn module_def_texts_decode(entry string) ?map[string]map[string]string {
	nl := entry.index_u8(`\n`)
	if nl <= 0 {
		return none
	}
	ixlen := entry[..nl].int()
	if ixlen <= 0 || nl + 1 + ixlen > entry.len {
		return none
	}
	ix := module_loader_view(entry, nl + 1, ixlen)
	base := nl + 1 + ixlen
	blen := entry.len - base
	mut out := map[string]map[string]string{}
	for line in ix.split('\n') {
		parts := line.split('\x01')
		if parts.len != 4 {
			return none
		}
		off := parts[2].int()
		n := parts[3].int()
		if off < 0 || n <= 0 || off > blen - n {
			return none
		}
		if parts[0] !in out {
			out[parts[0]] = map[string]string{}
		}
		out[parts[0]][parts[1]] = module_loader_view(entry, base + off, n)
	}
	return out
}

// module_def_texts_set installs a built executable's kept def texts
// (set_bundled_modules); an entry that does not decode installs none
fn module_def_texts_set(entry string) {
	d := module_def_texts_decode(entry) or {
		g_payload_def_texts = map[string]DefTexts{}
		return
	}
	mut m := map[string]DefTexts{}
	for k, t in d {
		m[k] = DefTexts{
			texts: t
		}
	}
	g_payload_def_texts = m.move()
}

// module_kept_text answers the carried text of def DEF of module NAME (keyed
// as module_kept_names keys it), none when the build carried none
fn module_kept_text(name string, def string) ?string {
	if g_payload_def_texts.len == 0 {
		return none
	}
	if k := g_payload_def_texts[bundled_payload_key(name)] {
		if t := k.texts[def] {
			return t
		}
		return none
	}
	if k := g_payload_def_texts[module_bundle_key(name)] {
		if t := k.texts[def] {
			return t
		}
	}
	return none
}
