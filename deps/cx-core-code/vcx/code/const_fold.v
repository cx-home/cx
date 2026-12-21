@[has_globals]
module code

import os
import cx

// const_fold.v — a `cx build --native` executable carries its modules' pure
// consts as values (cx-home/cx-core-code#268: OUT's idle memory at parity with
// the Go twin). A carried module's `[?const]` is parsed from its text and
// evaluated by the tree walker when its scope is built: n-body's `planets` (five
// calls of its `body` def) and `pairs` (a `[?for-array]` over them) put the
// program parser's map-literal and for-comprehension paths, the walker's fused
// for-comprehension and their allocation into every start-up — a built n-body
// read 4,896 KB against the Go twin's 4,448 (1.10, bar 1.05), and 4,688 KB with
// the two consts written as literal values (box-2 arm64, x15).
//
// The training run of `cx build --native` (CX_NATIVE_EMIT) evaluates every
// const as OUT will, and records the value of each const it can fold in
// <emit>/consts.bin: a const whose body, and the body of every sibling def it
// reaches, names no impure builtin or directive (the purity checker's own
// tables: walk_impure, impure_dirs_ro), no other module's member (no
// `prefix:name`, in a call or a binding), no const of its module that is not
// folded, no reserved binding, and whose module refers no member of an import
// unqualified (`[only …]`); and whose value is data — scalars (int, float,
// bool, null, string), arrays, sequences and maps of them — that reads back
// from its binary form (cx.emit_node_bin) the same, bit for bit. The binary
// form, not a CX literal: OUT parsing a literal of n-body's `planets` allocated
// 44 KB and carved 98 KB of heap, its decode 4 KB (box-2 arm64,
// native-268/constfold-r2 7e669668 vs -r1 956ceb08). The build carries the records in OUT's
// modules section (payload_consts_key); OUT's ensure_module_scope binds a
// carried const's value, decoded from its record, in place of its parse and
// evaluation, when the record's const text is the module's. Any other const —
// one that reads the clock, the arguments, a file or another module, holds a
// function, or raised in training — is evaluated where it loads, as before.
// CX_CONST_FOLD=0 in OUT evaluates every const (the A/B arm).

// payload_consts_key is the key the records travel under in a built
// executable's modules section: no module key holds a NUL.
pub const payload_consts_key = '\x00module-consts'

// const_fold_emit_dir: the training run's emit directory (CX_NATIVE_EMIT);
// empty in every other process.
const const_fold_emit_dir = os.getenv('CX_NATIVE_EMIT')

// a folded value at most this many bytes in its binary form is carried; a
// larger one is evaluated where it loads (an executable carries its values,
// not a table of any size)
const const_fold_max_bytes = 64 * 1024

struct CarriedConst {
	source string // the const's value text, as the module states it
	image  []u8   // the value, emit_node_bin
}

// g_carried_consts: a built executable's carried const values, by
// const_fold_key; empty in every other process.
__global g_carried_consts = map[string]CarriedConst{}

// g_const_fold_off: CX_CONST_FOLD=0 (set_carried_consts) — every const is
// evaluated where it loads
__global g_const_fold_off = false

fn const_fold_key(mod_name string, cname string) string {
	return '${mod_name}\x00${cname}'
}

fn cf_u32(mut b []u8, v u32) {
	b << u8(v & 0xFF)
	b << u8((v >> 8) & 0xFF)
	b << u8((v >> 16) & 0xFF)
	b << u8(v >> 24)
}

fn cf_bytes(mut b []u8, s []u8) {
	cf_u32(mut b, u32(s.len))
	b << s
}

// const_fold_record_bytes is one record: the module's name, the const's name,
// its value text and its value's binary form, each u32-length-prefixed (LE).
fn const_fold_record_bytes(mod_name string, cname string, source string, image []u8) []u8 {
	mut b := []u8{cap: 16 + mod_name.len + cname.len + source.len + image.len}
	cf_bytes(mut b, mod_name.bytes())
	cf_bytes(mut b, cname.bytes())
	cf_bytes(mut b, source.bytes())
	cf_bytes(mut b, image)
	return b
}

