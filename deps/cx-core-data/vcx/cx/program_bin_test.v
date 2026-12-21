module cx

import os
import time

// program_bin_test.v — cx-core-code#179 piece 2: a binary encode/decode of a parsed program
// (emit_program_bin / parse_program_bin, program_bin.v), so cx build's payload can carry a program
// already parsed and an executable that never parses program text at run time links no program
// parser or lexer.
//
// The round trip is checked twice for every program: the decoded Program re-encodes to the same
// bytes (every field the encoder writes, positions and pre-parsed defs included), and it formats to
// the same canonical source as parse_program's (program_node_to_source — an independent reading, so
// a field the encoder and decoder both drop is still caught where the source shows it).
//
// The corpus: the inline programs below, every *.cx under this repository, and every *.cx under
// cx-core-code when it sits beside this repository (the deps/ layout: deps/cx-core-data next to
// deps/cx-core-code), or under the directories named in CX_PROGRAM_CORPUS (':'-separated). A file
// parse_program refuses (a data file, an error fixture) is not a program and is skipped, counted.

const pb_inline = [
	'1',
	"'text'",
	'[?let [= \$x 1.10e0] \$x]',
	'[rec id=1 name="Customer 1" total=7.50 [note "Line one"] [tag a]]',
	'{a: 1, b: 2}',
	'[?for [in \$i [\$range 1 3]] [par] [yield \$i]]',
	'[?for [in \$i [\$range 1 3]] [yield \$i] [par]]',
	'[?def k () 42]\n[\$k]',
	'[?def add (\$a \$b) [\$+ \$a \$b]]\n[\$add 1 2]',
	'(1, 2, 3)',
	'[1, 2.5, true, "s"]',
]

// pb_check round-trips one parsed program; answers the encoded size
fn pb_check(p Program, label string) int {
	b := emit_program_bin(p)
	q := parse_program_bin(b) or { panic('${label}: parse_program_bin refused its own image: ${err}') }
	b2 := emit_program_bin(q)
	assert b2 == b, '${label}: the decoded program re-encodes to different bytes (${b.len} -> ${b2.len})'
	assert program_node_to_source(ProgramNode(q)) == program_node_to_source(ProgramNode(p)), '${label}: the decoded program formats differently'
	return b.len
}

fn pb_corpus_dirs() []string {
	mut dirs := []string{}
	here := os.dir(@FILE)
	dirs << os.real_path(os.join_path(here, '..', '..'))
	sibling := os.real_path(os.join_path(here, '..', '..', '..', 'cx-core-code'))
	if os.is_dir(sibling) {
		dirs << sibling
	}
	for d in os.getenv('CX_PROGRAM_CORPUS').split(':') {
		if d != '' && os.is_dir(d) {
			dirs << d
		}
	}
	return dirs
}

fn pb_corpus_files() []string {
	mut files := []string{}
	for d in pb_corpus_dirs() {
		for f in os.walk_ext(d, '.cx') {
			if !f.contains('/target/') && !f.contains('/.git/') {
				files << f
			}
		}
	}
	files.sort()
	return files
}

fn test_program_bin_round_trips_inline_programs() {
	for src in pb_inline {
		p := parse_program(src) or { panic('inline program refused: ${src}: ${err}') }
		pb_check(p, src)
		e := parse_program_eval(src) or { continue }
		pb_check(e, 'eval ${src}')
	}
}

