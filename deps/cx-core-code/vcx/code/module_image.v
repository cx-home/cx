@[has_globals]
module code

import cx

// module_image.v — a `cx build` executable's module, carried with its heads
// already parsed (cx-private#2051: a built program's wall above its loop is
// its start-up, and the heads-only load of each carried module — the directive
// scan, parse_def_head per [?def], the LazyHead per def — was ~1 ms of it for
// n-body's six stdlib modules, and the allocation that took the collector past
// its first goal). `cx build` runs the heads-only Pass 1 of load_module over
// each module text it carries and writes the result as an image beside the
// text, under module_image_prefix + the module's key in the payload's modules
// section; the executable's load_module, finding the image of a text it loads
// heads-only, fills the module's libs, consts and heads from it and parses
// nothing (module_image_fill). A module whose text does not load heads-only
// gets no image, and an image that is not the text's (its digest) is ignored:
// the text is parsed as before.
//
// The image: magic 'CXMI', a version byte, the text's digest, the [?lib] and
// [?const] forms' own bytes (parsed at decode, a handful a module; never a
// read of the text), then each [?def]'s head: what DefHead and LazyHead carry, with
// the def's text as its span and the lazy verdict and the self-forward
// verdict taken at the build. The strings are u32-length-prefixed, little
// endian; a bool is one byte.

const module_image_magic = 'CXMI'
// version 2 (cx-core-code#456): each [?lib] and [?const] is written as its own
// bytes, not as a span of the module text — a fill from the image reads none
// of the text (the connector's and audit's lib/const forms kept six 16 KB
// pages of the binary's embedded texts resident at every [?lib])
const module_image_version = u8(2)

// module_image_prefix is the key prefix a module's image travels under in a
// built executable's modules section: no module key — a path or
// `bundled:<name>` — holds a NUL.
pub const module_image_prefix = '\x00module-image:'

// g_bundled_module_images: the images a built executable carries, by the
// module key (set_bundled_modules takes them out of its modules section);
// empty in every other process.
__global g_bundled_module_images = map[string]string{}

fn mi_u32(mut b []u8, v u32) {
	b << u8(v)
	b << u8(v >> 8)
	b << u8(v >> 16)
	b << u8(v >> 24)
}

fn mi_str(mut b []u8, s string) {
	mi_u32(mut b, u32(s.len))
	b << s.bytes()
}

fn mi_bool(mut b []u8, v bool) {
	b << u8(if v { 1 } else { 0 })
}

fn mi_opt(mut b []u8, s ?string) {
	if v := s {
		mi_bool(mut b, true)
		mi_str(mut b, v)
	} else {
		mi_bool(mut b, false)
	}
}

struct MiReader {
	b []u8
mut:
	at int
}

fn (mut r MiReader) u32() !u32 {
	if r.at + 4 > r.b.len {
		return error('module image: truncated')
	}
	v := u32(r.b[r.at]) | (u32(r.b[r.at + 1]) << 8) | (u32(r.b[r.at + 2]) << 16) | (u32(r.b[r.at + 3]) << 24)
	r.at += 4
	return v
}

fn (mut r MiReader) text() !string {
	n := int(r.u32()!)
	if n < 0 || r.at + n > r.b.len {
		return error('module image: truncated string')
	}
	s := r.b[r.at..r.at + n].bytestr()
	r.at += n
	return s
}

fn (mut r MiReader) bool() !bool {
	if r.at + 1 > r.b.len {
		return error('module image: truncated')
	}
	v := r.b[r.at] != 0
	r.at++
	return v
}

// view reads a string as text() does, in place: the bytes are the image's
// (cx-private#2068), which outlives every head read from it
fn (mut r MiReader) view() !string {
	n := int(r.u32()!)
	if n < 0 || r.at + n > r.b.len {
		return error('module image: truncated string')
	}
	s := if n == 0 { '' } else { unsafe { tos(&r.b[r.at], n) } }
	r.at += n
	return s
}