// const_fold_decode reads the records of a carried consts section.
pub fn const_fold_decode(data string) !map[string]CarriedConst {
	mut out := map[string]CarriedConst{}
	b := data.bytes()
	mut at := 0
	next := fn [b] (at int) !(string, int) {
		if at + 4 > b.len {
			return error('carried consts: a record runs past the section')
		}
		n := int(u32(b[at]) | (u32(b[at + 1]) << 8) | (u32(b[at + 2]) << 16) | (u32(b[at + 3]) << 24))
		if n < 0 || at + 4 + n > b.len {
			return error('carried consts: a field runs past the section')
		}
		return b[at + 4..at + 4 + n].bytestr(), at + 4 + n
	}
	for at < b.len {
		m, a1 := next(at)!
		c, a2 := next(a1)!
		s, a3 := next(a2)!
		img, a4 := next(a3)!
		at = a4
		out[const_fold_key(m, c)] = CarriedConst{
			source: s
			image:  img.bytes()
		}
	}
	return out
}

// set_carried_consts installs a built executable's carried const values
// (set_bundled_modules hands it the section).
fn set_carried_consts(data string) {
	g_const_fold_off = os.getenv('CX_CONST_FOLD') == '0'
	g_carried_consts = const_fold_decode(data) or { map[string]CarriedConst{} }
}

// const_fold_carried answers the value a built executable carries for const
// CST of module MOD: none when it carries none, or the record's const text is
// not the module's.
fn const_fold_carried(mod &Module, cst cx.ConstNode) ?cx.Node {
	if g_carried_consts.len == 0 || g_const_fold_off {
		return none
	}
	rec := g_carried_consts[const_fold_key(mod.name, cst.name)] or { return none }
	if rec.source != cst.value_source {
		return none
	}
	v := cx.node_from_bin(rec.image) or { return none }
	return v
}

// const_fold_data answers whether V is data a carried record holds whole:
// a scalar of a plain type, or an array or map of such.
fn const_fold_data(v cx.Node, depth int) bool {
	if depth > 64 {
		return false
	}
	match v.kind() {
		.scalar_node {
			t := v.scalar_node().data_type
			return t in [.int_type, .float_type, .bool_type, .null_type, .string_type]
		}
		.array_node {
			for it in v.array_node().items {
				if !const_fold_data(it, depth + 1) {
					return false
				}
			}
			return true
		}
		.sequence_node {
			for it in v.sequence_node().items {
				if !const_fold_data(it, depth + 1) {
					return false
				}
			}
			return true
		}
		.map_node {
			for e in v.map_node().entries() {
				if e.decl_kind() != '' || !const_fold_data(e.value, depth + 1) {
					return false
				}
			}
			return true
		}
		else {
			return false
		}
	}
}

// const_fold_same answers whether A and B are the same data, a float bit for
// bit (the value OUT reads is the value the training run computed).
fn const_fold_same(a cx.Node, b cx.Node) bool {
	if a.kind() != b.kind() {
		return false
	}
	match a.kind() {
		.scalar_node {
			sa := a.scalar_node()
			sb := b.scalar_node()
			va := sa.value
			vb := sb.value
			if sa.data_type != sb.data_type || va.kind() != vb.kind() || va.is_big() || vb.is_big()
				|| va.is_dec() || vb.is_dec() {
				return false
			}
			return match va.kind() {
				.int_kind { va.int_value() == vb.int_value() }
				.float_kind { u64_bits(va.float_value()) == u64_bits(vb.float_value()) }
				.bool_kind { va.bool_value() == vb.bool_value() }
				.string_kind { va.string_value() == vb.string_value() }
				.null_kind { true }
			}
		}
		.array_node, .sequence_node {
			ia := if a.kind() == .array_node { a.array_node().items } else { a.sequence_node().items }
			ib := if b.kind() == .array_node { b.array_node().items } else { b.sequence_node().items }
			if ia.len != ib.len {
				return false
			}
			for i in 0 .. ia.len {
				if !const_fold_same(ia[i], ib[i]) {
					return false
				}
			}
			return true
		}
		.map_node {
			ea := a.map_node().entries()
			eb := b.map_node().entries()
			if ea.len != eb.len {
				return false
			}
			for i in 0 .. ea.len {
				if ea[i].key_kind() != eb[i].key_kind() || ea[i].key_value.str() != eb[i].key_value.str()
					|| !const_fold_same(ea[i].value, eb[i].value) {
					return false
				}
			}
			return true
		}
		else {
			return false
		}
	}
}

