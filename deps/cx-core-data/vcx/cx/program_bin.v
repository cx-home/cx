module cx

import math

// program_bin.v — the binary image of a parsed program (cx-core-code#179 piece 2).
//
// emit_program_bin writes a Program — what parse_program / parse_program_eval / parse_program_run
// answer — and parse_program_bin reads it back, so cx build's payload can carry a program and its
// modules' def bodies already parsed, and an executable that never parses program text at run time
// links no program parser or lexer. This file shares module cx with program_parser.v and
// program_lexer.v but calls nothing in them (program_bin_test.v checks its source): what it reaches
// is ast-bin's framing (binary.v BinBuf, framed_bin) and, for a program literal that carries a data
// Node, the data node codec (emit_node_bin / node_from_bin).
//
// Framing is ast-bin's: [u32 LE payload size][payload]. The payload is the magic 'CXPB', a version
// byte, the string table (a count, then each distinct string once: length + bytes), then the
// Program. Counts, lengths and integers are LEB128 varints (integers zigzagged), a string is its
// index in the table, a list its count + items, an option a u8 0/1 + the value, an f64 a
// u8 0 for +0.0 else 1 + its 64 bits LE, an enum its ordinal in a u8 (refused on read past the last
// member), a data Node its emit_node_bin frame behind a length. Every field of every node is written, positions included, so a decoded program is the
// program parse_program answered, field for field.

const program_bin_magic = 'CXPB'
// version 2 (cx-core-code#179): the cx pivots fields ProgramForClause.having (#248) and
// ProgramOrderKey.tuple (#254) are carried; a version-1 image predates them and is refused.
// version 3 (cx-core-code#179): the cx pivots stack's ProgramForClause fields pivot_in (#250),
// join, join_left, join_on (#251) and per_group (#252) are carried, after having, and the clause
// kind pivot_by is read; a version-1 or version-2 image predates them and is refused.
// version 4 (cx-core-code#262): a [?for]'s projection steps (ProgramForComp.projection, each a
// ProgramProjectStep: rename, names, pos) are carried after its clauses; an older image is refused.
const program_bin_version = u8(4)
// a nesting bound for the reader, so a hostile image cannot recurse the stack away (the parser's
// own bound is max_program_parse_depth, 256; images nest deeper than source by a small factor)
const program_bin_max_depth = 4096

// ── encoder ──────────────────────────────────────────────────────────────────

pub fn emit_program_bin(p Program) []u8 {
	mut e := PbEnc{
		buf: []u8{cap: 4096}
	}
	pb_program(mut e, p)
	// the image: header, magic, version, the string table (each distinct string once, in first-use
	// order), then the program, whose strings are indices into the table
	mut b := BinBuf{
		buf: []u8{cap: e.buf.len + e.str_bytes + 2 * e.strs.len + 16}
	}
	b.u32_(0) // size header, set by framed_bin (the one fixed-width field)
	for c in program_bin_magic {
		b.u8_(c)
	}
	b.u8_(program_bin_version)
	mut t := PbEnc{}
	pb_uv(mut t, u64(e.strs.len))
	for s in e.strs {
		pb_uv(mut t, u64(s.len))
		t.raw(s.bytes())
	}
	b.buf << t.buf
	b.buf << e.buf
	return framed_bin(mut b)
}

// ── a kept def: its head and its body in one image, read in place ────────────
//
// https://github.com/cx-home/cx-platform-connector/issues/61 slice S2: a bundled module's forced
// def is kept beside its cached image (code's module_body_image.v) as ONE image of its head (the
// DefNode its head text parses to, every field pb_def writes) and its body (the Program), with
// one string table. The table is the program image's with a 0 byte after each string, so a
// reader that holds the image for the process (a mapped file) answers each string as a view
// into the image — a V string the C side may read up to its 0 — and copies none of them. The
// magic is its own ('CXPK'): a program image is not a kept def, nor the other way round.
const program_bin_kept_magic = 'CXPK'
const program_bin_kept_version = u8(1)

// emit_def_kept_bin is def D's head and its body P as one kept image
pub fn emit_def_kept_bin(d DefNode, p Program) []u8 {
	mut e := PbEnc{
		buf: []u8{cap: 4096}
	}
	pb_def(mut e, d)
	pb_program(mut e, p)
	mut b := BinBuf{
		buf: []u8{cap: e.buf.len + e.str_bytes + 3 * e.strs.len + 16}
	}
	b.u32_(0)
	for c in program_bin_kept_magic {
		b.u8_(c)
	}
	b.u8_(program_bin_kept_version)
	mut t := PbEnc{}
	pb_uv(mut t, u64(e.strs.len))
	for s in e.strs {
		pb_uv(mut t, u64(s.len))
		t.raw(s.bytes())
		t.u8_(0)
	}
	b.buf << t.buf
	b.buf << e.buf
	return framed_bin(mut b)
}

// KeptDefBin is a kept image read back: the def's head and its body
pub struct KeptDefBin {
pub:
	def  DefNode
	prog Program
}

// def_kept_from_bin reads a kept image in place: every string of the head and the body is
// a view into FRAMED, so FRAMED must outlive what it answers (a mapping kept for the process).
// Only the nodes, the lists and the records are built.
pub fn def_kept_from_bin(framed []u8) !KeptDefBin {
	return def_kept_read(framed, false)
}

// def_kept_head_from_bin reads only the head of a kept image (its DefNode), in place as
// def_kept_from_bin does: a def's compile at its heat line needs its head, not a second body
pub fn def_kept_head_from_bin(framed []u8) !DefNode {
	return def_kept_read(framed, true)!.def
}

fn def_kept_read(framed []u8, head_only bool) !KeptDefBin {
	if framed.len < 4 {
		return error('program_bin: kept image too short for its size header')
	}
	size := u32(framed[0]) | (u32(framed[1]) << 8) | (u32(framed[2]) << 16) | (u32(framed[3]) << 24)
	if u64(4) + u64(size) != u64(framed.len) {
		return error('program_bin: kept image size (${size}) disagrees with the ${framed.len - 4} byte(s) after the header')
	}
	mut r := PbDec{
		buf: unsafe { framed[4..] }
	}
	for c in program_bin_kept_magic {
		if r.read_u8() != c {
			return error('program_bin: not a kept def image (magic)')
		}
	}
	v := r.read_u8()
	if v != program_bin_kept_version {
		return error('program_bin: unsupported kept image version ${v}')
	}
	ns := pbr_count(mut r, 'the string table')
	r.strs = []string{len: ns}
	// each view is stored through the array's pointer: a string literal pushed by `<<` is
	// cloned, and the clone is what a view must not be
	sp := unsafe { &string(r.strs.data) }
	for i in 0 .. ns {
		n := pbr_count(mut r, 'a string length')
		if r.pos + n >= r.buf.len || r.buf[r.pos + n] != 0 {
			return error('program_bin: a kept string is not closed by its 0 byte')
		}
		unsafe {
			sp[i] = string{
				str:    &u8(r.buf.data) + r.pos
				len:    n
				is_lit: 1
			}
		}
		r.pos += n + 1
	}
	d := pbr_def(mut r)!
	r.pb_whole()!
	if head_only {
		return KeptDefBin{
			def:  d
			prog: Program{
				body: ProgramWildcard{}
			}
		}
	}
	p := pbr_program(mut r, 0)!
	r.pb_whole()!
	if r.pos != r.buf.len {
		return error('program_bin: ${r.buf.len - r.pos} byte(s) after the kept def')
	}
	// the nodes hold the strings' own headers: the table is not read again
	unsafe { r.strs.free() }
	return KeptDefBin{
		def:  d
		prog: p
	}
}