// opt_view reads an optional string in place (view)
fn (mut r MiReader) opt_view() !(bool, string) {
	if r.bool()! {
		return true, r.view()!
	}
	return false, ''
}

// skip steps over a string
fn (mut r MiReader) skip() ! {
	n := int(r.u32()!)
	if n < 0 || r.at + n > r.b.len {
		return error('module image: truncated string')
	}
	r.at += n
}

// skip_opt steps over an optional string
fn (mut r MiReader) skip_opt() ! {
	has := r.bool()!
	if has {
		r.skip()!
	}
}

// opt reads an optional string: present (true, the string) or absent
fn (mut r MiReader) opt() !(bool, string) {
	if r.bool()! {
		return true, r.text()!
	}
	return false, ''
}

// optional answers the ?string an opt read gives
fn mi_optional(has bool, s string) ?string {
	if has {
		return s
	}
	return none
}

// module_image_lazy_ok is module_def_lazy_ok's verdict for a module a built
// executable carries: a bundled text's (lazy unless a command, idempotent or
// a compensation) — a writer's file in the payload loads as a bundled text
// (module_is_build_payload), which the building cx cannot see from its own
// table, so the rule is spelled here.
// A plain command (effects, not idempotent, no compensation) whose contract
// check passes is lazy as module_def_lazy_ok makes it from text
// (cx-core-code#378 P4): its record carries its lazy head, so a module scope
// built from the image reads none of its text
// (https://github.com/cx-home/cx-core-code/issues/456: the 26 commands of the
// connector, audit and journal texts were parsed whole from their text at
// every [?lib] — def_full in ensure_module_scope). One that fails its check
// stays eager, and the scope build refuses it at [?lib] with its typed error.
fn module_image_lazy_ok(def cx.DefNode) bool {
	if lazy_module_defs_off || def.is_idempotent || def.compensates.len > 0 {
		return false
	}
	if def.has_effects {
		if _ := command_contract_check_local(&def) {
			return false
		}
	}
	return true
}

// mi_skip_lazy_head steps over a lazy def's LazyHead record (its parameters,
// return type, caps and memo flag, as module_heads_image writes them).
fn mi_skip_lazy_head(mut r MiReader) ! {
	np := int(r.u32()!)
	for _ in 0 .. np {
		r.skip()!
		r.skip_opt()!
		_ = r.bool()!
		_ = r.bool()!
		r.skip_opt()!
		r.skip_opt()!
	}
	r.skip_opt()!
	ncaps := int(r.u32()!)
	for _ in 0 .. ncaps {
		r.skip()!
	}
	_ = r.bool()!
}

// mi_lazy_head decodes the LazyHead record at AT of module image IMG for def
// DNAME, whose head reads PURITY and HAS_EFFECTS (cx-private#2068: at the
// def's first value read, closure_full) — the fields module_def_lazy_head reads
// from a def's text.
fn mi_lazy_head(img []u8, at int, dname string, purity cx.Purity, has_effects bool) !&LazyHead {
	mut r := MiReader{
		b:  img
		at: at
	}
	np := int(r.u32()!)
	mut params := []cx.DefParam{cap: np}
	for _ in 0 .. np {
		pname := r.text()!
		tsrc_has, tsrc_s := r.opt()!
		tsrc := mi_optional(tsrc_has, tsrc_s)
		is_named := r.bool()!
		is_rest := r.bool()!
		dflt_has, dflt_s := r.opt()!
		dflt := mi_optional(dflt_has, dflt_s)
		pattern_has, pattern_s := r.opt()!
		pattern := mi_optional(pattern_has, pattern_s)
		params << cx.DefParam{
			name:             pname
			type_expr_source: tsrc
			is_named:         is_named
			is_rest:          is_rest
			default:          dflt
			pattern:          pattern
		}
	}
	returns_type_has, returns_type_s := r.opt()!
	returns_type := mi_optional(returns_type_has, returns_type_s)
	ncaps := int(r.u32()!)
	mut caps := []string{cap: ncaps}
	for _ in 0 .. ncaps {
		caps << r.text()!
	}
	is_memo := r.bool()!
	shape := cx.DefNode{
		name:   dname
		params: params
	}
	return &LazyHead{
		params:          def_param_names(shape)
		is_variadic:     def_is_variadic(shape)
		param_specs:     def_param_specs(shape)
		returns_type:    returns_type or { '' }
		has_effects:     has_effects
		ext:             closure_def_ext(caps, 0, '')
		declared_impure: purity == .impure_
		is_memo:         is_memo
	}
}

