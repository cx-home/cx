@[has_globals]
module code

import cx

// program_payload.v — a `cx build` executable's program, carried already
// parsed (cx-home/cx-core-code#179 parser cut, piece 3).
//
// The build answers the program image (payload_program_image): the program as
// parse_program_eval reads it — each top-level `[?def]` with its DefNode and
// body on ProgramDirective.pre (lever 2) — in cx-core-data's program image
// (emit_program_bin, piece 2), with the body of every def whose compile waits
// for its first call (def_compile_lazy_ok) moved out to an image of its own.
// The executable decodes the program once at start-up (set_payload_program),
// and the funnel answers it for a run of the payload's source
// (program_parse.v), so the program is not tokenized or parsed. A moved body
// is decoded at the def's first call (LazyDef.force_body), where lever 6
// parses it from the def's text today, so a def the program never calls is
// never built. A def whose body is not moved — one compiled where it loads, or
// one whose body has a shape fault (its refusal is raised where it loads, as
// in the source run) — keeps its body in the program image.
//
// The image: magic 'CXPP', a version byte, the program image's length (u32 LE)
// and the program image, the count of moved bodies (u32 LE), then each body as
// its directive's offset in the source (u32 LE), its image's length (u32 LE)
// and its image. A moved def's PreDef keeps its DefNode; its body is the
// marker program (position offset -1, payload_body_moved).

const payload_image_magic = 'CXPP'
const payload_image_version = u8(1)

// payload_image_key is the key the image travels under in a built executable's
// modules section (cmd/build_verb.v): no module key — a path or
// `bundled:<name>` — holds a NUL.
pub const payload_image_key = '\x00program-image'

// PayloadProgram is the decoded program of a built executable: its source, the
// program, and each moved def body's image by its directive's offset.
@[heap]
struct PayloadProgram {
	src    string
	prog   cx.Program
	bodies map[int][]u8
}

// g_payload_program is set once, at start-up, before the program runs; nil in
// every process that is not a built executable with an image.
__global g_payload_program = &PayloadProgram(unsafe { nil })

struct PayloadBody {
	at    int
	image []u8
}

// payload_body_moved is the body a moved def's PreDef carries in the image.
fn payload_body_moved() cx.Program {
	return cx.Program{
		body: cx.program_literal(cx.ProgramLiteralFields{
			kind: .string_lit
		})
		pos:  cx.Position{
			offset: -1
		}
	}
}

// payload_program_image answers the program image `cx build` carries for
// `src`; empty when the program does not parse (the executable then parses its
// text, and raises the source run's refusal).
pub fn payload_program_image(src string) []u8 {
	prog := code_parse_program_eval(src) or { return []u8{} }
	mut bodies := []PayloadBody{}
	body := if prog.body is cx.ProgramLiteral && prog.body.kind == .block {
		lit := prog.body as cx.ProgramLiteral
		mut items := []cx.ProgramNode{cap: lit.items().len}
		for it in lit.items() {
			items << payload_move_body(it, mut bodies)
		}
		cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
			...lit.fields()
			items: items
		}))
	} else {
		payload_move_body(prog.body, mut bodies)
	}
	pimg := cx.emit_program_bin(cx.Program{
		...prog
		body: body
	})
	if !payload_image_whole(pimg) || bodies.any(!payload_image_whole(it.image)) {
		return []u8{}
	}
	mut out := []u8{cap: pimg.len + 16 + bodies.len * 64}
	out << payload_image_magic.bytes()
	out << payload_image_version
	payload_u32(mut out, u32(pimg.len))
	out << pimg
	payload_u32(mut out, u32(bodies.len))
	for b in bodies {
		payload_u32(mut out, u32(b.at))
		payload_u32(mut out, u32(b.image.len))
		out << b.image
	}
	return out
}

// payload_image_whole answers whether `img` reads back as the program it was
// written from: decoded and written again, the same bytes. A program the image
// cannot carry whole — a DTD node in a node literal reads back as an empty text
// node (cx-core-code#179) — gets no image, and the executable parses its text.
fn payload_image_whole(img []u8) bool {
	p := cx.parse_program_bin(img) or { return false }
	return cx.emit_program_bin(p) == img
}