// PbEnc is the program encoder's buffer and its string table
struct PbEnc {
mut:
	buf       []u8
	ids       map[string]int
	strs      []string
	str_bytes int
}

fn (mut b PbEnc) u8_(v u8) {
	b.buf << v
}

fn (mut b PbEnc) u32_(v u32) {
	b.buf << u8(v & 0xFF)
	b.buf << u8((v >> 8) & 0xFF)
	b.buf << u8((v >> 16) & 0xFF)
	b.buf << u8(v >> 24)
}

fn (mut b PbEnc) raw(bs []u8) {
	if bs.len == 0 {
		return
	}
	old_len := b.buf.len
	unsafe {
		b.buf.grow_len(bs.len)
		vmemcpy(&b.buf[old_len], bs.data, bs.len)
	}
}

// pb_uv writes an unsigned LEB128 varint: seven bits a byte, low first, the high bit set on every
// byte but the last. Counts, lengths and (zigzagged) integers are written so: most are small.
fn pb_uv(mut b PbEnc, v u64) {
	mut x := v
	for x >= 0x80 {
		b.u8_(u8(x & 0x7F) | 0x80)
		x >>= 7
	}
	b.u8_(u8(x))
}

fn pb_i64(mut b PbEnc, v i64) {
	pb_uv(mut b, (u64(v) << 1) ^ u64(v >> 63))
}

fn pb_int(mut b PbEnc, v int) {
	pb_i64(mut b, i64(v))
}

// an f64 is a u8 0 for +0.0 (every literal that is not a float), else 1 and its 64 bits
fn pb_f64(mut b PbEnc, v f64) {
	bits := math.f64_bits(v)
	if bits == 0 {
		b.u8_(0)
		return
	}
	b.u8_(1)
	b.u32_(u32(bits & 0xFFFF_FFFF))
	b.u32_(u32(bits >> 32))
}

// a string is its index in the table, which holds it once however often the program repeats it
fn pb_str(mut b PbEnc, s string) {
	mut id := b.ids[s] or { -1 }
	if id < 0 {
		id = b.strs.len
		b.ids[s] = id
		b.strs << s
		b.str_bytes += s.len
	}
	pb_uv(mut b, u64(id))
}

fn pb_optstr(mut b PbEnc, s ?string) {
	if v := s {
		b.u8_(1)
		pb_str(mut b, v)
	} else {
		b.u8_(0)
	}
}

fn pb_bool(mut b PbEnc, v bool) {
	b.u8_(if v { u8(1) } else { u8(0) })
}

fn pb_strs(mut b PbEnc, ss []string) {
	pb_uv(mut b, u64(ss.len))
	for s in ss {
		pb_str(mut b, s)
	}
}

fn pb_pos(mut b PbEnc, p Position) {
	pb_int(mut b, p.offset)
	pb_int(mut b, p.line)
	pb_int(mut b, p.col)
	pb_bool(mut b, p.foreign)
	pb_int(mut b, p.file)
}

fn pb_optnode(mut b PbEnc, n ?ProgramNode) {
	if v := n {
		b.u8_(1)
		pb_node(mut b, v)
	} else {
		b.u8_(0)
	}
}

fn pb_nodes(mut b PbEnc, ns []ProgramNode) {
	pb_uv(mut b, u64(ns.len))
	for n in ns {
		pb_node(mut b, n)
	}
}

fn pb_program(mut b PbEnc, p Program) {
	pb_node(mut b, p.body)
	pb_pos(mut b, p.pos)
	pb_uv(mut b, u64(p.comments.len))
	for c in p.comments {
		pb_str(mut b, c.text)
		pb_pos(mut b, c.pos)
		pb_int(mut b, c.end_offset)
		pb_bool(mut b, c.own_line)
		pb_int(mut b, c.depth)
	}
}

// the node tags, in ProgramNode's variant order
fn pb_node(mut b PbEnc, n ProgramNode) {
	match n {
		Program {
			b.u8_(0)
			pb_program(mut b, n)
		}
		ProgramBinding {
			b.u8_(1)
			pb_binding(mut b, n)
		}
		ProgramCall {
			b.u8_(2)
			pb_str(mut b, n.name)
			pb_nodes(mut b, n.args())
			pb_bool(mut b, n.fallible())
			pb_bool(mut b, n.must_succeed())
			pb_bool(mut b, n.explicit_call())
			pb_strs(mut b, n.arg_labels())
			pb_steps(mut b, n.path())
			pb_pos(mut b, n.pos())
		}
		ProgramPattern {
			b.u8_(3)
			b.u8_(u8(n.head.kind))
			pb_str(mut b, n.head.value)
			pb_str(mut b, n.head.bind)
			pb_uv(mut b, u64(n.attrs.len))
			for a in n.attrs {
				b.u8_(u8(a.kind))
				pb_str(mut b, a.name)
				pb_str(mut b, a.op)
				pb_optnode(mut b, a.value)
				pb_str(mut b, a.type_name)
				pb_str(mut b, a.bind)
			}
			pb_bool(mut b, n.direct)
			pb_nodes(mut b, n.body)
			pb_pos(mut b, n.pos)
		}
		ProgramDirective {
			b.u8_(4)
			pb_str(mut b, n.name)
			pb_slots(mut b, n.slots())
			pb_steps(mut b, n.path())
			pb_pos(mut b, n.pos())
			if isnil(n.pre()) {
				b.u8_(0)
			} else {
				b.u8_(1)
				pb_def(mut b, n.pre().def)
				pb_program(mut b, n.pre().body)
			}
		}
		ProgramForComp {
			b.u8_(5)
			pb_uv(mut b, u64(n.clauses.len))
			for c in n.clauses {
				pb_clause(mut b, c)
			}
			pb_uv(mut b, u64(n.projection.len))
			for st in n.projection {
				pb_bool(mut b, st.rename)
				pb_strs(mut b, st.names)
				pb_pos(mut b, st.pos)
			}
			pb_node(mut b, n.yield)
			pb_optnode(mut b, n.yield_value)
			b.u8_(u8(n.yield_form))
			b.u8_(u8(n.outer_form))
			pb_steps(mut b, n.path)
			pb_pos(mut b, n.pos)
		}
		ProgramLiteral {
			b.u8_(6)
			pb_literal(mut b, n)
		}
		ProgramPathExpr {
			b.u8_(7)
			b.u8_(u8(n.leading))
			pb_uv(mut b, u64(n.steps.len))
			for s in n.steps {
				b.u8_(u8(s.axis))
				pb_bool(mut b, s.axis_explicit)
				pb_str(mut b, s.name)
				b.u8_(u8(s.ns_kind))
				pb_str(mut b, s.ns_prefix)
				b.u8_(u8(s.kind_test))
				pb_preds(mut b, s.predicates)
				pb_str(mut b, s.bind)
				pb_pos(mut b, s.pos)
			}
			pb_pos(mut b, n.pos)
		}
		ProgramSliceAccess {
			b.u8_(8)
			pb_binding(mut b, n.binding)
			pb_axes(mut b, n.axes)
			pb_pos(mut b, n.pos)
		}
		ProgramSliceLiteral {
			b.u8_(9)
			pb_axes(mut b, n.axes)
			pb_steps(mut b, n.path)
			pb_pos(mut b, n.pos)
		}
		ProgramWildcard {
			b.u8_(10)
			pb_bool(mut b, n.deep)
			pb_pos(mut b, n.pos)
		}
	}
}