// module_heads_image answers the image of module NAME's text SOURCE: its
// heads-only Pass 1, serialized. Empty when the text does not scan or parse,
// or declares a name twice — the executable then parses the text and raises
// the load's own refusal.
pub fn module_heads_image(name string, source string) []u8 {
	directives := module_scan_named(source, name) or { return []u8{} }
	mut b := []u8{cap: 64 + directives.len * 96}
	b << module_image_magic.bytes()
	b << module_image_version
	mi_str(mut b, module_source_digest(source))
	mut libs := []string{}
	mut consts := []string{}
	mut defs := []cx.DefNode{}
	mut starts := []int{}
	mut seen := map[string]bool{}
	for d in directives {
		// every span is the text's own bytes at its start: the image names
		// spans, never copies
		if d.start < 0 || d.start + d.text.len > source.len
			|| module_loader_view(source, d.start, d.text.len) != d.text {
			return []u8{}
		}
		match d.kind {
			.lib {
				module_parse_lib(name, d.text) or { return []u8{} }
				libs << d.text
			}
			.def {
				n := cx.parse_def_head(d.text) or { return []u8{} }
				if n.name in seen {
					return []u8{}
				}
				seen[n.name] = true
				defs << n
				starts << d.start
			}
			.const_ {
				n := cx.parse_const(d.text) or { return []u8{} }
				if n.name in seen {
					return []u8{}
				}
				seen[n.name] = true
				consts << d.text
			}
		}
	}
	mi_u32(mut b, u32(libs.len))
	for l in libs {
		mi_str(mut b, l)
	}
	mi_u32(mut b, u32(consts.len))
	for c in consts {
		mi_str(mut b, c)
	}
	mi_u32(mut b, u32(defs.len))
	for i, def in defs {
		src := def.source or { '' }
		body := if def.body.len > 0 || def.body_end <= def.body_start {
			def.body
		} else {
			module_loader_view(src, def.body_start, def.body_end - def.body_start)
		}
		self_forward := is_self_builtin_forward_body(def.name, body, def)
		lazy := !self_forward && module_image_lazy_ok(def)
		mi_str(mut b, def.name)
		mi_opt(mut b, def.scope)
		b << u8(int(def.purity))
		mi_bool(mut b, def.has_effects)
		mi_bool(mut b, def.is_idempotent)
		mi_str(mut b, def.compensates)
		mi_u32(mut b, u32(starts[i]))
		mi_u32(mut b, u32(src.len))
		mi_bool(mut b, self_forward)
		mi_bool(mut b, lazy)
		if !lazy {
			continue
		}
		mi_u32(mut b, u32(def.params.len))
		for p in def.params {
			mi_str(mut b, p.name)
			mi_opt(mut b, p.type_expr_source)
			mi_bool(mut b, p.is_named)
			mi_bool(mut b, p.is_rest)
			mi_opt(mut b, p.default)
			mi_opt(mut b, p.pattern)
		}
		mi_opt(mut b, def.returns_type_source)
		caps := def_effect_caps(&def)
		mi_u32(mut b, u32(caps.len))
		for c in caps {
			mi_str(mut b, c)
		}
		mi_bool(mut b, def.is_memo)
	}
	return b
}