fn u64_bits(f f64) u64 {
	return unsafe { *(&u64(&f)) }
}

// const_fold_bindings answers the `$name` binding tokens of TEXT (an
// over-approximation: a `$` inside a string counts too, which only keeps a
// const from folding).
fn const_fold_bindings(text string) []string {
	mut out := []string{}
	mut i := 0
	for i < text.len {
		if text[i] != `$` {
			i++
			continue
		}
		mut j := i + 1
		for j < text.len && (text[j].is_alnum() || text[j] in [`_`, `-`, `:`, `?`, `!`, `*`]) {
			j++
		}
		if j > i + 1 {
			out << text[i + 1..j]
		}
		i = j
	}
	return out
}

// const_fold_body_ok answers whether a body (TEXT, parsed PROG) names nothing
// a folded const may not reach: an impure builtin or directive, another
// module's member, a reserved binding, a const of its module that is not
// folded; the sibling defs it calls are queued on TODO.
fn const_fold_body_ok(mod &Module, text string, prog cx.Program, foldable map[string]bool, mut todo []string, cx_ok bool) bool {
	impure_dirs := impure_dirs_ro()
	if walk_impure(prog.body, impure_dirs) {
		return const_fold_refused(cx_ok, 'an impure form', text)
	}
	for tok in scan_body_for_calls(text) {
		if tok.starts_with('?') {
			if tok in impure_dirs || tok == '?lib' {
				return const_fold_refused(cx_ok, tok, text)
			}
			continue
		}
		if (tok.contains(':') && !(cx_ok && const_fold_cx_member(mod, tok)))
			|| call_name_is_impure_builtin(tok) {
			return const_fold_refused(cx_ok, tok, text)
		}
		if h := mod.def_head(tok) {
			if h.purity == .impure_ || h.has_effects {
				return const_fold_refused(cx_ok, tok, text)
			}
			todo << tok
		}
	}
	for tok in const_fold_bindings(text) {
		// a kept value: `$a::string` binds `a`; its `::string` is a parameter's
		// type, not a module prefix (connector's c--grandchildren)
		name := if cx_ok && tok.contains('::') { tok.all_before('::') } else { tok }
		if (name.contains(':') && !(cx_ok && const_fold_cx_member(mod, name))) || name.starts_with('_') {
			return const_fold_refused(cx_ok, '\$' + name, text)
		}
		if name in mod.consts && !foldable[name] {
			return const_fold_refused(cx_ok, 'const ' + name, text)
		}
		if h := mod.def_head(name) {
			if h.purity == .impure_ || h.has_effects {
				return const_fold_refused(cx_ok, '\$' + name, text)
			}
			todo << name
		}
	}
	return true
}