fn pb_binding(mut b PbEnc, n ProgramBinding) {
	pb_str(mut b, n.name)
	pb_steps(mut b, n.path())
	pb_pos(mut b, n.pos())
	pb_str(mut b, n.type_test())
	pb_bool(mut b, n.is_rest())
}

fn pb_steps(mut b PbEnc, steps []ProgramPathStep) {
	pb_uv(mut b, u64(steps.len))
	for s in steps {
		b.u8_(u8(s.kind))
		pb_str(mut b, s.name)
		pb_str(mut b, s.computed_name)
		pb_str(mut b, s.name_kind)
		b.u8_(u8(s.kind_test))
		pb_preds(mut b, s.predicates)
	}
}

fn pb_preds(mut b PbEnc, preds []ProgramPathPredicate) {
	pb_uv(mut b, u64(preds.len))
	for p in preds {
		b.u8_(u8(p.kind))
		pb_i64(mut b, p.int_index)
		b.u8_(u8(p.attr_kind))
		pb_str(mut b, p.attr_name)
		pb_str(mut b, p.attr_op)
		pb_optnode(mut b, p.attr_value)
		pb_str(mut b, p.type_name)
		pb_optnode(mut b, p.body)
		pb_pos(mut b, p.pos)
	}
}

fn pb_slots(mut b PbEnc, slots []ProgramSlot) {
	pb_uv(mut b, u64(slots.len))
	for s in slots {
		b.u8_(u8(s.kind))
		pb_str(mut b, s.label)
		pb_node(mut b, s.value)
	}
}

fn pb_axes(mut b PbEnc, axes []SliceAxis) {
	pb_uv(mut b, u64(axes.len))
	for a in axes {
		b.u8_(u8(a.kind))
		pb_optnode(mut b, a.start)
		pb_optnode(mut b, a.stop)
		pb_optnode(mut b, a.step)
		pb_pos(mut b, a.pos)
	}
}

fn pb_clause(mut b PbEnc, c ProgramForClause) {
	b.u8_(u8(c.kind))
	pb_str(mut b, c.bind)
	pb_optnode(mut b, c.source)
	pb_optnode(mut b, c.expr)
	pb_uv(mut b, u64(c.order_keys.len))
	for k in c.order_keys {
		pb_node(mut b, k.expr)
		pb_str(mut b, k.direction)
		pb_bool(mut b, k.tuple)
	}
	pb_optnode(mut b, c.pattern)
	pb_int(mut b, c.par_width)
	pb_bool(mut b, c.par_max)
	pb_bool(mut b, c.after_yield)
	pb_bool(mut b, c.window_rows)
	pb_i64(mut b, c.window_lo)
	pb_i64(mut b, c.window_hi)
	pb_bool(mut b, c.window_lo_unbounded)
	pb_bool(mut b, c.window_hi_unbounded)
	pb_pos(mut b, c.pos)
	pb_bool(mut b, c.having)
	pb_optnode(mut b, c.pivot_in)
	pb_bool(mut b, c.join)
	pb_bool(mut b, c.join_left)
	pb_bool(mut b, c.join_on)
	pb_bool(mut b, c.per_group)
}

fn pb_literal(mut b PbEnc, l ProgramLiteral) {
	b.u8_(u8(l.kind))
	pb_bool(mut b, l.bare_run())
	pb_bool(mut b, l.prose_body())
	pb_bool(mut b, l.one_tuple())
	pb_bool(mut b, l.splice_slot())
	pb_str(mut b, l.str_val())
	pb_str(mut b, l.src())
	pb_i64(mut b, l.int_val())
	pb_f64(mut b, l.flt_val())
	pb_nodes(mut b, l.items())
	pb_str(mut b, l.name())
	pb_uv(mut b, u64(l.attrs().len))
	for a in l.attrs() {
		pb_str(mut b, a.name)
		pb_node(mut b, a.value)
		pb_str(mut b, a.data_type)
	}
	pb_pos(mut b, l.pos())
	pb_bool(mut b, l.bool_val())
	pb_str(mut b, l.dur_val())
	pb_slots(mut b, l.slots())
	if isnil(l.x()) {
		b.u8_(0)
		return
	}
	b.u8_(1)
	x := l.x()
	pb_strs(mut b, x.keys)
	pb_strs(mut b, x.key_kinds)
	pb_strs(mut b, x.decl_kinds)
	pb_uv(mut b, u64(x.def_params.len))
	for p in x.def_params {
		pb_param(mut b, p)
	}
	pb_optnode(mut b, x.name_expr)
	if nd := x.node {
		b.u8_(1)
		nb := emit_node_bin(nd)
		pb_uv(mut b, u64(nb.len))
		b.raw(nb)
	} else {
		b.u8_(0)
	}
	pb_str(mut b, x.data_type)
	pb_steps(mut b, x.path)
}

fn pb_loc(mut b PbEnc, l ?DefLoc) {
	if v := l {
		b.u8_(1)
		pb_int(mut b, v.start)
		pb_int(mut b, v.end)
	} else {
		b.u8_(0)
	}
}

fn pb_opttype(mut b PbEnc, t ?TypeExpr) {
	if v := t {
		b.u8_(1)
		pb_type(mut b, v)
	} else {
		b.u8_(0)
	}
}

