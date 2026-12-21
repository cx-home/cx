module code

import cx
import sync.stdatomic

// program_payload_test.v — cx-home/cx-core-code#179 parser cut, piece 3: a
// `cx build` executable carries its program already parsed (cx-core-data's
// program image, piece 2), and runs it without parsing program text. The
// build answers the image (payload_program_image): the program as
// parse_program_eval reads it, each top-level `[?def]` with its DefNode, and
// the body of every def whose compile waits for its first call moved out to an
// image of its own. The executable decodes the program at start-up
// (set_payload_program); a def's body is decoded at the def's first call
// (LazyDef.force_body), as lever 6 parses it there today. Every answer —
// result, refusal, position — is the one the source run gives.

fn pp_parses() u64 {
	return stdatomic.load_u64(&g_program_parse_calls)
}

// pp_run answers the run of `src`, once from its text and once from its
// image, with the program parses the image run made.
fn pp_run(src string) (string, string, u64) {
	payload_program_clear()
	want := eval_code('', src, 'text') or { 'ERR ${err.msg()}' }
	img := payload_program_image(src)
	assert img.len > 0, 'cx build answered no program image for ${src}'
	set_payload_program(src, img) or { panic('the image of ${src} does not decode: ${err.msg()}') }
	before := pp_parses()
	got := eval_code('', src, 'text') or { 'ERR ${err.msg()}' }
	parses := pp_parses() - before
	payload_program_clear()
	return want, got, parses
}

const pp_defs = '[?def sq (\$x) [* \$x \$x]]\n[?def add3 (\$a \$b \$c) [+ \$a [+ \$b \$c]]]\n[?def unused (\$n) [?let [= \$y [* \$n 3]] [+ \$y 1]]]\n[\$add3 [\$sq 2] [\$sq 3] 1]\n[\$sq 12]\n'

fn test_a_built_program_runs_from_its_image_with_no_program_parse() {
	want, got, parses := pp_run(pp_defs)
	assert got == want
	assert parses == 0, 'the image run parsed program text ${parses} time(s)'
}

fn test_a_def_body_from_its_image_keeps_its_place() {
	// the err raised in the body names the body's own form, at its place in the
	// program the writer wrote (RULED: 1545-a), as the source run does
	src := '[?def ok (\$n) [+ \$n 1]]\n\n[?def g (\$n)\n  [/ \$n 0]]\n[\$ok 1]\n[\$g 4]\n'
	want, got, parses := pp_run(src)
	assert got == want
	assert parses == 0, 'the image run parsed program text ${parses} time(s)'
}

fn test_an_impure_def_and_a_recursive_def_run_from_the_image() {
	src := '[?def fact (\$n) [?if [< \$n 2] 1 [* \$n [\$fact [- \$n 1]]]]]\n[?def shout impure (\$s) [\$upper \$s]]\n[\$fact 10]\n[\$shout "hi"]\n'
	want, got, parses := pp_run(src)
	assert got == want
	assert parses == 0, 'the image run parsed program text ${parses} time(s)'
}

fn test_a_program_the_image_does_not_hold_is_parsed_as_before() {
	payload_program_clear()
	img := payload_program_image(pp_defs)
	assert img.len > 0
	set_payload_program(pp_defs, img) or { panic(err) }
	before := pp_parses()
	other := '[?def tw (\$n) [* 2 \$n]]\n[\$tw 21]\n'
	got := eval_code('', other, 'text') or { 'ERR ${err.msg()}' }
	payload_program_clear()
	assert got.contains('42')
	assert pp_parses() > before, 'a program that is not the payload was not parsed'
}

fn test_a_damaged_image_is_refused() {
	payload_program_clear()
	mut img := payload_program_image(pp_defs)
	assert img.len > 8
	img[img.len / 2] ^= 0xff
	img.delete_last()
	if _ := set_payload_program(pp_defs, img) {
		payload_program_clear()
		assert false, 'a damaged image was taken'
	}
	payload_program_clear()
}

fn test_the_image_travels_in_a_modules_section_byte_for_byte() {
	img := payload_program_image(pp_defs)
	assert img.len > 0
	// cx build carries the image as a string under payload_image_key; no
	// module key holds a NUL
	assert payload_image_key.contains('\x00')
	s := img.bytestr()
	assert s.len == img.len
	assert s.bytes() == img
}