// ModuleHeads is what module_heads_from_image decodes: load_module's Pass 1
// for a heads-only module.
pub struct ModuleHeads {
pub mut:
	libs   []cx.LibNode
	consts map[string]cx.ConstNode
	heads  map[string]&DefHead
	// rest: the defs whose heads stay in the image (HeadsRest); nil when every
	// def's head is in `heads`
	rest &HeadsRest = unsafe { nil }
}

// g_heads_kept_off: CX_HEADS_KEPT=0 (set_bundled_modules) — a built executable
// decodes every def's head at the load, as before (the A/B arm)
__global g_heads_kept_off = false

// HeadsRest is the part of a built executable's module the load leaves in its
// image (cx-home/cx-core-code#268): the heads of the defs the program cannot
// name. The keep set (module_keep.v) says which defs a module scope registers
// — n-body carries 309 defs in six modules and registers a few of them — and
// the load made a DefHead (152 bytes and a table slot) for every one: 47 KB of
// the 347 KB an n-body executable allocates after its main, 27 KB of
// regex-redux's. A def that is not kept and that the module scope would not
// register (a lazy def, a builtin's forward) now costs one word here; whatever
// asks for it by name (def_head, has_def, def_full, module_def_scope, the
// purity check's sibling read) reads its record in place, and def_names walks
// the records in the text's order. Nothing here is written after the load.
@[heap]
pub struct HeadsRest {
pub:
	img    []u8   // the module's image: the executable's own bytes
	source string // the module's text
	// defs_at / nd: where the image's def records start, and how many
	defs_at int
	nd      int
	// idx: one word a def left in the image — its name's hash (mi_name_hash)
	// in the high half, its record's offset in img in the low half
	idx []u64
	// in_scope: the module has no keep set, so its scope names every def left
	// here and makes a def's entry at its first lookup (a module of a kept image,
	// https://github.com/cx-home/cx-platform-connector/issues/61 slice S4a);
	// false for a built executable's keep set, whose scope leaves them out
	in_scope bool
}

// name_at is the def name of the record E of idx names, a view into the image
@[inline]
fn (h &HeadsRest) name_at(e u64) string {
	mut r := MiReader{
		b:  h.img
		at: int(u32(e))
	}
	return r.view() or { '' }
}

// mi_name_hash is the 32-bit FNV-1a of a def name (HeadsRest.idx)
@[direct_array_access]
fn mi_name_hash(s string) u32 {
	mut h := u32(2166136261)
	for i in 0 .. s.len {
		h = (h ^ u32(s[i])) * u32(16777619)
	}
	return h
}

// mi_read_head reads one def record at R: its name and its head, the strings
// views of the image and of SOURCE. A lazy def's LazyHead is stepped over
// (cx-private#2068: it is decoded at the def's first value read).
fn mi_read_head(mut r MiReader, source string, image []u8) !(string, DefHead) {
	dname := r.view()!
	scope_has, scope_s := r.opt_view()!
	scope := mi_optional(scope_has, scope_s)
	if r.at >= r.b.len {
		return error('module image: truncated def record')
	}
	purity := unsafe { cx.Purity(int(r.b[r.at])) }
	r.at++
	has_effects := r.bool()!
	is_idempotent := r.bool()!
	compensates := r.view()!
	start := r.u32()!
	slen := r.u32()!
	if int(start) < 0 || int(slen) < 0 || int(start) + int(slen) > source.len {
		return error('module image: a span runs past the text')
	}
	src := module_loader_view(source, int(start), int(slen))
	self_forward := r.bool()!
	lazy := r.bool()!
	mut lazy_at := -1
	if lazy {
		lazy_at = r.at
		mi_skip_lazy_head(mut r)!
	}
	return dname, DefHead{
		scope:         scope
		purity:        purity
		has_effects:   has_effects
		is_idempotent: is_idempotent
		compensates:   compensates
		source:        src
		self_forward:  self_forward
		start:         int(start)
		lazy_img:      if lazy { image } else { []u8{} }
		lazy_at:       lazy_at
	}
}