fn test_program_bin_round_trips_the_corpus() {
	files := pb_corpus_files()
	mut programs := 0
	mut skipped := 0
	mut text_bytes := 0
	mut bin_bytes := 0
	mut parse_ns := i64(0)
	mut decode_ns := i64(0)
	for f in files {
		src := os.read_file(f) or { continue }
		p := parse_program(src) or {
			skipped++
			continue
		}
		programs++
		text_bytes += src.len
		bin_bytes += pb_check(p, f)
		// the time row: parse_program of the text against parse_program_bin of the image
		img := emit_program_bin(p)
		mut sw := time.new_stopwatch()
		_ := parse_program(src) or { panic(err) }
		parse_ns += sw.elapsed().nanoseconds()
		sw.restart()
		_ := parse_program_bin(img) or { panic(err) }
		decode_ns += sw.elapsed().nanoseconds()
		// the evaluating entry pre-parses [?def] bodies (PreDef): those ride the image too
		if e := parse_program_eval(src) {
			pb_check(e, 'eval ${f}')
		}
		if r := parse_program_run(src) {
			pb_check(r, 'run ${f}')
		}
	}
	ratio := if text_bytes > 0 { f64(bin_bytes) / f64(text_bytes) } else { 0.0 }
	println('program_bin corpus: ${programs} programs round-tripped (${skipped} files refused by parse_program, skipped); text ${text_bytes} bytes, image ${bin_bytes} bytes (${ratio:.2f}x the text); parse_program ${parse_ns / 1000000} ms, parse_program_bin ${decode_ns / 1000000} ms (one pass each, this build)')
	assert programs > 0
}

fn test_program_bin_refuses_malformed_bytes() {
	p := parse_program('[?def add (\$a \$b) [\$+ \$a \$b]]\n[\$add 1 [rec id=1 [x 2]]]')!
	good := emit_program_bin(p)
	// empty, short of the size header, a size past the bytes, every truncation, trailing bytes,
	// a wrong magic, an unknown version
	mut bad := [][]u8{}
	bad << []u8{}
	bad << [u8(1), 0]
	bad << [u8(0xff), 0xff, 0xff, 0x7f, 0]
	for cut in 4 .. good.len {
		mut t := good[..cut].clone()
		sz := u32(cut - 4)
		t[0] = u8(sz & 0xff)
		t[1] = u8((sz >> 8) & 0xff)
		t[2] = u8((sz >> 16) & 0xff)
		t[3] = u8(sz >> 24)
		bad << t
	}
	mut trailing := good.clone()
	trailing << u8(0)
	sz := u32(trailing.len - 4)
	trailing[0] = u8(sz & 0xff)
	trailing[1] = u8((sz >> 8) & 0xff)
	trailing[2] = u8((sz >> 16) & 0xff)
	trailing[3] = u8(sz >> 24)
	bad << trailing
	mut magic := good.clone()
	magic[4] = `X`
	bad << magic
	mut version := good.clone()
	version[8] = 0xee
	bad << version
	assert bad.len > good.len - 4
	for i, b in bad {
		if _ := parse_program_bin(b) {
			assert false, 'malformed image ${i} (${b.len} bytes) was accepted'
		}
	}
}

// program_bin.v must not reach the program parser or lexer: it shares module cx with them, so the
// check is on its source — no call into program_parser.v / program_lexer.v / the def parser. The
// decoder of an embedded data Node (node_from_bin) is the data codec, not the program parser.
fn test_program_bin_source_names_no_parser() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'program_bin.v'))!
	code := src.split_into_lines().filter(!it.trim_space().starts_with('//')).join('\n').replace('parse_program_bin', '')
	for banned in ['parse_program', 'ProgramParser', 'tokenize', 'Lexer', 'program_of_tokens',
		'parse_def', 'pre_parse_def', 'fmt_source', 'prog_canon', 'parse(', 'parse_type_expr'] {
		assert !code.contains(banned), 'program_bin.v names ${banned}'
	}
}

// The cx pivots fields (cx-core-code#248 ProgramForClause.having, #254 ProgramOrderKey.tuple) are
// carried by the image: the decoded clause's own field values, not only its canonical text.
fn pb_clauses(p Program) []ProgramForClause {
	match p.body {
		ProgramForComp { return p.body.clauses }
		else { panic('not a [?for]: ${program_node_to_source(p.body)}') }
	}
}

fn test_program_bin_carries_the_having_mark() {
	s := '[?for [in \$r \$rows] [group-by \$r.k] [having [> \$count 1]] [yield \$key]]'
	p := parse_program(s)!
	q := parse_program_bin(emit_program_bin(p))!
	assert program_node_to_source(q.body) == program_node_to_source(p.body)
	a := pb_clauses(p).map(it.having)
	b := pb_clauses(q).map(it.having)
	assert a.any(it), 'the parse marks no clause having'
	assert b == a, 'having marks ${b}, parsed ${a}'
}

