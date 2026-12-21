module main

import os
import testenv

// walker_write_join_own_test.v — https://github.com/cx-home/cx-private/issues/2052
// (reverse-complement's peak, 1.205 of Go's on box-p at core 9df5c78b2): the streaming port's
// chunk recursion runs on the walker, and on its way back each level wrote its 1 MiB chunk as
// `[$io:write-string OUT [$str:join [$str:chunks <the complement> 60] "\n"]]` — two new texts
// of a MiB a level (the complement, the joined lines), each read once and dead after the write,
// while one held chunk was let go: ~55 MB of them lay over the 127 MB held before a collection
// ran. A write of joined chunks written in place now owns the texts it reads — the translate
// over reverse over replace (or a slice of it) and the joined text — and keeps their blocks
// after the write (fused_write_join.v); the next level's texts are made in them.
//
// The guards: (1) every such write of the recursion keeps its blocks and every level after the
// first makes both of its texts in kept ones (the walker's line under CX_WRITE_JOIN_TRACE); a
// write of bound texts keeps none (a binding may be read again: its texts are the
// collector's); (2) the
// file written is byte for byte the bound form's, in both tiers, with the fused write on and
// off, over operands the fused texts take and ones they leave to the call's own path.

const line60 = 'ACGTTGCAACGGTTAACCGGTTAAACCCGGGTTTAAACCCGGGTTTACGTACGTACGTAC'

const libs = '[?lib "cx-stdlib/strings" as=str] [?lib "cx-stdlib/io" as=io] '

// the write as the port writes it (fz: bound by a let; ft: in tail position) and with every
// text bound first (bz)
const defs = '[?def fz impure (\$out \$s \$f \$t \$a \$b \$k \$sep) [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:slice [\$str:translate [\$str:reverse [\$str:replace \$s "\\n" ""]] \$f \$t] \$a \$b] \$k] \$sep]]] [\$io:write-string \$out "|"]]] ' +
	'[?def ft impure (\$out \$s \$f \$t \$a \$b \$k \$sep) [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:slice [\$str:translate [\$str:reverse [\$str:replace \$s "\\n" ""]] \$f \$t] \$a \$b] \$k] \$sep]]] ' +
	'[?def f2 impure (\$out \$s \$f \$t \$k \$sep) [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:translate [\$str:reverse [\$str:replace \$s "\\n" ""]] \$f \$t] \$k] \$sep]]] [\$io:write-string \$out "|"]]] ' +
	'[?def f1 impure (\$out \$s \$k \$sep) [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks \$s \$k] \$sep]]] [\$io:write-string \$out "|"]]] ' +
	'[?def bz impure (\$out \$s \$f \$t \$a \$b \$k \$sep) [?let [= \$c [\$str:translate [\$str:reverse [\$str:replace \$s "\\n" ""]] \$f \$t]] [= \$sl [\$str:slice \$c \$a \$b]] [= \$ch [\$str:chunks \$sl \$k]] [= \$j [\$str:join \$ch \$sep]] [= \$w [\$io:write-string \$out \$j]] [\$io:write-string \$out "|"]]] ' +
	'[?def b2 impure (\$out \$s \$f \$t \$k \$sep) [?let [= \$c [\$str:translate [\$str:reverse [\$str:replace \$s "\\n" ""]] \$f \$t]] [= \$ch [\$str:chunks \$c \$k]] [= \$j [\$str:join \$ch \$sep]] [= \$w [\$io:write-string \$out \$j]] [\$io:write-string \$out "|"]]] ' +
	'[?def b1 impure (\$out \$s \$k \$sep) [?let [= \$ch [\$str:chunks \$s \$k]] [= \$j [\$str:join \$ch \$sep]] [= \$w [\$io:write-string \$out \$j]] [\$io:write-string \$out "|"]]] ' +
	'[?def deep impure (\$out \$n \$k \$lim \$fused) [?let [= \$mine [\$str-repeat "${line60}\\n" \$n]] [= \$len [- [\$str:length \$mine] [\$str:count \$mine "\\n"]]] [= \$r [?if [< \$k \$lim] [then [\$deep \$out \$n [+ \$k 1] \$lim \$fused]] [else 0]]] [= \$w [?if \$fused [then [\$fz \$out \$mine "ACGT" "TGCA" [+ \$k 1] \$len 60 "\\n"]] [else [\$bz \$out \$mine "ACGT" "TGCA" [+ \$k 1] \$len 60 "\\n"]]]] [+ \$r \$len]]] '

struct Run {
	rc     int
	out    string
	gave   int
	again  int
	cycles int
	bytes  string
}