fn pb_type(mut b PbEnc, t TypeExpr) {
	b.u8_(u8(t.kind))
	pb_optstr(mut b, t.name)
	pb_uv(mut b, u64(t.members.len))
	for m in t.members {
		pb_type(mut b, m)
	}
	pb_str(mut b, t.source)
	if v := t.loc {
		b.u8_(1)
		pb_int(mut b, v.start)
		pb_int(mut b, v.end)
	} else {
		b.u8_(0)
	}
}

fn pb_param(mut b PbEnc, p DefParam) {
	pb_str(mut b, p.name)
	pb_optstr(mut b, p.type_expr_source)
	pb_opttype(mut b, p.type_expr)
	pb_bool(mut b, p.is_named)
	pb_bool(mut b, p.is_rest)
	pb_optstr(mut b, p.default)
	pb_optstr(mut b, p.pattern)
	pb_loc(mut b, p.loc)
}

fn pb_def(mut b PbEnc, d DefNode) {
	pb_str(mut b, d.name)
	pb_uv(mut b, u64(d.params.len))
	for p in d.params {
		pb_param(mut b, p)
	}
	pb_str(mut b, d.body)
	pb_optstr(mut b, d.returns_type_source)
	pb_opttype(mut b, d.returns_type_expr)
	pb_optstr(mut b, d.scope)
	b.u8_(u8(d.purity))
	pb_bool(mut b, d.purity_explicit)
	pb_optstr(mut b, d.source)
	pb_loc(mut b, d.loc)
	pb_int(mut b, d.name_end)
	pb_int(mut b, d.params_start)
	pb_int(mut b, d.params_end)
	pb_int(mut b, d.body_start)
	pb_int(mut b, d.body_end)
	pb_bool(mut b, d.has_effects)
	pb_uv(mut b, u64(d.effects.len))
	for e in d.effects {
		pb_str(mut b, e.cap)
		pb_strs(mut b, e.scopes)
	}
	pb_strs(mut b, d.requires)
	pb_strs(mut b, d.preconditions)
	pb_bool(mut b, d.is_idempotent)
	pb_bool(mut b, d.is_memo)
	pb_str(mut b, d.idem_window)
	pb_str(mut b, d.compensates)
	pb_bool(mut b, d.has_requires_at)
	pb_str(mut b, d.requires_at_stream)
	pb_i64(mut b, d.requires_at_seq)
	pb_str(mut b, d.requires_at_hash)
}

// ── decoder ──────────────────────────────────────────────────────────────────

pub fn parse_program_bin(framed []u8) !Program {
	if framed.len < 4 {
		return error('program_bin: input too short for size header')
	}
	size := u32(framed[0]) | (u32(framed[1]) << 8) | (u32(framed[2]) << 16) | (u32(framed[3]) << 24)
	if u64(4) + u64(size) != u64(framed.len) {
		return error('program_bin: declared payload (${size}) disagrees with the ${framed.len - 4} byte(s) after the header')
	}
	mut r := PbDec{
		buf: unsafe { framed[4..] }
	}
	for c in program_bin_magic {
		if r.read_u8() != c {
			return error('program_bin: not a program image (magic)')
		}
	}
	v := r.read_u8()
	if v != program_bin_version {
		return error('program_bin: unsupported version ${v} (this reader reads version ${program_bin_version}; re-encode the program)')
	}
	ns := pbr_count(mut r, 'the string table')
	r.strs = []string{cap: ns}
	for _ in 0 .. ns {
		n := pbr_count(mut r, 'a string length')
		r.strs << r.buf[r.pos..r.pos + n].bytestr()
		r.pos += n
	}
	p := pbr_program(mut r, 0)!
	r.pb_whole()!
	if r.pos != r.buf.len {
		return error('program_bin: ${r.buf.len - r.pos} byte(s) after the program')
	}
	return p
}

struct PbOptNode {
	val ?ProgramNode
}

// PbDec is the program decoder: the ast-bin reader and the image's string table. A field's reader
// (read_u8, pbr_uv, pbr_str, pbr_bool, …) answers a plain value: a program node has a dozen fields of a
// byte or two, and a V result built, tested and copied for each was most of a node's decode. What a
// field's reader finds wrong it keeps in `bad` — the first one — and answers a zero from there on, with
// nothing left to read: a count is 0, so no list grows, and a node's reader (pbr_node, pbr_type) and the
// two whole-image readers raise it (pb_whole). Because a plain call in a struct literal is ordered by the C
// compiler, not by the line it is written on, each field is read into a local first, in image order.
struct PbDec {
mut:
	buf  []u8
	pos  int
	strs []string
	bad  string
}

// fail keeps the first thing found wrong and leaves nothing to read
@[cold; noinline]
fn (mut r PbDec) fail(msg string) {
	if r.bad == '' {
		r.bad = 'program_bin: ' + msg
	}
	r.pos = r.buf.len
}

// pb_whole raises what a field's reader kept
@[inline]
fn (r &PbDec) pb_whole() ! {
	if r.bad.len != 0 {
		return error(r.bad)
	}
}

@[inline]
fn (mut r PbDec) read_u8() u8 {
	if r.pos >= r.buf.len {
		r.fail('unexpected end of input')
		return 0
	}
	v := unsafe { (&u8(r.buf.data))[r.pos] }
	r.pos++
	return v
}

fn (mut r PbDec) read_u32() u32 {
	if r.buf.len - r.pos < 4 {
		r.fail('truncated u32')
		return 0
	}
	v := u32(r.buf[r.pos]) | (u32(r.buf[r.pos + 1]) << 8) | (u32(r.buf[r.pos + 2]) << 16) | (u32(r.buf[
		r.pos + 3]) << 24)
	r.pos += 4
	return v
}

@[inline]
fn pbr_enum(mut r PbDec, members int, what string) u8 {
	v := r.read_u8()
	if int(v) >= members {
		r.fail('${what} ${v} is past its last member')
		return 0
	}
	return v
}

// pbr_uv: one byte is the common case (a string's index, a count, a small offset)
@[inline]
fn pbr_uv(mut r PbDec) u64 {
	if r.pos < r.buf.len {
		c := unsafe { (&u8(r.buf.data))[r.pos] }
		if c < 0x80 {
			r.pos++
			return u64(c)
		}
	}
	return pbr_uv_long(mut r)
}

fn pbr_uv_long(mut r PbDec) u64 {
	mut v := u64(0)
	mut shift := u32(0)
	for {
		c := r.read_u8()
		if shift == 63 && c > 1 {
			r.fail('varint past 64 bits')
			return 0
		}
		v |= u64(c & 0x7F) << shift
		if c & 0x80 == 0 {
			break
		}
		shift += 7
		if shift > 63 {
			r.fail('varint past 64 bits')
			return 0
		}
	}
	// a varint the image ends inside of is no value
	return if r.bad.len == 0 { v } else { u64(0) }
}

