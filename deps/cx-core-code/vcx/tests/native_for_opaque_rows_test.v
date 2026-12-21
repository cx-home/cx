module main

import os
import testenv

// native_for_opaque_rows_test.v — cx-core-code#270 (cx-private#1934, the
// 11-15 census's item E): a [?for] over the rows [$csv:rows HANDLE] answers —
// an opaque source, the walker's own iterator — compiles natively as a
// host-iterated loop: each row read through an 'onext' host site, its member
// reads native strings (every cell of an untyped csv row is one), [cast CELL
// :float] / [cast CELL :int] native values, so the record-shaping
// comprehension of the cx pivots kernels' load (TPC-H q01's $li, H2O g1q8's
// $d) yields a native array of records, and the folds over it ([$count],
// [$sum [?to-array [?for …]]], a [where] ordering two strings) run native
// (a [$sum [?for …]] bound by a top-level [?let] is refused at the sum on
// the walker's hold, before and after: not this change's). Before, the
// program's top-level form was refused at the comprehension ('for_ over o')
// and ran on the walker whole. walker == native (--native-only, strict).

fn nfo_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

struct NfoRun {
	code int
	out  string
}

fn nfo_run(cmd string) NfoRun {
	r := os.execute("perl -e 'alarm 600; exec @ARGV' ${cmd}")
	return NfoRun{
		code: r.exit_code
		out:  r.output.trim_space()
	}
}

const nfo_head = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
"

// the load's shape: the rows as records of native values, then folds over
// the array — its count, a sum over a filter ordering two strings, the
// first row's text members, an int cast
const nfo_load = '[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] "r"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id6: [cast \$r.id6 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$n [\$count \$d]]
      [= \$s [\$sum [?to-array [?for [in \$l \$d] [where [<= \$l.id1 "id3"]] [yield \$l.v3]]]]]
      [= \$k [\$sum [?to-array [?for [in \$l \$d] [where [> \$l.id1 "id3"]] [yield \$l.id6]]]]]
      [= \$f [\$nth \$d 1]]
  [?do [\$env:write-line [?str "{\$n} {\$s} {\$k} {\$f.id1} {\$f.id6} {\$f.v3}"]]
       [\$env:exit 0]]]
'

// an empty rows file (the header alone): the loop runs no round
const nfo_empty = '[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] "r"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v3: [cast \$r.v3 :float]}]]]
  [?do [\$env:write-line [?str "{[\$count \$d]} rows"]]
       [\$env:exit 0]]]
'

fn nfo_csv(dir string, rows int) string {
	mut s := 'id1,id6,v3\n'
	for i in 0 .. rows {
		s += 'id${1 + i % 5},${1 + i % 13},${(i * 7919) % 1000}.${i % 100}\n'
	}
	p := os.join_path(dir, 'g${rows}.csv')
	os.write_file(p, s) or { panic(err) }
	return p
}

// nfo_check: PROG over ARG answers on the walker, on the compiled tree and
// built --native --native-only alike; the executable runs under
// CX_NATIVE_STRICT=top with no fallback
fn nfo_check(name string, body string, arg string, dir string) {
	cx := testenv.cx_bin()
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, nfo_head + body) or { panic(err) }
	q := os.quoted_path(cx)
	qp := os.quoted_path(prog)
	qa := os.quoted_path(arg)
	walker := nfo_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${qp} ${qa}')
	assert walker.code == 0, '${name} walker: exit ${walker.code} ${walker.out}'
	interp := nfo_run('env CX_NATIVE=0 ${q} --allow-all ${qp} ${qa}')
	assert interp.code == 0 && interp.out == walker.out, '${name} CX_NATIVE=0: exit ${interp.code} ${interp.out} vs walker ${walker.out}'
	if !nfo_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	exe := os.join_path(dir, '${name}-s')
	bs :=
		nfo_run('${hd} ${q} build --native --native-only --allow-all ${qp} -o ${os.quoted_path(exe)} -- ${qa} 2>&1')
	assert bs.code == 0, '${name} --native-only build: exit ${bs.code} ${bs.out}'
	errf := os.join_path(dir, '${name}.strict.err')
	rs :=
		nfo_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(exe)} ${qa} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == walker.out, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${walker.out}'
}

fn test_a_for_over_csv_rows_builds_native_and_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-nfo-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nfo_check('load', nfo_load, nfo_csv(dir, 200), dir)
	nfo_check('empty', nfo_empty, nfo_csv(dir, 0), dir)
}