// the cx pivots fields (cx-core-code#248 [having], #254 a tuple [order-by]) ride
// the image: the clause a run reads from it is the clause the parse built, in
// a moved def body and at top level (box-1's #179 review of piece 2)
const pp_pivots = '[?def big (\$xs) [?for [in \$r \$xs] [group-by [% \$r 3]] [having [> \$count 1]] [yield \$key]]]\n[?def srt (\$xs) [?for [in \$r \$xs] [order-by ([% \$r 3] desc, \$r)] [yield \$r]]]\n[\$big [\$range 1 7]]\n[\$srt [\$range 1 7]]\n[?for [in \$r [\$range 1 5]] [order-by ([% \$r 2] desc, \$r)] [yield \$r]]\n'

fn pp_clause_marks(n cx.ProgramNode) []string {
	mut out := []string{}
	if n is cx.ProgramForComp {
		for c in n.clauses {
			out << 'having=${c.having}'
			for k in c.order_keys {
				out << '${k.direction}/tuple=${k.tuple}'
			}
		}
	}
	return out
}

// pp_marks answers the pivots marks of the program's top-level [?for]s and its
// defs' bodies, each body read from the image when the image moved it
fn pp_marks(p cx.Program, from_image bool) []string {
	mut out := []string{}
	items := if p.body is cx.ProgramLiteral && p.body.kind == .block {
		(p.body as cx.ProgramLiteral).items()
	} else {
		[p.body]
	}
	for it in items {
		if it is cx.ProgramDirective && it.name == 'def' && !isnil(it.pre()) {
			mut body := it.pre().body
			if from_image {
				img := payload_def_body_image(it) or { panic(err) }
				if img.len > 0 {
					body = cx.parse_program_bin(img) or { panic(err) }
				}
			}
			out << '${it.pre().def.name}: ${pp_clause_marks(body.body)}'
		} else {
			out << 'top: ${pp_clause_marks(it)}'
		}
	}
	return out
}

fn test_the_pivots_clause_marks_ride_the_image() {
	want, got, parses := pp_run(pp_pivots)
	assert got == want
	assert parses == 0, 'the image run parsed program text ${parses} time(s)'
	parsed := cx.parse_program_eval(pp_pivots) or { panic(err) }
	a := pp_marks(parsed, false)
	assert a.join(' ').contains('having=true'), 'the parse marks no clause having: ${a}'
	assert a.join(' ').contains('tuple=true'), 'the parse marks no tuple order-by: ${a}'
	set_payload_program(pp_pivots, payload_program_image(pp_pivots)) or { panic(err) }
	b := pp_marks(g_payload_program.prog, true)
	payload_program_clear()
	assert b == a, 'the image run reads ${b}; the parse built ${a}'
}

// pp_run_either answers the run of `src` from its text and the run of the
// built program: from its image when the build answered one, else from its text
fn pp_run_either(src string) (string, string, int) {
	payload_program_clear()
	want := eval_code('', src, 'text') or { 'ERR ${err.msg()}' }
	img := payload_program_image(src)
	if img.len > 0 {
		set_payload_program(src, img) or { panic('the image of ${src} does not decode: ${err.msg()}') }
	}
	got := eval_code('', src, 'text') or { 'ERR ${err.msg()}' }
	payload_program_clear()
	return want, got, img.len
}

fn test_a_program_the_image_cannot_carry_whole_runs_from_its_text() {
	// a DTD node in a node literal ([!ENTITY], [!ELEMENT], ...): cx-core-data's
	// program image writes it as a skip and reads it back as an empty text node
	// (box-1's #179 cover test). The built program must answer what its text
	// answers, at top level and in a def body moved to its own image.
	for src in ["[r [!ENTITY greeting 'Hello World'] [p hi]]\n",
		"[?def d () [r [!ENTITY greeting 'Hello World'] [!ELEMENT p (#PCDATA)] [p hi]]]\n[?def sq (\$x) [* \$x \$x]]\n[\$d]\n[\$sq 3]\n"] {
		want, got, _ := pp_run_either(src)
		assert want.contains('ENTITY'), 'the text run lost the DTD node: ${want}'
		assert got == want
	}
	// a program the image carries whole still gets one
	_, _, n := pp_run_either(pp_defs)
	assert n > 0
}