fn test_program_bin_carries_the_tuple_order_by() {
	s := '[?for [in \$r \$rows] [order-by (\$r.total desc, \$r.name)] [yield \$r]]'
	p := parse_program(s)!
	q := parse_program_bin(emit_program_bin(p))!
	assert program_node_to_source(q.body) == program_node_to_source(p.body)
	mut a := []string{}
	mut b := []string{}
	for c in pb_clauses(p) {
		for k in c.order_keys {
			a << '${k.direction}/${k.tuple}'
		}
	}
	for c in pb_clauses(q) {
		for k in c.order_keys {
			b << '${k.direction}/${k.tuple}'
		}
	}
	assert a.len == 2 && a.all(it.ends_with('/true')), 'parsed keys ${a}'
	assert b == a, 'decoded keys ${b}, parsed ${a}'
}

// The image's version is 4 (the cx pivots stack's ProgramForClause fields pivot_in, join,
// join_left, join_on and per_group added in 3; ProgramForComp.projection, cx-core-code#262, in 4);
// an older image, written before them, is refused by name rather than read with the fields missing.
fn test_program_bin_refuses_an_older_image() {
	p := parse_program('[\$add 1 2]')!
	img := emit_program_bin(p)
	assert img[8] == 4, 'image version ${img[8]}'
	for old in [u8(1), 2, 3] {
		mut o := img.clone()
		o[8] = old
		mut msg := ''
		parse_program_bin(o) or { msg = err.msg() }
		assert msg.contains('version ${old}'), 'a version-${old} image: "${msg}"'
	}
}

// pb_round parses s, round-trips it through the image, and checks the canonical text is the same
fn pb_round(s string) !(Program, Program) {
	p := parse_program(s)!
	q := parse_program_bin(emit_program_bin(p))!
	assert program_node_to_source(q.body) == program_node_to_source(p.body), s
	return p, q
}

fn pb_pivot_ins(p Program) []string {
	return pb_clauses(p).map(fn (c ProgramForClause) string {
		if cols := c.pivot_in {
			return '${c.kind}:' + program_node_to_source(cols)
		}
		return '${c.kind}:-'
	})
}

// cx-core-code#250: [pivot-by KEY in LIST] keeps its column list (pivot_in) and the clause kind
// pivot_by; [pivot-by KEY] without one keeps none.
fn test_program_bin_carries_the_pivot_by_column_list() {
	p, q := pb_round('[?for [in \$r \$rows] [group-by \$r.k] [pivot-by \$r.m in ["a", "b"]] [yield \$key]]')!
	a := pb_pivot_ins(p)
	assert a.any(it.starts_with('pivot_by:') && it.contains("'a'")), 'parsed ${a}'
	assert pb_pivot_ins(q) == a, 'decoded ${pb_pivot_ins(q)}, parsed ${a}'
	p2, q2 := pb_round('[?for [in \$r \$rows] [group-by \$r.k] [pivot-by \$r.m] [yield \$key]]')!
	a2 := pb_pivot_ins(p2)
	assert 'pivot_by:-' in a2, 'parsed ${a2}'
	assert pb_pivot_ins(q2) == a2, 'decoded ${pb_pivot_ins(q2)}, parsed ${a2}'
}

fn pb_join_marks(p Program) []string {
	return pb_clauses(p).map('${it.kind}/${it.bind}/${it.join}/${it.join_left}/${it.join_on}')
}