// run_cx runs BODY (an expression over $out, the file's open handle) after the defs and answers
// its exit code, its answer, the writes that gave their blocks back, the collections made and
// the file written.
fn run_cx(body string, arm string, own string, tag string) Run {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'walker_write_join_${os.getpid()}')
	os.mkdir_all(dir) or {}
	outf := os.join_path(dir, '${tag}.out')
	errf := os.join_path(dir, '${tag}.err')
	defer {
		os.rm(outf) or {}
		os.rm(errf) or {}
	}
	prog := libs + defs + '[?let [= \$out [\$io:open "${outf}" "w"]] [= \$v ${body}] [= \$c [\$io:close \$out]] \$v]'
	res := os.execute('CX_NATIVE=${arm} CX_WRITE_JOIN_OWN=${own} CX_WRITE_JOIN_TRACE=1 VGC_CM=0 VGC_GCTRACE=1 ${os.quoted_path(cx)} --allow-read --allow-write -e ${os.quoted_path(prog)} 2> ${os.quoted_path(errf)}')
	trace := os.read_file(errf) or { '' }
	mut gave := 0
	mut again := 0
	mut cycles := 0
	for l in trace.split_into_lines() {
		if l.starts_with('cx-write-join: kept') {
			gave++
			again += l.all_after(' again ').int()
		} else if l.starts_with('[gc ') {
			cycles++
		}
	}
	return Run{
		rc:     res.exit_code
		out:    res.output.trim_space()
		gave:   gave
		again:  again
		cycles: cycles
		bytes:  os.read_file(outf) or { '<no file>' }
	}
}

// no_at drops the `at='line:col'` an err value carries: the two forms place the call at
// different columns.
fn no_at(s string) string {
	i := s.index("at='") or { return s }
	k := s[i + 4..].index("'") or { return s }
	return s[..i] + no_at(s[i + 4 + k + 1..])
}

// comp is the complement of S's letters reversed, as the defs write it.
fn comp(s string) string {
	mut b := []u8{cap: s.len}
	for i := s.len - 1; i >= 0; i-- {
		c := s[i]
		if c == `\n` {
			continue
		}
		b << match c {
			`A` { u8(`T`) }
			`C` { u8(`G`) }
			`G` { u8(`C`) }
			`T` { u8(`A`) }
			else { c }
		}
	}
	return b.bytestr()
}

fn lines_of(s string, k int) string {
	mut parts := []string{}
	for i := 0; i < s.len; i += k {
		parts << s[i..if i + k < s.len { i + k } else { s.len }]
	}
	return parts.join('\n')
}

// the recursion: 40 levels of a 1 MiB chunk, each written on the way back
fn test_a_write_of_joined_chunks_in_place_gives_its_blocks_back() {
	n := 17200
	levels := 40
	one := comp((line60 + '\n').repeat(n))
	mut want := []string{}
	for k := levels; k >= 1; k-- {
		want << lines_of(one[k..], 60) + '|'
	}
	total := '${levels * n * 60}'
	for arm in ['0', '1'] {
		fused := run_cx('[\$deep \$out ${n} 1 ${levels} true]', arm, '1', 'deep-f${arm}')
		bound := run_cx('[\$deep \$out ${n} 1 ${levels} false]', arm, '1', 'deep-b${arm}')
		off := run_cx('[\$deep \$out ${n} 1 ${levels} true]', arm, '0', 'deep-o${arm}')
		eprintln('walker_write_join CX_NATIVE=${arm}: ${fused.gave} of ${levels} writes in place kept their blocks, ${fused.again} texts made in a kept block, ${fused.cycles} collections; bound ${bound.cycles}; fused write off ${off.cycles} (kept ${off.gave})')
		for r in [fused, bound, off] {
			assert r.rc == 0, 'CX_NATIVE=${arm}: cx failed: ${r.out}'
			assert r.out == total, 'CX_NATIVE=${arm}: the recursion answered ${r.out}, not ${total}'
			assert r.bytes == want.join(''), 'CX_NATIVE=${arm}: the file written is not the chunks reversed, complemented and cut at 60'
		}
		assert off.gave == 0, 'CX_NATIVE=${arm}: CX_WRITE_JOIN_OWN=0 still kept blocks'
		assert bound.gave == 0, 'CX_NATIVE=${arm}: a write of a bound text kept its block — a binding may be read again'
		assert fused.gave == levels, 'CX_NATIVE=${arm}: ${fused.gave} of ${levels} writes of joined chunks in place kept their blocks — each level leaves two dead 1 MiB texts to the collector'
		assert fused.again >= 2 * (levels - 1), 'CX_NATIVE=${arm}: ${fused.again} of the ${2 * levels} texts were made in a block an earlier write kept — every level after the first makes both of its texts so, or each leaves two dead 1 MiB texts to the collector'
	}
}