// mi_peek_head steps over one def record as mi_read_head reads it — the same
// fields in the same order, the same span check — and answers the def's name
// and whether a load may leave it in the image: a self-forward or a lazy def
// (module_heads_from_image leaves one its keep set does not name). It makes
// no DefHead: a head is a heap value, and the load read one for every record
// only to drop most (cx-home/cx-core-code#268).
fn mi_peek_head(mut r MiReader, source_len int) !(string, bool) {
	dname := r.view()!
	r.skip_opt()! // scope
	if r.at >= r.b.len {
		return error('module image: truncated def record')
	}
	r.at++ // purity
	_ = r.bool()! // has_effects
	_ = r.bool()! // is_idempotent
	r.skip()! // compensates
	start := r.u32()!
	slen := r.u32()!
	if int(start) < 0 || int(slen) < 0 || int(start) + int(slen) > source_len {
		return error('module image: a span runs past the text')
	}
	self_forward := r.bool()!
	lazy := r.bool()!
	if lazy {
		mi_skip_lazy_head(mut r)!
	}
	return dname, self_forward || lazy
}

// mi_head_made is the DefHead the load keeps of a def of module NAME: a kept
// def's text is the one the build carried next to the index (module_keep.v,
// cx-home/cx-core-code#268) — its first call parses it there, not in a page
// of the module's text — when its length is the span's (mi_read_head checked
// the span all the same)
fn mi_head_made(name string, dname string, h DefHead) &DefHead {
	if kt := module_kept_text(name, dname) {
		if kt.len == h.source.len {
			return &DefHead{
				...h
				source: kt
			}
		}
	}
	return &DefHead{
		...h
	}
}

// find answers the head of the def NAME left in the image, read from its
// record; none when no such def was left there
@[direct_array_access]
pub fn (h &HeadsRest) find(name string) ?DefHead {
	want := u64(mi_name_hash(name)) << 32
	for e in h.idx {
		if e & u64(0xffffffff00000000) != want {
			continue
		}
		mut r := MiReader{
			b:  h.img
			at: int(u32(e))
		}
		dname, head := mi_read_head(mut r, h.source, h.img) or { return none }
		if dname == name {
			return head
		}
	}
	return none
}

// scope_of answers whether a def NAME was left in the image and the scope it
// declares — the first two fields of its record, no head made
@[direct_array_access]
pub fn (h &HeadsRest) scope_of(name string) (bool, ?string) {
	want := u64(mi_name_hash(name)) << 32
	for e in h.idx {
		if e & u64(0xffffffff00000000) != want {
			continue
		}
		mut r := MiReader{
			b:  h.img
			at: int(u32(e))
		}
		dname := r.view() or { return false, none }
		if dname == name {
			has, s := r.opt_view() or { return false, none }
			return true, mi_optional(has, s)
		}
	}
	return false, none
}

// all_heads answers HEADS with the heads left in the image added (a const
// order's first sort reads every def's text)
fn (h &HeadsRest) all_heads(heads map[string]&DefHead) map[string]&DefHead {
	mut out := heads.clone()
	for e in h.idx {
		mut r := MiReader{
			b:  h.img
			at: int(u32(e))
		}
		dname, d := mi_read_head(mut r, h.source, h.img) or { continue }
		out[dname] = &DefHead{
			...d
		}
	}
	return out
}

// has reports whether a def NAME was left in the image
@[direct_array_access]
pub fn (h &HeadsRest) has(name string) bool {
	want := u64(mi_name_hash(name)) << 32
	for e in h.idx {
		if e & u64(0xffffffff00000000) != want {
			continue
		}
		mut r := MiReader{
			b:  h.img
			at: int(u32(e))
		}
		dname := r.view() or { return false }
		if dname == name {
			return true
		}
	}
	return false
}

// all_names answers every def name of the module — those whose heads were
// decoded and those left in the image — in the text's order
pub fn (h &HeadsRest) all_names() []string {
	mut out := []string{cap: h.nd}
	mut r := MiReader{
		b:  h.img
		at: h.defs_at
	}
	for _ in 0 .. h.nd {
		dname, _ := mi_read_head(mut r, h.source, h.img) or { break }
		out << dname
	}
	return out
}