// cx-core-code#251: [join SOURCE on COND as=NAME (left=true)?] is a generator marked join (and
// join_left) followed by a filter marked join_on; the marks survive the image, so the canonical
// text writes the pair back as one [join …].
fn test_program_bin_carries_the_join_marks() {
	for left in [false, true] {
		lt := if left { ' left=true' } else { '' }
		p, q := pb_round('[?for [in \$l \$lines] [join \$orders on [= \$l.ok \$o.ok] as=o${lt}] [yield \$o]]')!
		a := pb_join_marks(p)
		assert 'generator/o/true/${left}/false' in a, 'parsed ${a}'
		assert a.any(it.starts_with('filter/') && it.ends_with('/true')), 'parsed ${a}'
		assert pb_join_marks(q) == a, 'decoded ${pb_join_marks(q)}, parsed ${a}'
	}
}

// cx-core-code#252: [limit N per-group=true] keeps its per_group mark.
fn test_program_bin_carries_the_per_group_limit() {
	p, q := pb_round('[?for [in \$r \$rows] [group-by \$r.k] [order-by \$r.v desc] [limit 2 per-group=true] [yield \$r]]')!
	a := pb_clauses(p).map('${it.kind}/${it.per_group}')
	assert 'limit/true' in a, 'parsed ${a}'
	assert pb_clauses(q).map('${it.kind}/${it.per_group}') == a
}

// cx-core-code#262: a [?for]'s [select …] / [rename …] steps (ProgramForComp.projection) are carried
// in written order, each its kind, its names and its position.
fn pb_projection(p Program) []string {
	match p.body {
		ProgramForComp { return p.body.projection.map('${it.rename}:${it.names.join(',')}@${it.pos.line}:${it.pos.col}') }
		else { panic('not a [?for]: ${program_node_to_source(p.body)}') }
	}
}

fn test_program_bin_carries_the_projection() {
	p, q := pb_round('[?for [in \$r \$rows] [select a b c] [rename a x b y] [select y x] [yield \$r]]')!
	a := pb_projection(p)
	assert a.len == 3 && a[1].starts_with('true:a,x,b,y@'), 'parsed ${a}'
	assert pb_projection(q) == a, 'decoded ${pb_projection(q)}, parsed ${a}'
}

// The enum guard: every enum the reader bounds with pbr_enum(mut r, N, …) has exactly N members —
// so a member an enum gains (as ProgramForClauseKind gained pivot_by) is not refused on read.
fn pb_members[T]() int {
	mut n := 0
	$for _ in T.values {
		n++
	}
	return n
}

fn test_program_bin_bounds_every_enum_by_its_member_count() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'program_bin.v'))!
	members := {
		'ProgramPatternHeadKind':   pb_members[ProgramPatternHeadKind]()
		'ProgramPatternAttrKind':   pb_members[ProgramPatternAttrKind]()
		'ProgramForCompYieldForm':  pb_members[ProgramForCompYieldForm]()
		'ProgramForCompOuterForm':  pb_members[ProgramForCompOuterForm]()
		'ProgramPathLeading':       pb_members[ProgramPathLeading]()
		'ProgramPathAxis':          pb_members[ProgramPathAxis]()
		'ProgramPathNsKind':        pb_members[ProgramPathNsKind]()
		'ProgramPathKindTest':      pb_members[ProgramPathKindTest]()
		'PathStepKind':             pb_members[PathStepKind]()
		'ProgramPathPredicateKind': pb_members[ProgramPathPredicateKind]()
		'ProgramSlotKind':          pb_members[ProgramSlotKind]()
		'SliceAxisKind':            pb_members[SliceAxisKind]()
		'ProgramForClauseKind':     pb_members[ProgramForClauseKind]()
		'ProgramLiteralKind':       pb_members[ProgramLiteralKind]()
		'TypeKind':                 pb_members[TypeKind]()
		'Purity':                   pb_members[Purity]()
	}
	mut wrong := []string{}
	mut seen := 0
	parts := src.split('(pbr_enum(mut r, ')
	for i in 1 .. parts.len {
		before := parts[i - 1]
		mut j := before.len
		for j > 0 && pb_ident_char(before[j - 1]) {
			j--
		}
		name := before[j..]
		n := parts[i].all_before(',').int()
		seen++
		want := members[name] or {
			wrong << '${name} (not in this guard\'s list)'
			continue
		}
		if n != want {
			wrong << '${name}: reads ${n}, has ${want}'
		}
	}
	assert seen >= members.len, 'found ${seen} pbr_enum reads'
	assert wrong.len == 0, 'program_bin.v bounds enums wrongly: ${wrong}'
}