@[inline]
fn pbr_i64(mut r PbDec) i64 {
	u := pbr_uv(mut r)
	return i64(u >> 1) ^ -i64(u & 1)
}

@[inline]
fn pbr_int(mut r PbDec) int {
	v := pbr_i64(mut r)
	if v < i64(min_i32) || v > i64(max_i32) {
		r.fail('integer ${v} is past an int')
		return 0
	}
	return int(v)
}

fn pbr_f64(mut r PbDec) f64 {
	if !pbr_bool(mut r) {
		return 0.0
	}
	lo := u64(r.read_u32())
	hi := u64(r.read_u32())
	return math.f64_from_bits(lo | (hi << 32))
}

@[inline]
fn pbr_str(mut r PbDec) string {
	id := pbr_uv(mut r)
	if id >= u64(r.strs.len) {
		r.fail('string ${id} is past the ${r.strs.len}-string table')
		return ''
	}
	return unsafe { (&string(r.strs.data))[int(id)] }
}

fn pbr_optstr(mut r PbDec) OptStr {
	if pbr_bool(mut r) {
		return OptStr{
			val: pbr_str(mut r)
		}
	}
	return OptStr{}
}

@[inline]
fn pbr_bool(mut r PbDec) bool {
	v := r.read_u8()
	if v > 1 {
		r.fail('invalid bool ${v}')
		return false
	}
	return v == 1
}

@[inline]
fn pbr_count(mut r PbDec, what string) int {
	n := pbr_uv(mut r)
	if n > u64(r.buf.len - r.pos) {
		r.fail('${what} ${n} exceeds the ${r.buf.len - r.pos} byte(s) left')
		return 0
	}
	return int(n)
}

fn pbr_strs(mut r PbDec) []string {
	n := pbr_count(mut r, 'a string list')
	if n == 0 {
		return no_strings
	}
	mut out := []string{cap: n}
	for _ in 0 .. n {
		out << pbr_str(mut r)
	}
	return out
}

// pbr_labels reads a call's labels. They are nearly always all empty: then nothing is built, the
// answer is a view of the one blank list (program_call keeps a mark for it).
fn pbr_labels(mut r PbDec) []string {
	at := r.pos
	n := pbr_count(mut r, 'a string list')
	if n > 0 && n <= blank_labels.len {
		mut blank := true
		for _ in 0 .. n {
			if pbr_str(mut r).len != 0 {
				blank = false
				break
			}
		}
		if blank {
			return unsafe { blank_labels[..n] }
		}
	}
	if r.bad.len == 0 {
		r.pos = at
	}
	return pbr_strs(mut r)
}

// pbr_pos_fast reads a position in one pass, (every node has one). It answers false,
// with nothing read, for a position whose bytes are not plainly whole (the end of the image, an
// integer past an int, a bad bool): pbr_pos then reads it field by field and names what is wrong.
fn pbr_pos_fast(mut r PbDec, mut out Position) bool {
	// four ints of at most 5 bytes and one bool
	if r.buf.len - r.pos < 21 {
		return false
	}
	b := unsafe { &u8(r.buf.data) }
	mut at := r.pos
	mut v := [4]int{}
	mut foreign := false
	for i in 0 .. 4 {
		if i == 3 {
			f := unsafe { b[at] }
			if f > 1 {
				return false
			}
			foreign = f == 1
			at++
		}
		mut u := u64(0)
		mut shift := u32(0)
		for {
			c := unsafe { b[at] }
			at++
			u |= u64(c & 0x7F) << shift
			if c < 0x80 {
				break
			}
			shift += 7
			if shift > 28 {
				return false
			}
		}
		if u > u64(max_u32) {
			return false
		}
		v[i] = int(i64(u >> 1) ^ -i64(u & 1))
	}
	out = Position{
		offset:  v[0]
		line:    v[1]
		col:     v[2]
		foreign: foreign
		file:    v[3]
	}
	r.pos = at
	return true
}

fn pbr_pos(mut r PbDec) Position {
	mut p := Position{}
	if pbr_pos_fast(mut r, mut p) {
		return p
	}
	offset := pbr_int(mut r)
	line := pbr_int(mut r)
	col := pbr_int(mut r)
	foreign := pbr_bool(mut r)
	file := pbr_int(mut r)
	return Position{
		offset:  offset
		line:    line
		col:     col
		foreign: foreign
		file:    file
	}
}

fn pbr_optnode(mut r PbDec, depth int) !PbOptNode {
	if pbr_bool(mut r) {
		return PbOptNode{
			val: pbr_node(mut r, depth)!
		}
	}
	return PbOptNode{}
}

fn pbr_nodes(mut r PbDec, depth int) ![]ProgramNode {
	n := pbr_count(mut r, 'a node list')
	if n == 0 {
		return no_nodes
	}
	// a list of just its nodes: a node keeps its address and count (node_list)
	mut out := node_list(unsafe { voidptr(vcalloc(n * int(sizeof(ProgramNode)))) }, u32(n))
	for i in 0 .. n {
		node := pbr_node(mut r, depth)!
		out[i] = node
	}
	return out
}

fn pbr_program(mut r PbDec, depth int) !Program {
	body := pbr_node(mut r, depth + 1)!
	pos := pbr_pos(mut r)
	n := pbr_count(mut r, 'the comment list')
	mut comments := []ProgramComment{cap: n}
	for _ in 0 .. n {
		f_text := pbr_str(mut r)
		f_pos := pbr_pos(mut r)
		f_end_offset := pbr_int(mut r)
		f_own_line := pbr_bool(mut r)
		f_depth := pbr_int(mut r)
		comments << ProgramComment{
			text:       f_text
			pos:        f_pos
			end_offset: f_end_offset
			own_line:   f_own_line
			depth:      f_depth
		}
	}
	return Program{
		body:     body
		pos:      pos
		comments: comments
	}
}