// const_fold_refused answers false, and for a value kept beside a cached
// image (CX_OK) names under CX_START_TRACE what the body walk refused: WHAT,
// in the body or def text TEXT (its first 60 bytes)
fn const_fold_refused(cx_ok bool, what string, text string) bool {
	if cx_ok {
		start_trace_mark('const not kept: refuses ${what}', text#[..60].replace('\n', ' '), start_trace_t())
	}
	return false
}

// const_fold_pure answers whether const CST of MOD (its body parsed: CBODY)
// may be folded: its body and every sibling def it reaches pass
// const_fold_body_ok. FOLDABLE holds the module's earlier consts' verdicts.
fn const_fold_pure(mod &Module, cst cx.ConstNode, cbody cx.Program, foldable map[string]bool) bool {
	return const_fold_pure_x(mod, cst, cbody, foldable, false)
}

// const_fold_cx_member answers whether NAME is a pure member of the core `cx:`
// module, unaliased by MOD (as const_unread_name_ok admits it): connector's
// c--adapter-table reaches cx:select through c--attr-selected.
fn const_fold_cx_member(mod &Module, name string) bool {
	if name.all_before_last(':') != 'cx' || name in cx_module_impure_fns {
		return false
	}
	for lib in mod.libs {
		if a := lib.alias {
			if a == 'cx' {
				return false
			}
		}
	}
	return true
}

// const_fold_pure_x is const_fold_pure; CX_OK admits a pure `cx:` member
// (the values kept beside a cached image: a run of the same executable reads
// them, so the core's own builtins are the ones the value was computed with).
fn const_fold_pure_x(mod &Module, cst cx.ConstNode, cbody cx.Program, foldable map[string]bool, cx_ok bool) bool {
	for lib in mod.libs {
		if lib_referred_names(lib).len > 0 {
			return false
		}
	}
	mut todo := []string{}
	if !const_fold_body_ok(mod, cst.value_source, cbody, foldable, mut todo, cx_ok) {
		return false
	}
	mut seen := map[string]bool{}
	for todo.len > 0 {
		name := todo.pop()
		if seen[name] {
			continue
		}
		seen[name] = true
		h := mod.def_head(name) or { return false }
		d := cx.parse_def_head(h.source) or { return false }
		body := if d.body.len > 0 || d.body_end <= d.body_start {
			d.body
		} else {
			h.source[d.body_start..d.body_end]
		}
		prog := code_parse_program(body) or { return false }
		if !const_fold_body_ok(mod, h.source, prog, foldable, mut todo, cx_ok) {
			return false
		}
	}
	return true
}

// const_fold_record writes const CST's value VAL to the training run's
// consts.bin when it may be folded (const_fold_pure) and is data that reads
// back the same; answers whether it was recorded.
fn const_fold_record(mod &Module, cst cx.ConstNode, cbody cx.Program, val cx.Node, foldable map[string]bool) bool {
	if const_fold_emit_dir == '' || !const_fold_data(val, 0) {
		return false
	}
	if !const_fold_pure(mod, cst, cbody, foldable) {
		return false
	}
	img := cx.emit_node_bin(val)
	if img.len > const_fold_max_bytes {
		return false
	}
	back := cx.node_from_bin(img) or { return false }
	if !const_fold_same(val, back) {
		return false
	}
	rec := const_fold_record_bytes(mod.name, cst.name, cst.value_source, img)
	mut f := os.open_append(os.join_path(const_fold_emit_dir, 'consts.bin')) or { return false }
	defer {
		f.close()
	}
	f.write(rec) or { return false }
	return true
}

// Const values kept beside a module's cached image (cx-core-code#439). A
// heads-only module filled from its cached image (Module.const_order_file)
// evaluates its consts at their first pass, every run: the connector's
// c--adapter-table builds its kind table from the adapter literal (3.2 ms,
// ~50 M instructions of the first call). The first pass that evaluates a
// const whose body may be folded (const_fold_pure: the training run's own
// rule) and whose value is data (const_image_data: const_fold_data's values
// and elements of them) writes the value's binary form beside the image, in
// <image>.consts (const_fold_record_bytes records, the image's trailer hash);
// a later run of the same executable binds that value where the record's
// const text is the module's, and parses and evaluates nothing. A const that
// may not be kept gets a record with no value, so a later run evaluates it
// without walking its body again. The file is beside the image, so a changed
// module text or executable reads none. CX_CONST_IMAGE=0 keeps none (the A/B
// arm).
const const_image_off = os.getenv('CX_CONST_IMAGE') == '0'

// a kept value at most this many bytes in its binary form (the connector's
// adapter table is ~150 KB; a value past this is evaluated every run)
const const_image_max_bytes = 2 * 1024 * 1024

// const_image_file answers where MOD's const values are kept beside its cached
// image ('' = not kept: no cached image, a training run, or switched off).
fn const_image_file(mod &Module) string {
	if const_image_off || g_const_fold_off || const_fold_emit_dir != '' || mod.const_order_file == '' {
		return ''
	}
	return mod.const_order_file.all_before_last('.order') + '.consts'
}

// const_image_load reads the records kept at PATH; none when the file is
// absent or fails its trailer.
fn const_image_load(path string) map[string]CarriedConst {
	if path == '' || !os.exists(path) {
		return map[string]CarriedConst{}
	}
	file := os.read_file(path) or { return map[string]CarriedConst{} }
	body := module_image_cache_verified(file)
	if body == '' {
		return map[string]CarriedConst{}
	}
	return const_fold_decode(body) or { map[string]CarriedConst{} }
}

// const_image_data answers whether V is data a kept record holds whole: what
// const_fold_data takes, and elements whose items are such data, text or
// comments, with no opaque value and no table behind them.
fn const_image_data(v cx.Node, depth int) bool {
	if depth > 64 {
		return false
	}
	match v.kind() {
		.element {
			e := v.element()
			if !isnil(e.table) || (!isnil(e.meta) && e.meta.opaque != none) {
				return false
			}
			for it in e.items {
				if !const_image_data(it, depth + 1) {
					return false
				}
			}
			return true
		}
		.text_node, .comment_node {
			return true
		}
		.array_node {
			for it in v.array_node().items {
				if !const_image_data(it, depth + 1) {
					return false
				}
			}
			return true
		}
		.sequence_node {
			for it in v.sequence_node().items {
				if !const_image_data(it, depth + 1) {
					return false
				}
			}
			return true
		}
		.map_node {
			for e in v.map_node().entries() {
				if e.decl_kind() != '' || !const_image_data(e.value, depth + 1) {
					return false
				}
			}
			return true
		}
		else {
			return const_fold_data(v, depth)
		}
	}
}

// const_image_record answers the record that keeps const CST's value VAL
// beside the image, or the record with no value when it may not be kept.
fn const_image_record(mod &Module, cst cx.ConstNode, cbody cx.Program, val cx.Node, kept map[string]bool) ([]u8, bool) {
	none_rec := const_fold_record_bytes(mod.name, cst.name, cst.value_source, []u8{})
	t := start_trace_t()
	key := '${mod.name}:${cst.name}'
	if !const_image_data(val, 0) {
		start_trace_mark('const not kept: not data', key, t)
		return none_rec, false
	}
	if !const_fold_pure_x(mod, cst, cbody, kept, true) {
		start_trace_mark('const not kept: not pure', key, t)
		return none_rec, false
	}
	img := cx.emit_node_bin(val)
	if img.len > const_image_max_bytes {
		start_trace_mark('const not kept: ${img.len} bytes', key, t)
		return none_rec, false
	}
	back := cx.node_from_bin(img) or {
		start_trace_mark('const not kept: no read back', key, t)
		return none_rec, false
	}
	// what reads back writes the same bytes, and a value of plain data reads
	// back the same, a float bit for bit
	if cx.emit_node_bin(back) != img || (const_fold_data(val, 0) && !const_fold_same(val, back)) {
		start_trace_mark('const not kept: reads back changed', key, t)
		return none_rec, false
	}
	start_trace_mark('const kept written', key, t)
	return const_fold_record_bytes(mod.name, cst.name, cst.value_source, img), true
}