// The field guard: every field of every struct the image carries is read (`.NAME`) and written
// (`NAME:`, a struct literal's key) in program_bin.v outside comments, as a whole identifier — so a
// field the program tree gains (as having and tuple did) fails here until the codec carries it,
// whatever the corpus holds. The list of structs is the image's; a struct added to the program tree
// is added here with its codec.
fn pb_fields[T]() []string {
	mut out := []string{}
	$for f in T.fields {
		out << f.name
	}
	return out
}

fn pb_ident_char(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `_`
}

// whole-identifier occurrence of `.NAME` (read) or `NAME:` (written)
fn pb_names(code string, name string, read bool) bool {
	needle := if read { '.${name}' } else { '${name}:' }
	mut from := 0
	for {
		i := code.index_after(needle, from) or { return false }
		from = i + 1
		if read {
			end := i + needle.len
			if end < code.len && pb_ident_char(code[end]) {
				continue
			}
		} else if i > 0 && (pb_ident_char(code[i - 1]) || code[i - 1] == `.`) {
			continue
		}
		return true
	}
	return false
}

fn test_program_bin_names_every_field_of_the_program_tree() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'program_bin.v'))!
	code := src.split_into_lines().map(it.all_before('//')).join('\n')
	shapes := {
		'Program':              pb_fields[Program]()
		'ProgramBinding':       pb_fields[ProgramBindingFields]()
		'ProgramPathStep':      pb_fields[ProgramPathStep]()
		'ProgramCall':          pb_fields[ProgramCallFields]()
		'ProgramPatternHead':   pb_fields[ProgramPatternHead]()
		'ProgramPatternAttr':   pb_fields[ProgramPatternAttr]()
		'ProgramPattern':       pb_fields[ProgramPattern]()
		'ProgramWildcard':      pb_fields[ProgramWildcard]()
		'ProgramSlot':          pb_fields[ProgramSlot]()
		'ProgramAttr':          pb_fields[ProgramAttr]()
		'ProgramDirective':     pb_fields[ProgramDirectiveFields]()
		'PreDef':               pb_fields[PreDef]()
		'ProgramForClause':     pb_fields[ProgramForClause]()
		'ProgramOrderKey':      pb_fields[ProgramOrderKey]()
		'ProgramForComp':       pb_fields[ProgramForComp]()
		'ProgramProjectStep':   pb_fields[ProgramProjectStep]()
		'ProgramPathExpr':      pb_fields[ProgramPathExpr]()
		'ProgramPathExprStep':  pb_fields[ProgramPathExprStep]()
		'ProgramPathPredicate': pb_fields[ProgramPathPredicate]()
		'ProgramLiteral':       pb_fields[ProgramLiteralFields]()
		'ProgramLiteralX':      pb_fields[ProgramLiteralX]()
		'ProgramSliceAccess':   pb_fields[ProgramSliceAccess]()
		'SliceAxis':            pb_fields[SliceAxis]()
		'ProgramSliceLiteral':  pb_fields[ProgramSliceLiteral]()
		'Position':             pb_fields[Position]()
		'ProgramComment':       pb_fields[ProgramComment]()
		'DefNode':              pb_fields[DefNode]()
		'DefParam':             pb_fields[DefParam]()
		'DefLoc':               pb_fields[DefLoc]()
		'TypeExpr':             pb_fields[TypeExpr]()
	}
	mut missing := []string{}
	for name, fields in shapes {
		for f in fields {
			if !pb_names(code, f, true) || !pb_names(code, f, false) {
				missing << '${name}.${f}'
			}
		}
	}
	assert missing.len == 0, 'program_bin.v does not read and write: ${missing}'
}