// payload_move_body moves a top-level def's body out to its own image when its
// compile waits for its first call and its body has no shape fault.
fn payload_move_body(n cx.ProgramNode, mut bodies []PayloadBody) cx.ProgramNode {
	if n is cx.ProgramDirective {
		if n.name == 'def' && !isnil(n.pre()) && n.pos().offset >= 0 && def_compile_lazy_ok(n.pre().def) {
			if _ := cx.program_shape_fault(n.pre().body.body) {
				return n
			}
			bodies << PayloadBody{
				at:    n.pos().offset
				image: cx.emit_program_bin(n.pre().body)
			}
			return cx.ProgramNode(cx.program_directive(cx.ProgramDirectiveFields{
				...n.fields()
				pre: &cx.PreDef{
					def:  n.pre().def
					body: payload_body_moved()
				}
			}))
		}
	}
	return n
}

fn payload_u32(mut out []u8, v u32) {
	out << u8(v & 0xff)
	out << u8((v >> 8) & 0xff)
	out << u8((v >> 16) & 0xff)
	out << u8(v >> 24)
}

fn payload_read_u32(b []u8, at int) !u32 {
	if at < 0 || at + 4 > b.len {
		return error('program image: truncated at ${at}')
	}
	return u32(b[at]) | (u32(b[at + 1]) << 8) | (u32(b[at + 2]) << 16) | (u32(b[at + 3]) << 24)
}

// set_payload_program takes the image a built executable carries for its
// program `src`: the program is decoded now, each moved body at its def's
// first call. A damaged image is refused (the executable then parses its
// text).
pub fn set_payload_program(src string, image []u8) ! {
	if image.len < 9 || image[..4].bytestr() != payload_image_magic {
		return error('program image: not a program image (magic)')
	}
	if image[4] != payload_image_version {
		return error('program image: unsupported version ${image[4]}')
	}
	plen := int(payload_read_u32(image, 5)!)
	mut at := 9
	if plen < 0 || at + plen > image.len {
		return error('program image: the program runs past the image')
	}
	prog := cx.parse_program_bin(image[at..at + plen])!
	at += plen
	n := int(payload_read_u32(image, at)!)
	at += 4
	mut bodies := map[int][]u8{}
	for _ in 0 .. n {
		off := int(payload_read_u32(image, at)!)
		blen := int(payload_read_u32(image, at + 4)!)
		at += 8
		if blen < 4 || at + blen > image.len {
			return error('program image: a def body runs past the image')
		}
		body := image[at..at + blen]
		// a body is decoded at its def's first call; its frame is checked here
		if int(payload_read_u32(body, 0)!) != blen - 4 {
			return error('program image: a def body frame disagrees with its length')
		}
		bodies[off] = body
		at += blen
	}
	if at != image.len {
		return error('program image: ${image.len - at} byte(s) after the last def body')
	}
	g_payload_program = &PayloadProgram{
		src:    src
		prog:   prog
		bodies: bodies
	}
	if lazy_trace {
		eprintln('cx-lazy: program image (${n} def bodies)')
	}
}

// payload_program_clear drops the payload program (tests).
pub fn payload_program_clear() {
	g_payload_program = unsafe { nil }
}

// payload_program_for answers the decoded program when `source` is the
// payload's program text.
@[inline]
fn payload_program_for(source string) ?cx.Program {
	pp := g_payload_program
	if isnil(pp) || source.len != pp.src.len || source != pp.src {
		return none
	}
	return pp.prog
}

// payload_def_body_image answers a moved def's body image; empty for a def
// whose body is on its PreDef (or that has none). `d.pre` is not nil.
fn payload_def_body_image(d cx.ProgramDirective) ![]u8 {
	if d.pre().body.pos.offset != -1 {
		return []u8{}
	}
	pp := g_payload_program
	if !isnil(pp) {
		if b := pp.bodies[d.pos().offset] {
			return b
		}
	}
	return error('program image: the def body image is missing')
}

// def_body_program answers a program `[?def]`'s body: a built executable's
// moved body decoded from its image — or, when its compile waits for its first
// call (`lazy`), the image itself for the def to keep (the second value) — a
// lever-2 pre-parse's body, or the body parsed from the def's text at its
// place. One refusal site in eval_def covers every failure.
fn def_body_program(d cx.ProgramDirective, def cx.DefNode, body_base cx.Position, lazy bool) !(cx.Program, []u8) {
	if !isnil(d.pre()) {
		img := payload_def_body_image(d)!
		if img.len == 0 {
			return d.pre().body, []u8{}
		}
		if lazy {
			return d.pre().body, img
		}
		return cx.parse_program_bin(img)!, []u8{}
	}
	return code_parse_program_at(def.body, body_base)!, []u8{}
}