// module_heads_from_image decodes IMAGE for module NAME's text SOURCE, whose
// digest (module_source_digest, which the load has in hand) is DIGEST — the
// libs and consts parsed from their bytes in the image (not from the text),
// each def's head read as written.
// A damaged image, or one of another text, is refused.
pub fn module_heads_from_image(name string, source string, digest string, image []u8) !ModuleHeads {
	return module_heads_from_image_x(name, source, digest, image, false)
}

// module_heads_from_image_x is module_heads_from_image; with LEAVE_HEADS (a
// module load) the heads of the defs a scope makes at their first lookup stay
// in the image (HeadsRest.in_scope)
fn module_heads_from_image_x(name string, source string, digest string, image []u8, leave_heads bool) !ModuleHeads {
	if image.len < 5 || image[..4].bytestr() != module_image_magic {
		return error('module image: not a module image (magic)')
	}
	if image[4] != module_image_version {
		return error('module image: unsupported version ${image[4]}')
	}
	mut r := MiReader{
		b:  image
		at: 5
	}
	if r.text()! != digest {
		return error("module image: not this text's image")
	}
	mut out := ModuleHeads{
		consts: map[string]cx.ConstNode{}
		heads:  map[string]&DefHead{}
	}
	nl := int(r.u32()!)
	for _ in 0 .. nl {
		// the form's own bytes, read in place (view): the text is not read
		out.libs << module_parse_lib(name, r.view()!)!
	}
	nc := int(r.u32()!)
	if nc > 0 {
		// the image states each count: a table is made at it, once (map.reserve)
		out.consts.reserve(u32(nc))
	}
	for _ in 0 .. nc {
		text := r.view()!
		c := cx.parse_const(text) or {
			return error('MODULE_PARSE: [?const] parse failed in module `${name}`: ${err}')
		}
		out.consts[c.name] = c
	}
	nd := int(r.u32()!)
	// cx-home/cx-core-code#268: a built executable with a keep set for this
	// module decodes the heads its module scope registers — the kept defs, and
	// every def that is neither lazy nor a builtin's forward (ensure_module_scope
	// builds those eagerly, kept or not) — and leaves the others in the image
	mut kept := ?[]string(none)
	if !g_heads_kept_off {
		kept = module_kept_names(name)
	}
	defs_at := r.at
	mut idx := []u64{}
	if k := kept {
		if nd > 0 {
			out.heads.reserve(u32(if k.len < nd { k.len } else { nd }))
			idx = []u64{cap: nd}
		}
		for _ in 0 .. nd {
			at := r.at
			// a record the load leaves is stepped over, no head made of it
			// (mi_peek_head): a DefHead is 152 bytes of heap, and n-body's
			// 309 records made 309 of them at every start to keep 40
			pname, leavable := mi_peek_head(mut r, source.len)!
			if leavable && pname !in k {
				idx << ((u64(mi_name_hash(pname)) << 32) | u64(u32(at)))
				continue
			}
			r.at = at
			dname, h := mi_read_head(mut r, source, image)!
			out.heads[dname] = mi_head_made(name, dname, h)
		}
		if idx.len > 0 {
			out.rest = &HeadsRest{
				img:     image
				source:  source
				defs_at: defs_at
				nd:      nd
				idx:     idx
			}
		}
	} else {
		// no keep set: the scope names every def, and the heads of those it makes
		// at their first lookup stay in the image (CX_LAZY_COMMANDS=0 and
		// CX_LAZY_MODULE_DEFS=0 build from the heads, so they are all decoded)
		leave := leave_heads && !lazy_commands_off && !lazy_module_defs_off
		if nd > 0 {
			if leave {
				idx = []u64{cap: nd}
			} else {
				out.heads.reserve(u32(nd))
			}
		}
		for _ in 0 .. nd {
			if leave {
				at := r.at
				pname, leavable := mi_peek_head(mut r, source.len)!
				if leavable {
					idx << ((u64(mi_name_hash(pname)) << 32) | u64(u32(at)))
					continue
				}
				r.at = at
			}
			dname, h := mi_read_head(mut r, source, image)!
			out.heads[dname] = mi_head_made(name, dname, h)
		}
		if idx.len > 0 {
			out.rest = &HeadsRest{
				img:      image
				source:   source
				defs_at:  defs_at
				nd:       nd
				idx:      idx
				in_scope: true
			}
		}
	}
	if r.at != image.len {
		return error('module image: ${image.len - r.at} byte(s) after the last def')
	}
	return out
}