fn pbr_node(mut r PbDec, depth int) !ProgramNode {
	if depth > program_bin_max_depth {
		return error('program_bin: nesting past ${program_bin_max_depth}')
	}
	d := depth + 1
	tag := r.read_u8()
	r.pb_whole()!
	match tag {
		0 {
			return pbr_program(mut r, d)!
		}
		1 {
			return pbr_binding(mut r, d)!
		}
		2 {
			f_name := pbr_str(mut r)
			f_args := pbr_nodes(mut r, d)!
			f_fallible := pbr_bool(mut r)
			f_must_succeed := pbr_bool(mut r)
			f_explicit_call := pbr_bool(mut r)
			f_arg_labels := pbr_labels(mut r)
			f_path := pbr_steps(mut r, d)!
			f_pos := pbr_pos(mut r)
			return program_call(ProgramCallFields{
				name:          f_name
				args:          f_args
				fallible:      f_fallible
				must_succeed:  f_must_succeed
				explicit_call: f_explicit_call
				arg_labels:    f_arg_labels
				path:          f_path
				pos:           f_pos
			})
		}
		3 {
			h_kind := unsafe { ProgramPatternHeadKind(pbr_enum(mut r, 4, 'a pattern head kind')) }
			h_value := pbr_str(mut r)
			h_bind := pbr_str(mut r)
			head := ProgramPatternHead{
				kind:  h_kind
				value: h_value
				bind:  h_bind
			}
			na := pbr_count(mut r, 'the pattern attribute list')
			mut attrs := if na == 0 { unsafe { no_pattern_attrs } } else { []ProgramPatternAttr{cap: na} }
			for _ in 0 .. na {
				f_kind := unsafe { ProgramPatternAttrKind(pbr_enum(mut r, 6,
					'a pattern attribute kind')) }
				f_name := pbr_str(mut r)
				f_op := pbr_str(mut r)
				f_value := pbr_optnode(mut r, d)!.val
				f_type_name := pbr_str(mut r)
				f_bind := pbr_str(mut r)
				attrs << ProgramPatternAttr{
					kind:      f_kind
					name:      f_name
					op:        f_op
					value:     f_value
					type_name: f_type_name
					bind:      f_bind
				}
			}
			f_direct := pbr_bool(mut r)
			f_body := pbr_nodes(mut r, d)!
			f_pos := pbr_pos(mut r)
			return ProgramPattern{
				head:   head
				attrs:  attrs
				direct: f_direct
				body:   f_body
				pos:    f_pos
			}
		}
		4 {
			name := pbr_str(mut r)
			slots := pbr_slots(mut r, d)!
			path := pbr_steps(mut r, d)!
			pos := pbr_pos(mut r)
			mut pre := &PreDef(unsafe { nil })
			if pbr_bool(mut r) {
				def := pbr_def(mut r)!
				body := pbr_program(mut r, d)!
				pre = &PreDef{
					def:  def
					body: body
				}
			}
			return program_directive(ProgramDirectiveFields{
				name:  name
				slots: slots
				path:  path
				pos:   pos
				pre:   pre
			})
		}
		5 {
			nc := pbr_count(mut r, 'the clause list')
			mut clauses := []ProgramForClause{cap: nc}
			for _ in 0 .. nc {
				clauses << pbr_clause(mut r, d)!
			}
			np := pbr_count(mut r, 'the projection list')
			mut projection := if np == 0 { unsafe { no_project_steps } } else { []ProgramProjectStep{cap: np} }
			for _ in 0 .. np {
				f_rename := pbr_bool(mut r)
				f_names := pbr_strs(mut r)
				f_pos := pbr_pos(mut r)
				projection << ProgramProjectStep{
					rename: f_rename
					names:  f_names
					pos:    f_pos
				}
			}
			f_yield := pbr_node(mut r, d)!
			f_yield_value := pbr_optnode(mut r, d)!.val
			f_yield_form := unsafe { ProgramForCompYieldForm(pbr_enum(mut r, 3, 'a yield form')) }
			f_outer_form := unsafe { ProgramForCompOuterForm(pbr_enum(mut r, 3, 'an outer form')) }
			f_path := pbr_steps(mut r, d)!
			f_pos := pbr_pos(mut r)
			return ProgramForComp{
				clauses:     clauses
				projection:  projection
				yield:       f_yield
				yield_value: f_yield_value
				yield_form:  f_yield_form
				outer_form:  f_outer_form
				path:        f_path
				pos:         f_pos
			}
		}
		6 {
			return pbr_literal(mut r, d)!
		}
		7 {
			leading := unsafe { ProgramPathLeading(pbr_enum(mut r, 3, 'a path leading')) }
			ns := pbr_count(mut r, 'the path step list')
			mut steps := []ProgramPathExprStep{cap: ns}
			for _ in 0 .. ns {
				f_axis := unsafe { ProgramPathAxis(pbr_enum(mut r, 12, 'a path axis')) }
				f_axis_explicit := pbr_bool(mut r)
				f_name := pbr_str(mut r)
				f_ns_kind := unsafe { ProgramPathNsKind(pbr_enum(mut r, 4, 'a namespace test')) }
				f_ns_prefix := pbr_str(mut r)
				f_kind_test := unsafe { ProgramPathKindTest(pbr_enum(mut r, 5, 'a kind test')) }
				f_predicates := pbr_preds(mut r, d)!
				f_bind := pbr_str(mut r)
				f_pos := pbr_pos(mut r)
				steps << ProgramPathExprStep{
					axis:          f_axis
					axis_explicit: f_axis_explicit
					name:          f_name
					ns_kind:       f_ns_kind
					ns_prefix:     f_ns_prefix
					kind_test:     f_kind_test
					predicates:    f_predicates
					bind:          f_bind
					pos:           f_pos
				}
			}
			return ProgramPathExpr{
				leading: leading
				steps:   steps
				pos:     pbr_pos(mut r)
			}
		}
		8 {
			f_binding := pbr_binding(mut r, d)!
			f_axes := pbr_axes(mut r, d)!
			f_pos := pbr_pos(mut r)
			return ProgramSliceAccess{
				binding: f_binding
				axes:    f_axes
				pos:     f_pos
			}
		}
		9 {
			f_axes := pbr_axes(mut r, d)!
			f_path := pbr_steps(mut r, d)!
			f_pos := pbr_pos(mut r)
			return ProgramSliceLiteral{
				axes: f_axes
				path: f_path
				pos:  f_pos
			}
		}
		10 {
			f_deep := pbr_bool(mut r)
			f_pos := pbr_pos(mut r)
			return ProgramWildcard{
				deep: f_deep
				pos:  f_pos
			}
		}
		else {
			return error('program_bin: unknown node tag ${tag}')
		}
	}
}

fn pbr_binding(mut r PbDec, depth int) !ProgramBinding {
	f_name := pbr_str(mut r)
	f_path := pbr_steps(mut r, depth)!
	f_pos := pbr_pos(mut r)
	f_type_test := pbr_str(mut r)
	f_is_rest := pbr_bool(mut r)
	return program_binding(ProgramBindingFields{
		name:      f_name
		path:      f_path
		pos:       f_pos
		type_test: f_type_test
		is_rest:   f_is_rest
	})
}