// the answers: the file written by the write in place is the bound form's, whatever the operands
fn test_the_fused_write_writes_what_the_bound_texts_write() {
	big := '[\$str-repeat "${line60}\\n" 300]'
	// [s, from, to, a, b, k, sep]
	cases := [
		[big, '"ACGT"', '"TGCA"', '1', '18000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '8', '18000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '8', '17000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '0', '99999', '7', '""'],
		[big, '"ACGT"', '"TGCA"', '-5', '100', '1', '"ab"'],
		[big, '"ACGT"', '"TGCA"', '18001', '18000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '18000', '18000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '5000', '4000', '60', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '2', '18000', '100000', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '2', '18000', '0', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '2', '18000', '-3', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '2', '18000', '60.0', '"\\n"'],
		[big, '"ACGT"', '"TGCA"', '2.0', '18000', '60', '"\\n"'],
		[big, '"AACG"', '"TGCA"', '2', '18000', '60', '"\\n"'],
		[big, '"ACGé"', '"TGCA"', '2', '18000', '60', '"\\n"'],
		[big, '""', '""', '2', '18000', '60', '"\\n"'],
		['"ACGT\\nTTGA\\nC"', '"ACGT"', '"TGCA"', '2', '9', '3', '"-"'],
		['"ACGT\\r\\nTTGA"', '"ACGT"', '"TGCA"', '1', '9', '3', '"-"'],
		['"ACGé\\nTTGA"', '"ACGT"', '"TGCA"', '1', '9', '3', '"-"'],
		['""', '"ACGT"', '"TGCA"', '1', '9', '3', '"-"'],
		['"\\n\\n"', '"ACGT"', '"TGCA"', '1', '9', '3', '"-"'],
		[big, '"ACGT"', '"TGCA"', '3', '18000', '60', '"\\n"'],
	]
	// one operand set, one shape at a time, on the walker's tier: the write in place answers and
	// writes what the bound texts do — an err as well (a K or a bound that is not an int)
	mut fz := []string{}
	mut ft := []string{}
	mut bz := []string{}
	mut fb := []string{} // the bound forms of ft's sets, in ft's order
	mut errs := 0
	for ci, c in cases {
		args := c.join(' ')
		short := '${c[0]} ${c[1]} ${c[2]} ${c[5]} ${c[6]}'
		name := '${c[0]} ${c[5]} ${c[6]}'
		forms := [
			['[\$fz \$out ${args}]', '[\$bz \$out ${args}]'],
			['[?let [= \$w [\$ft \$out ${args}]] [\$io:write-string \$out "|"]]', '[\$bz \$out ${args}]'],
			['[\$f2 \$out ${short}]', '[\$b2 \$out ${short}]'],
			['[\$f1 \$out ${name}]', '[\$b1 \$out ${name}]'],
		]
		for fi, fm in forms {
			b := run_cx(fm[1], '0', '1', 'one-b${ci}-${fi}')
			f := run_cx(fm[0], '0', '1', 'one-f${ci}-${fi}')
			assert f.rc == b.rc, 'operand set ${ci} form ${fi}: the write in place exits ${f.rc} (${f.out}), the bound form ${b.rc} (${b.out})'
			assert no_at(f.out) == no_at(b.out), 'operand set ${ci} form ${fi}: the write in place answered ${f.out}, the bound form ${b.out}'
			assert f.bytes == b.bytes, 'operand set ${ci} form ${fi}: the write in place wrote ${f.bytes.len} bytes that are not the bound form\'s ${b.bytes.len}'
			if b.rc != 0 {
				errs++
				continue
			}
			if fi == 1 {
				ft << fm[0]
				fb << fm[1]
			} else {
				fz << fm[0]
				bz << fm[1]
			}
		}
	}
	assert errs > 0, 'no operand set answered an err: the K and bound faults are not read'
	assert fz.len > 40, 'only ${fz.len} operand sets ran clean'
	// every clean set in one run, twice over, so a block one write kept is taken by a later one
	body_f := '[?do ${fz.join(' ')} ${ft.join(' ')} ${fz.join(' ')} "done"]'
	body_b := '[?do ${bz.join(' ')} ${fb.join(' ')} ${bz.join(' ')} "done"]'
	for arm in ['0', '1'] {
		b := run_cx(body_b, arm, '1', 'ans-b${arm}')
		assert b.rc == 0, 'CX_NATIVE=${arm}: the bound form failed: ${b.out}'
		assert b.bytes.len > 100000, 'CX_NATIVE=${arm}: the bound form wrote ${b.bytes.len} bytes'
		for own in ['1', '0'] {
			f := run_cx(body_f, arm, own, 'ans-f${arm}${own}')
			assert f.rc == 0, 'CX_NATIVE=${arm} CX_WRITE_JOIN_OWN=${own}: the write in place failed: ${f.out}'
			assert f.out == b.out, 'CX_NATIVE=${arm} CX_WRITE_JOIN_OWN=${own}: the write in place answered ${f.out}, the bound form ${b.out}'
			assert f.bytes == b.bytes, 'CX_NATIVE=${arm} CX_WRITE_JOIN_OWN=${own}: the write in place wrote ${f.bytes.len} bytes that are not the bound form\'s ${b.bytes.len}'
			if own == '1' {
				assert f.gave > 0, 'CX_NATIVE=${arm}: no write in place kept its blocks over ${cases.len} operand sets'
			}
		}
	}
}