// module_image_for answers the image a built executable carries for the
// module load_module names NAME: a bundled name's, or a path's (relative to
// the bundle root, as its text is keyed).
fn module_image_for(name string) ?string {
	if g_bundled_module_images.len == 0 {
		return none
	}
	if img := g_bundled_module_images[bundled_payload_key(name)] {
		return img
	}
	if img := g_bundled_module_images[module_bundle_key(name)] {
		return img
	}
	return none
}

// module_image_key answers the payload key module NAME's image travels under
// in this process (as module_image_for finds it), none when it carries none
fn module_image_key(name string) ?string {
	if g_bundled_module_images.len == 0 {
		return none
	}
	k := bundled_payload_key(name)
	if k in g_bundled_module_images {
		return k
	}
	k2 := module_bundle_key(name)
	if k2 in g_bundled_module_images {
		return k2
	}
	return none
}

// module_image_fill is load_module's Pass 1 from the module's image: true
// with MOD's libs, consts and heads filled; false when the executable carries
// no image for NAME's text (the text is parsed). An image the text does not
// match is a build fault: refused here, naming it.
// g_module_carried_digest_off: CX_MODULE_CARRIED_DIGEST=0 (set_bundled_modules)
// — a built executable hashes its carried texts, as before (the A/B arm)
__global g_module_carried_digest_off = false

// module_carried_digest answers the digest the image of module NAME states
// for its text, when SOURCE is that text as the payload carries it — the
// payload's own bytes, in place (cx-core-code#268). `cx build` wrote the image
// from those bytes (module_heads_image hashed them), so the load need not hash
// them again: sha256 over the whole text read every page of every carried
// module at the start (a built spectral-norm: all 8 of its payload pages, 113
// KB of module text, where its run reads the bodies of a few defs). None —
// the load hashes the text — for a module with no image, a text that is not
// the payload's own bytes, an image of another version, or under
// CX_MODULE_CARRIED_DIGEST=0.
fn module_carried_digest(name string, source string) ?string {
	if g_bundled_module_images.len == 0 || g_module_carried_digest_off {
		return none
	}
	img := module_image_for(name) or { return none }
	carried := module_carried_text(name) or { return none }
	if carried.len != source.len || carried.str != source.str {
		return none
	}
	if img.len < 9 || img[..4] != module_image_magic || img[4] != module_image_version {
		return none
	}
	n := int(u32(img[5]) | (u32(img[6]) << 8) | (u32(img[7]) << 16) | (u32(img[8]) << 24))
	if n <= 0 || 9 + n > img.len {
		return none
	}
	return img[9..9 + n]
}

fn module_image_fill(name string, source string, digest string, mut mod Module) !bool {
	img := module_image_for(name) or { return false }
	// the image is the executable's own bytes for the life of the process: read
	// in place (cx-private#2068), never copied
	mut h := module_heads_from_image_x(name, source, digest, unsafe { img.str.vbytes(img.len) },
		true) or {
		return error('MODULE_IMAGE: module `${name}`: ${err.msg()}')
	}
	mod.libs = h.libs
	mod.consts = h.consts.move()
	mod.heads = h.heads.move()
	mod.rest = h.rest
	return true
}