fn pbr_steps(mut r PbDec, depth int) ![]ProgramPathStep {
	n := pbr_count(mut r, 'the path step list')
	if n == 0 {
		return no_path_steps
	}
	mut out := []ProgramPathStep{cap: n}
	for _ in 0 .. n {
		f_kind := unsafe { PathStepKind(pbr_enum(mut r, 7, 'a path step kind')) }
		f_name := pbr_str(mut r)
		f_computed_name := pbr_str(mut r)
		f_name_kind := pbr_str(mut r)
		f_kind_test := unsafe { ProgramPathKindTest(pbr_enum(mut r, 5, 'a kind test')) }
		f_predicates := pbr_preds(mut r, depth)!
		out << ProgramPathStep{
			kind:          f_kind
			name:          f_name
			computed_name: f_computed_name
			name_kind:     f_name_kind
			kind_test:     f_kind_test
			predicates:    f_predicates
		}
	}
	return out
}

fn pbr_preds(mut r PbDec, depth int) ![]ProgramPathPredicate {
	n := pbr_count(mut r, 'the predicate list')
	if n == 0 {
		return no_predicates
	}
	mut out := []ProgramPathPredicate{cap: n}
	for _ in 0 .. n {
		f_kind := unsafe { ProgramPathPredicateKind(pbr_enum(mut r, 3, 'a predicate kind')) }
		f_int_index := pbr_i64(mut r)
		f_attr_kind := unsafe { ProgramPatternAttrKind(pbr_enum(mut r, 6,
			'a pattern attribute kind')) }
		f_attr_name := pbr_str(mut r)
		f_attr_op := pbr_str(mut r)
		f_attr_value := pbr_optnode(mut r, depth)!.val
		f_type_name := pbr_str(mut r)
		f_body := pbr_optnode(mut r, depth)!.val
		f_pos := pbr_pos(mut r)
		out << ProgramPathPredicate{
			kind:       f_kind
			int_index:  f_int_index
			attr_kind:  f_attr_kind
			attr_name:  f_attr_name
			attr_op:    f_attr_op
			attr_value: f_attr_value
			type_name:  f_type_name
			body:       f_body
			pos:        f_pos
		}
	}
	return out
}

fn pbr_slots(mut r PbDec, depth int) ![]ProgramSlot {
	n := pbr_count(mut r, 'the slot list')
	if n == 0 {
		return no_slots
	}
	mut out := slot_list(unsafe { voidptr(vcalloc(n * int(sizeof(ProgramSlot)))) }, u32(n))
	for i in 0 .. n {
		f_kind := unsafe { ProgramSlotKind(pbr_enum(mut r, 2, 'a slot kind')) }
		f_label := pbr_str(mut r)
		f_value := pbr_node(mut r, depth)!
		out[i] = ProgramSlot{
			kind:  f_kind
			label: f_label
			value: f_value
		}
	}
	return out
}

fn pbr_axes(mut r PbDec, depth int) ![]SliceAxis {
	n := pbr_count(mut r, 'the slice axis list')
	mut out := []SliceAxis{cap: n}
	for _ in 0 .. n {
		f_kind := unsafe { SliceAxisKind(pbr_enum(mut r, 3, 'a slice axis kind')) }
		f_start := pbr_optnode(mut r, depth)!.val
		f_stop := pbr_optnode(mut r, depth)!.val
		f_step := pbr_optnode(mut r, depth)!.val
		f_pos := pbr_pos(mut r)
		out << SliceAxis{
			kind:  f_kind
			start: f_start
			stop:  f_stop
			step:  f_step
			pos:   f_pos
		}
	}
	return out
}

fn pbr_clause(mut r PbDec, depth int) !ProgramForClause {
	kind := unsafe { ProgramForClauseKind(pbr_enum(mut r, 16, 'a for clause kind')) }
	bind := pbr_str(mut r)
	source := pbr_optnode(mut r, depth)!.val
	expr := pbr_optnode(mut r, depth)!.val
	nk := pbr_count(mut r, 'the order key list')
	mut keys := if nk == 0 { unsafe { no_order_keys } } else { []ProgramOrderKey{cap: nk} }
	for _ in 0 .. nk {
		kexpr := pbr_node(mut r, depth)!
		direction := pbr_str(mut r)
		tuple := pbr_bool(mut r)
		keys << ProgramOrderKey{
			expr:      kexpr
			direction: direction
			tuple:     tuple
		}
	}
	// read in image order into locals: a struct literal's fields are not read in the order written
	pattern := pbr_optnode(mut r, depth)!.val
	par_width := pbr_int(mut r)
	par_max := pbr_bool(mut r)
	after_yield := pbr_bool(mut r)
	window_rows := pbr_bool(mut r)
	window_lo := pbr_i64(mut r)
	window_hi := pbr_i64(mut r)
	window_lo_unbounded := pbr_bool(mut r)
	window_hi_unbounded := pbr_bool(mut r)
	pos := pbr_pos(mut r)
	having := pbr_bool(mut r)
	pivot_in := pbr_optnode(mut r, depth)!.val
	join := pbr_bool(mut r)
	join_left := pbr_bool(mut r)
	join_on := pbr_bool(mut r)
	per_group := pbr_bool(mut r)
	return ProgramForClause{
		kind:                kind
		bind:                bind
		source:              source
		expr:                expr
		order_keys:          keys
		pattern:             pattern
		par_width:           par_width
		par_max:             par_max
		after_yield:         after_yield
		window_rows:         window_rows
		window_lo:           window_lo
		window_hi:           window_hi
		window_lo_unbounded: window_lo_unbounded
		window_hi_unbounded: window_hi_unbounded
		pos:                 pos
		having:              having
		pivot_in:            pivot_in
		join:                join
		join_left:           join_left
		join_on:             join_on
		per_group:           per_group
	}
}