// a position reads the same in one pass (pbr_pos_fast) and field by field, over the edges of an
// int; what the one pass does not take (a short rest, a bad bool, an integer past an int) it
// leaves unread, and pbr_pos names it
fn test_a_position_reads_the_same_in_one_pass() {
	vals := [0, 1, -1, 63, 64, -64, -65, 8191, 8192, 1 << 20, max_i32, min_i32]
	pad := []u8{len: 32}
	for a in vals {
		for b in vals {
			for f in [false, true] {
				want := Position{
					offset:  a
					line:    b
					col:     a
					foreign: f
					file:    b
				}
				mut e := PbEnc{}
				pb_pos(mut e, want)
				mut whole := e.buf.clone()
				whole << pad
				mut r := PbDec{
					buf: whole
				}
				mut got := Position{}
				assert pbr_pos_fast(mut r, mut got), '${want}'
				assert got == want && r.pos == e.buf.len, '${want}: ${got} at ${r.pos}'
				// with nothing after it the one pass may not run: the same answer
				mut end := PbDec{
					buf: e.buf
				}
				slow := pbr_pos(mut end)
				assert slow == want && end.pos == e.buf.len && end.bad == '', '${want}: ${slow} at ${end.pos}'
				// every cut of it is refused
				for cut in 0 .. e.buf.len {
					mut c := PbDec{
						buf: e.buf[..cut].clone()
					}
					pbr_pos(mut c)
					assert c.bad != '', '${want} cut at ${cut} was accepted'
				}
			}
		}
	}
	mut bad_bool := [u8(2), 2, 2, 7, 0]
	bad_bool << pad
	mut past_int := [u8(0xff), 0xff, 0xff, 0xff, 0x7f, 2, 2, 0, 0]
	past_int << pad
	for b in [bad_bool, past_int] {
		mut r := PbDec{
			buf: b
		}
		mut got := Position{}
		assert !pbr_pos_fast(mut r, mut got) && r.pos == 0
		pbr_pos(mut r)
		assert r.bad != '', 'a damaged position was accepted: ${b#[..9]}'
	}
}

// https://github.com/cx-home/cx-platform-connector/issues/61 slice S2: a kept def (its head's
// DefNode and its body in one image) reads back in place — the same def and body, every string a
// view into the image, closed by its 0 byte — and a damaged image is refused
fn test_kept_def_image_reads_back_in_place() {
	texts := [
		'[?def sum3 scope=private pure [returns string] (\$a::int \$b \$c)\n  [?let [= \$t [+ \$a 2]] [?str "{\$t}-{\$b}"]]]',
		'[?def run scope=public impure [effects [io:write]] (\$x \$y=3 *\$z) [?match \$x [case [err @code=\$e] [failed code=[\$string \$e]]] [case \$a [ok \$a/@k]]]]',
	]
	for t in texts {
		whole := parse_def(t) or { panic(err) }
		head := parse_def(t[..whole.body_start] + '0]') or { panic(err) }
		hd := DefNode{
			...head
			body:     ''
			source:   none
			body_end: 0
		}
		prog := parse_program(whole.body) or { panic(err) }
		img := emit_def_kept_bin(hd, prog)
		k := def_kept_from_bin(img) or { panic(err) }
		assert '${k.def}' == '${hd}', t
		assert emit_program_bin(k.prog) == emit_program_bin(prog), t
		assert emit_def_kept_bin(k.def, k.prog) == img, t
		h := def_kept_head_from_bin(img) or { panic(err) }
		assert '${h}' == '${hd}', 'the head alone reads the same def: ${t}'
		lo := u64(img.data)
		hi := lo + u64(img.len)
		assert u64(k.def.name.str) >= lo && u64(k.def.name.str) < hi, 'the name is a view into the image'
		assert unsafe { k.def.name.str[k.def.name.len] } == 0, 'a kept string is closed by its 0 byte'
		mut cut := img.clone()
		cut[cut.len - 1] ^= 0xFF
		if _ := def_kept_from_bin(cut[..cut.len - 1]) {
			assert false, 'a cut image is refused'
		}
		if _ := parse_program_bin(img) {
			assert false, 'a kept def image is not a program image'
		}
	}
}