fn pbr_literal(mut r PbDec, depth int) !ProgramLiteral {
	kind := unsafe { ProgramLiteralKind(pbr_enum(mut r, 18, 'a literal kind')) }
	bare_run := pbr_bool(mut r)
	prose_body := pbr_bool(mut r)
	one_tuple := pbr_bool(mut r)
	splice_slot := pbr_bool(mut r)
	str_val := pbr_str(mut r)
	src := pbr_str(mut r)
	int_val := pbr_i64(mut r)
	flt_val := pbr_f64(mut r)
	items := pbr_nodes(mut r, depth)!
	name := pbr_str(mut r)
	na := pbr_count(mut r, 'the literal attribute list')
	mut attrs := if na == 0 { unsafe { no_attrs } } else { []ProgramAttr{cap: na} }
	for _ in 0 .. na {
		f_name := pbr_str(mut r)
		f_value := pbr_node(mut r, depth)!
		f_data_type := pbr_str(mut r)
		attrs << ProgramAttr{
			name:      f_name
			value:     f_value
			data_type: f_data_type
		}
	}
	pos := pbr_pos(mut r)
	bool_val := pbr_bool(mut r)
	dur_val := pbr_str(mut r)
	slots := pbr_slots(mut r, depth)!
	mut x := &ProgramLiteralX(unsafe { nil })
	if pbr_bool(mut r) {
		keys := pbr_strs(mut r)
		key_kinds := pbr_strs(mut r)
		decl_kinds := pbr_strs(mut r)
		np := pbr_count(mut r, 'the def parameter list')
		mut params := []DefParam{cap: np}
		for _ in 0 .. np {
			params << pbr_param(mut r)!
		}
		name_expr := pbr_optnode(mut r, depth)!.val
		mut node := ?Node(none)
		if pbr_bool(mut r) {
			nb := pbr_bytes(mut r)!
			node = node_from_bin(nb)!
		}
		// built directly, not through program_literal_x: the image says the extension was present,
		// and the decoded literal carries it as parsed
		f_data_type := pbr_str(mut r)
		f_path := pbr_steps(mut r, depth)!
		x = &ProgramLiteralX{
			keys:       keys
			key_kinds:  key_kinds
			decl_kinds: decl_kinds
			def_params: params
			name_expr:  name_expr
			node:       node
			data_type:  f_data_type
			path:       f_path
		}
	}
	return program_literal(ProgramLiteralFields{
		kind:        kind
		bare_run:    bare_run
		prose_body:  prose_body
		one_tuple:   one_tuple
		splice_slot: splice_slot
		str_val:     str_val
		src:         src
		int_val:     int_val
		flt_val:     flt_val
		items:       items
		name:        name
		attrs:       attrs
		pos:         pos
		bool_val:    bool_val
		dur_val:     dur_val
		slots:       slots
		x:           x
	})
}

fn pbr_bytes(mut r PbDec) ![]u8 {
	n := pbr_count(mut r, 'a node image')
	if n > r.buf.len - r.pos {
		return error('program_bin: byte length ${n} exceeds remaining input')
	}
	bs := r.buf[r.pos..r.pos + n].clone()
	r.pos += n
	return bs
}

fn pbr_loc(mut r PbDec) DefLocOpt {
	if pbr_bool(mut r) {
		start := pbr_int(mut r)
		end := pbr_int(mut r)
		return DefLocOpt{
			val: DefLoc{
				start: start
				end:   end
			}
		}
	}
	return DefLocOpt{}
}

struct DefLocOpt {
	val ?DefLoc
}

struct TypeExprOpt {
	val ?TypeExpr
}

fn pbr_opttype(mut r PbDec, depth int) !TypeExprOpt {
	if pbr_bool(mut r) {
		return TypeExprOpt{
			val: pbr_type(mut r, depth)!
		}
	}
	return TypeExprOpt{}
}

fn pbr_type(mut r PbDec, depth int) !TypeExpr {
	if depth > program_bin_max_depth {
		return error('program_bin: type nesting past ${program_bin_max_depth}')
	}
	kind := unsafe { TypeKind(pbr_enum(mut r, 7, 'a type kind')) }
	name := pbr_optstr(mut r).val
	n := pbr_count(mut r, 'the type member list')
	r.pb_whole()!
	mut members := []TypeExpr{cap: n}
	for _ in 0 .. n {
		members << pbr_type(mut r, depth + 1)!
	}
	source := pbr_str(mut r)
	mut loc := ?TypeLoc(none)
	if pbr_bool(mut r) {
		f_start := pbr_int(mut r)
		f_end := pbr_int(mut r)
		loc = TypeLoc{
			start: f_start
			end:   f_end
		}
	}
	return TypeExpr{
		kind:    kind
		name:    name
		members: members
		source:  source
		loc:     loc
	}
}

fn pbr_param(mut r PbDec) !DefParam {
	f_name := pbr_str(mut r)
	f_type_expr_source := pbr_optstr(mut r).val
	f_type_expr := pbr_opttype(mut r, 0)!.val
	f_is_named := pbr_bool(mut r)
	f_is_rest := pbr_bool(mut r)
	f_default := pbr_optstr(mut r).val
	f_pattern := pbr_optstr(mut r).val
	f_loc := pbr_loc(mut r).val
	return DefParam{
		name:             f_name
		type_expr_source: f_type_expr_source
		type_expr:        f_type_expr
		is_named:         f_is_named
		is_rest:          f_is_rest
		default:          f_default
		pattern:          f_pattern
		loc:              f_loc
	}
}

fn pbr_def(mut r PbDec) !DefNode {
	name := pbr_str(mut r)
	np := pbr_count(mut r, 'the def parameter list')
	mut params := []DefParam{cap: np}
	for _ in 0 .. np {
		params << pbr_param(mut r)!
	}
	body := pbr_str(mut r)
	returns_type_source := pbr_optstr(mut r).val
	returns_type_expr := pbr_opttype(mut r, 0)!.val
	scope := pbr_optstr(mut r).val
	purity := unsafe { Purity(pbr_enum(mut r, 2, 'a purity')) }
	purity_explicit := pbr_bool(mut r)
	source := pbr_optstr(mut r).val
	loc := pbr_loc(mut r).val
	name_end := pbr_int(mut r)
	params_start := pbr_int(mut r)
	params_end := pbr_int(mut r)
	body_start := pbr_int(mut r)
	body_end := pbr_int(mut r)
	has_effects := pbr_bool(mut r)
	ne := pbr_count(mut r, 'the effect list')
	mut effects := []DefEffectItem{cap: ne}
	for _ in 0 .. ne {
		f_cap := pbr_str(mut r)
		f_scopes := pbr_strs(mut r)
		effects << DefEffectItem{
			cap:    f_cap
			scopes: f_scopes
		}
	}
	f_requires := pbr_strs(mut r)
	f_preconditions := pbr_strs(mut r)
	f_is_idempotent := pbr_bool(mut r)
	f_is_memo := pbr_bool(mut r)
	f_idem_window := pbr_str(mut r)
	f_compensates := pbr_str(mut r)
	f_has_requires_at := pbr_bool(mut r)
	f_requires_at_stream := pbr_str(mut r)
	f_requires_at_seq := pbr_i64(mut r)
	f_requires_at_hash := pbr_str(mut r)
	return DefNode{
		name:                name
		params:              params
		body:                body
		returns_type_source: returns_type_source
		returns_type_expr:   returns_type_expr
		scope:               scope
		purity:              purity
		purity_explicit:     purity_explicit
		source:              source
		loc:                 loc
		name_end:            name_end
		params_start:        params_start
		params_end:          params_end
		body_start:          body_start
		body_end:            body_end
		has_effects:         has_effects
		effects:             effects
		requires:            f_requires
		preconditions:       f_preconditions
		is_idempotent:       f_is_idempotent
		is_memo:             f_is_memo
		idem_window:         f_idem_window
		compensates:         f_compensates
		has_requires_at:     f_has_requires_at
		requires_at_stream:  f_requires_at_stream
		requires_at_seq:     f_requires_at_seq
		requires_at_hash:    f_requires_at_hash
	}
}
