module main

import os
import testenv

// native_fcomp_test.v — https://github.com/cx-home/cx-private/issues/2047 (the cx
// pivots queries built natively; the native census of 11-15 on
// https://github.com/cx-home/cx-private/issues/1934, items K and O: a
// [group-by] / join comprehension "in native code, or handed to the columnar
// engine", and a decline trace for the columnar pass). Every pivots query is
// one top-level [?let] whose comprehensions read CSV rows into columns and
// group or join them. On core main 255d0efd the census (box-2, 11-24) found
// 0 of 37 native: the compiled tree refuses the query body (a comprehension,
// a `$group/NAME` column read, a [?to-map]) in 30, and native code refuses the
// CSV loop ('for_ over o') in 7, though `--plans` shows the columnar pass
// takes every comprehension of the H2O group-by queries and of j1q2–j1q5.
//
// A comprehension over columnar data — its first source a `csv:rows` reader,
// or a name bound to one or to such a comprehension's answer — is handed to
// the columnar engine from the compiled tree and from native code (the
// interpreter's own eval_for_comp, its kernels, the same answer and the same
// columns), and a comprehension there the columnar pass declines is named as
// a fall ('the columnar pass declined …'), so `--native-only` refuses it.

fn nfc_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// nfc_files writes the test's CSV files into DIR: g.csv (3,000 rows, ten
// groups), s.csv (400 rows) and tiny.csv (40 rows, under the columnar pass's
// 64-row floor, fused_min_rows)
fn nfc_files(dir string) {
	mut g := ['id1,v1,v3']
	for i in 0 .. 3000 {
		g << 'id${i % 10:03},${(i * 7) % 100},${f64(i % 13) * 0.5}'
	}
	os.write_file(os.join_path(dir, 'g.csv'), g.join('\n') + '\n') or { panic(err) }
	mut s := ['id1,v2']
	for i in 0 .. 400 {
		s << 'id${i % 20:03},${i}'
	}
	os.write_file(os.join_path(dir, 's.csv'), s.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'tiny.csv'), g[..41].join('\n') + '\n') or { panic(err) }
}

fn nfc_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-nfc-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	nfc_files(dir)
	return dir
}

// nfc_walker: SRC's answer over ARGS on the walker (and with CX_NATIVE=0,
// which must agree); its first line is FIRST
fn nfc_walker(name string, dir string, src string, args []string, first string) (string, string) {
	cx := testenv.cx_bin()
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	qa := args.map(os.quoted_path(os.join_path(dir, it))).join(' ')
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${qa}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.split_into_lines()[0] == first, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${qa}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output == walker.output, '${name} CX_NATIVE=0 ${interp.output} vs walker ${walker.output}'
	return prog, walker.output
}

// nfc_native: built `--native-only` over ARGS (the training run), the
// program answers WANT under CX_NATIVE_STRICT=list and =top with no fallback
fn nfc_native(name string, dir string, prog string, args []string, want string) {
	cx := testenv.cx_bin()
	out := os.join_path(dir, name)
	qa := args.map(os.quoted_path(os.join_path(dir, it))).join(' ')
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${qa}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	for mode in ['list', 'top'] {
		errf := os.join_path(dir, 'strict.err')
		run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=${mode} ${os.quoted_path(out)} ${qa} 2>${os.quoted_path(errf)}")
		list := os.read_file(errf) or { '' }
		assert !list.contains('fell back'), '${name} strict=${mode} fell back: ${list}'
		assert run.exit_code == 0, '${name} strict=${mode}: ${run.output} ${list}'
		assert run.output == want, '${name} strict=${mode} native ${run.output} vs walker ${want}'
	}
}

// H2O group-by q1's shape: the rows loaded into columns, then summed by group
const nfc_group = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [yield {id1: \$key, v1: [\$sum \$group/v1]}]]]]
  [?do [\$env:write-line [\$string [\$count \$ans]]]
       [\$env:write-line [?str \"{\$ans}\"]]
       [\$env:exit 0]]]
"

// H2O join q2's shape: two loads, their equi-join, a sum over the joined
// items and the join's count in a record
const nfc_join = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$xr [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$x [?for [in \$r \$xr] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int]}]]]
      [= \$sr [\$csv:rows [\$io:open [\$nth [\$env:argv] 3] \"r\"]]]
      [= \$y [?for [in \$r \$sr] [yield {id1: \$r.id1, v2: [cast \$r.v2 :int]}]]]
      [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.id1 \$b.id1]] [yield {id1: \$a.id1, v1: \$a.v1, v2: \$b.v2}]]]]
      [= \$ans ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], n: [\$count \$jn]})]
  [?do [\$env:write-line [?str \"v1 {\$ans.v1} n {\$ans.n}\"]]
       [\$env:exit 0]]]
"

// the TPC-H queries' small tables (nation: 25 rows, region: 5): a load under
// the columnar pass's 64-row floor (fused_min_rows) and the lookup maps built
// over it ([?for-map … [where …] [yield-map …]]). On f584aee2 (the census,
// 11-24) the walker ran them — 'the columnar pass declined it (… source rows,
// sink columns)' / '(… source list, sink items)' — in q02 q05 q07 q08 q09 q10
// q11 q20 q21
const nfc_small = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$big [?for-map [in \$r \$d] [where [= \$r.id1 \"id003\"]] [yield-map \$r.v1 true]]]
      [= \$pick [?for-map [in \$r \$d] [where [\$present [\$map:get \$big \$r.v1]]] [yield-map \$r.v1 \$r.id1]]]
  [?do [\$env:write-line [\$string [\$count \$pick]]]
       [\$env:write-line [?str \"{\$pick}\"]]
       [\$env:exit 0]]]
"

// TPC-H q6's shape (and q19's): [$sum] of a filtered product over a load's
// answer, beside the loads' effects. On f95652f3 (the census) native code
// handed the inner comprehension alone to the columnar site, where no fused
// pass takes a filtered yield into items ('the columnar pass declined it (…
// source list, sink items)'); the interpreter's [$sum] of it is the fused
// sum-filter pass (fused_sum_filter.v)
const nfc_sum = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {v1: [cast \$r.v1 :float], v3: [cast \$r.v3 :float]}]]]
      [= \$rev [\$sum [?for [in \$r \$d] [where [>= \$r.v3 1.0e0]] [where [< \$r.v1 50.0e0]] [yield [* \$r.v1 \$r.v3]]]]]
      [= \$ans ({rev: \$rev})]
  [?do [\$env:write-line [?str \"{\$ans.rev}\"]]
       [\$env:exit 0]]]
"

// the cx pivots TPC-H queries' row printer: a grouping's answer (the
// columnar engine's, opaque to native code) printed row by row, each row's
// values joined — the printer makes effect calls, so it is no columnar
// pass's: native code walks the answer's items (the 'oseq' site)
const nfc_print = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/strings' as=str]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int]}]]]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [order-by \$key] [yield {id1: \$key, v1: [\$sum \$group/v1]}]]]]
  [?do [\$env:write-line [\$string [\$count \$ans]]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [\$str:join [?to-array [?for [in \$v [\$map:values \$a]] [yield [\$string \$v]]]] \"|\"]]]]]
       [\$env:exit 0]]]
"

// the cx pivots queries' answer checksum (cb-ck, bin/colbars/cb_run.py's):
// a fold over the answer's rows and, per row, a fold over its values ([$map:values
// $r]) summing each cell (a 'YYYY-MM-DD' text as its days, other text by its
// length, a number as float) — called from the impure cb-out beside the
// query's effects. On d7aa01cb the outer fold over the opaque answer ran as a
// compiled-tree node ('reduce over local'), refused beside the effects
// (cx-private#2055): the form fell to the walker in 27 of the 37 queries
const nfc_ck = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=cbs]
[?lib 'cx-stdlib/map' as=cbmap]
[?lib 'cx-stdlib/math' as=cbmath]
[?def cb-days (\$s) [?let [= \$y0 [cast [\$cbs:slice \$s 1 4] :int]] [= \$m [cast [\$cbs:slice \$s 6 7] :int]] [= \$d [cast [\$cbs:slice \$s 9 10] :int]]
    [= \$y [?if [<= \$m 2] [then [- \$y0 1]] [else \$y0]]]
    [= \$era [\$cbmath:floor-div \$y 400]]
    [= \$yoe [- \$y [* \$era 400]]]
    [= \$doy [+ [\$cbmath:floor-div [+ [* 153 [?if [> \$m 2] [then [- \$m 3]] [else [+ \$m 9]]]] 2] 5] [- \$d 1]]]
    [= \$doe [- [+ [* \$yoe 365] [\$cbmath:floor-div \$yoe 4] \$doy] [\$cbmath:floor-div \$yoe 100]]]
  [- [+ [* \$era 146097] \$doe] 719468]]]
[?def cb-isdate (\$s) [and [= [\$string-length \$s] 10] [= [\$cbs:slice \$s 5 5] \"-\"] [= [\$cbs:slice \$s 8 8] \"-\"]]]
[?def cb-cell (\$v) [?let [= \$k [\$kind-of \$v]]
  [?if [= \$k :string] [then [?if [\$cb-isdate \$v] [then [cast [\$cb-days \$v] :float]] [else [cast [\$string-length \$v] :float]]]]
   [else [?if [= \$k :float] [then \$v] [else [?if [= \$k :int] [then [cast \$v :float]] [else [?if [= \$k :decimal] [then [cast \$v :float]] [else 0.0e0]]]]]]]]]]
[?def cb-ck (\$rows) [?str \"{[\$count \$rows]} {[?reduce \$rows [using [?fn (\$a \$r) [+ \$a [?reduce [\$cbmap:values \$r] [using [?fn (\$b \$v) [+ \$b [\$cb-cell \$v]]]] [init 0.0e0]]]]] [init 0.0e0]]}\"]]
[?def cb-out impure (\$rows) [?if [= [\$env:var-or-default \"CB_CK\" \"1\"] \"1\"] [then [\$cb-ck \$rows]] [else [?str \"{[\$count \$rows]} -\"]]]]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id1] [order-by \$key]
                 [yield {id1: \$key, day: \"1998-09-02\", v1: [\$sum \$group/v1], m: [/ [\$sum \$group/v3] \$count]}]]]]
  [?do [\$env:write-line [\$cb-out \$ans]]
       [\$env:exit 0]]]
"

fn test_the_answer_checksum_fold_beside_effects_runs_native() {
	dir := nfc_dir('ck')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('ck', dir, nfc_ck, ['g.csv'], '10 2.53289975e5')
	if !nfc_kit() {
		return
	}
	nfc_native('ck', dir, prog, ['g.csv'], want)
}

// TPC-H q22's mean: [/ [$sum $pos] [$count $pos]] over a comprehension's
// answer (opaque to native code) beside the loads' effects. On 50847c22 the
// operator's answer was read in the int operand's kind, and the float mean
// left the run after the loads acted: CXER0001 'stopped after the effect
// call' in place of the walker's answer (the census's q22 answer=DIFF)
const nfc_mean = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$pos [?to-array [?for [in \$r \$d] [where [> \$r.v1 50]] [yield \$r.v3]]]]
      [= \$mean [/ [\$sum \$pos] [\$count \$pos]]]
  [?do [\$env:write-line [\$string [\$count \$pos]]]
       [\$env:write-line [\$string \$mean]]
       [\$env:exit 0]]]
"

fn test_a_mean_over_a_comprehension_answer_beside_effects_answers_the_walker() {
	dir := nfc_dir('mean')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('mean', dir, nfc_mean, ['g.csv'], '1470')
	if !nfc_kit() {
		return
	}
	nfc_native('mean', dir, prog, ['g.csv'], want)
}

fn test_a_row_printer_over_a_grouping_runs_native() {
	dir := nfc_dir('print')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('print', dir, nfc_print, ['g.csv'], '10')
	assert want.contains('id007|16200'), want
	if !nfc_kit() {
		return
	}
	nfc_native('print', dir, prog, ['g.csv'], want)
}

fn test_a_grouping_over_a_csv_load_runs_native() {
	dir := nfc_dir('group')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('group', dir, nfc_group, ['g.csv'], '10')
	assert want.contains('{id1: id007, v1: 16200}'), want
	if !nfc_kit() {
		return
	}
	nfc_native('group', dir, prog, ['g.csv'], want)
}

fn test_a_small_load_and_its_lookup_maps_run_native() {
	dir := nfc_dir('small')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('small', dir, nfc_small, ['tiny.csv'], '4')
	if !nfc_kit() {
		return
	}
	nfc_native('small', dir, prog, ['tiny.csv'], want)
}

fn test_a_sum_of_a_filtered_product_over_a_load_runs_native() {
	dir := nfc_dir('sum')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('sum', dir, nfc_sum, ['g.csv'], '1.09302e5')
	if !nfc_kit() {
		return
	}
	nfc_native('sum', dir, prog, ['g.csv'], want)
}

// TPC-H q14's share: [* 100 [/ $promo $total]] where both are [$sum] over a
// comprehension's answer, opaque to native code. On 527a857e native code
// refused the operator ('refused at op /': two opaque operands, neither a
// bigint, had no arm), so the query's top-level form ran on the walker
const nfc_div = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/map' as=map]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$part [\$sum [?for [in \$r \$d] [where [> \$r.v1 50]] [yield \$r.v3]]]]
      [= \$total [\$sum [?for [in \$r \$d] [yield \$r.v3]]]]
      [= \$ans ({share: [* 100 [/ \$part \$total]]})]
  [?do [\$env:write-line [\$string \$part]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [\$str:join [?to-array [?for [in \$v [\$map:values \$a]] [yield [\$string \$v]]]] \"|\"]]]]]
       [\$env:exit 0]]]
"

fn test_an_operator_over_two_comprehension_answers_runs_native() {
	dir := nfc_dir('div')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('div', dir, nfc_div, ['g.csv'], '4.389e3')
	assert want.contains('4.88073394495'), want
	if !nfc_kit() {
		return
	}
	nfc_native('div', dir, prog, ['g.csv'], want)
}

// TPC-H q13's and q22's one-field loads ([yield {c_custkey: [cast
// $r.c_custkey :int]}]): the columnar pass made no chunk of one column
// (cx-core-data's chunk_over took its record shape from mk_map_shape, which
// shares no vector of fewer than two keys), so the load ran on the walker —
// 'the columnar pass declined it (… source rows, sink columns)' on 527a857e
// + data 9347d40
const nfc_one = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$k [?for [in \$r \$x] [yield {v1: [cast \$r.v1 :int]}]]]
      [= \$big [?to-array [?for [in \$r \$k] [where [> \$r.v1 50]] [yield \$r.v1]]]]
  [?do [\$env:write-line [\$string [\$count \$big]]]
       [\$env:write-line [\$string [\$sum \$big]]]
       [\$env:exit 0]]]
"

fn test_a_one_field_load_runs_native() {
	dir := nfc_dir('one')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('one', dir, nfc_one, ['g.csv'], '1470')
	assert want.contains('110250'), want
	if !nfc_kit() {
		return
	}
	nfc_native('one', dir, prog, ['g.csv'], want)
}

// TPC-H q16's sizes: a constant map literal of int keys ({49: true, 14: true,
// …}) read by [$map:get] in a [where]. The compiled tree made it a .map_ node
// of int-kind keys, and native code builds records of string keys only: on
// 527a857e the query's top-level form ran on the walker ('refused at map_')
const nfc_imap = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$keep {7: true, 14: true, 49: true}]
      [= \$ans [?to-array [?for [in \$r \$d] [where [\$present [\$map:get \$keep \$r.v1]]] [yield \$r.v3]]]]
  [?do [\$env:write-line [\$string [\$count \$ans]]]
       [\$env:write-line [\$string [\$sum \$ans]]]
       [\$env:exit 0]]]
"

fn test_a_constant_int_keyed_map_literal_runs_native() {
	dir := nfc_dir('imap')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('imap', dir, nfc_imap, ['g.csv'], '90')
	if !nfc_kit() {
		return
	}
	nfc_native('imap', dir, prog, ['g.csv'], want)
}

// TPC-H q17 at SF 0.01: a filter over a load that keeps no row answers an
// empty plain list, and the grouping and the sum over it had no columnar
// source — on 527a857e 'the columnar pass declined it (… no columnar
// source)', a fall, though a comprehension over no item leaves a fused pass
// nothing to do (the walker's answer over nothing is the answer)
const nfc_empty = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$none [?to-array [?for [in \$r \$d] [where [> \$r.v1 1000]] [yield \$r]]]]
      [= \$g [?to-map [?for [in \$r \$none] [= \$v \$r.v3] [group-by \$r.id1] [yield (\$key, [\$sum \$group/v])]]]]
      [= \$t [\$sum [?for [in \$r \$none] [yield \$r.v3]]]]
  [?do [\$env:write-line [\$string [\$count \$none]]]
       [\$env:write-line [?str \"{\$g} {\$t}\"]]
       [\$env:exit 0]]]
"

fn test_a_comprehension_over_an_empty_answer_is_no_fall() {
	dir := nfc_dir('empty')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('empty', dir, nfc_empty, ['g.csv'], '0')
	assert want.contains('{} 0'), want
	if !nfc_kit() {
		return
	}
	nfc_native('empty', dir, prog, ['g.csv'], want)
}

// H2O join q3's shape: [?to-array [$join $x $y {on: …, type: :left, as:
// :records}]] over two loads, then a sum and a count over the joined
// records. On 527a857e the [?to-array] of the call was a compiled-tree node
// beside the loads' effects ('refused at an effect call beside a
// compiled-tree node (to_seq array) that may leave the run'), so the
// top-level form ran on the walker
const nfc_joinb = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$xr [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$x [?for [in \$r \$xr] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int]}]]]
      [= \$sr [\$csv:rows [\$io:open [\$nth [\$env:argv] 3] \"r\"]]]
      [= \$y [?for [in \$r \$sr] [yield {id1: \$r.id1, v2: [cast \$r.v2 :int]}]]]
      [= \$ans [?let [= \$jn [?to-array [\$join \$x \$y {on: \"id1\", type: :left, as: :records, suffix: \"_y\"}]]]
                ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], n: [\$count \$jn]})]]
  [?do [\$env:write-line [?str \"v1 {\$ans.v1} n {\$ans.n}\"]]
       [\$env:exit 0]]]
"

fn test_a_join_call_over_two_loads_runs_native() {
	dir := nfc_dir('joinb')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('joinb', dir, nfc_joinb, ['g.csv', 's.csv'], 'v1 2970000 n 60000')
	if !nfc_kit() {
		return
	}
	nfc_native('joinb', dir, prog, ['g.csv', 's.csv'], want)
}

// H2O group-by q8's shape: the largest two v3 by id1 — an outer loop over an
// inline grouping's answer ([in $g [?to-array [?for … [group-by …]]]]) and
// over a member of its item ([in $v $g.top]). On 527a857e the whole outer
// comprehension went to the columnar engine, whose first source is no
// binding: 'the columnar pass declined it (… no columnar source)'
const nfc_flat = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/map' as=map]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$ans [?to-array [?for [in \$g [?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id1] [yield {id1: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]]] [in \$v \$g.top] [yield {id1: \$g.id1, largest: \$v}]]]]
  [?do [\$env:write-line [\$string [\$count \$ans]]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [\$str:join [?to-array [?for [in \$v [\$map:values \$a]] [yield [\$string \$v]]]] \"|\"]]]]]
       [\$env:exit 0]]]
"

fn test_a_loop_over_an_inline_grouping_and_its_member_runs_native() {
	dir := nfc_dir('flat')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('flat', dir, nfc_flat, ['g.csv'], '20')
	assert want.contains('id000|6.0e0'), want
	if !nfc_kit() {
		return
	}
	nfc_native('flat', dir, prog, ['g.csv'], want)
}

fn test_a_join_of_two_csv_loads_runs_native() {
	dir := nfc_dir('join')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('join', dir, nfc_join, ['g.csv', 's.csv'], 'v1 2970000 n 60000')
	if !nfc_kit() {
		return
	}
	nfc_native('join', dir, prog, ['g.csv', 's.csv'], want)
}

// over a file under the columnar pass's floor the load is the walker's row
// loop: the native run answers the walker's answer and names the decline as
// a fall, and a `--native-only` build refuses
fn test_a_comprehension_the_columnar_pass_declines_is_named_a_fall() {
	dir := nfc_dir('decline')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog, want := nfc_walker('decline', dir, nfc_group, ['tiny.csv'], '10')
	if !nfc_kit() {
		return
	}
	cx := testenv.cx_bin()
	out := os.join_path(dir, 'decline')
	tiny := os.quoted_path(os.join_path(dir, 'tiny.csv'))
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${tiny}")
	assert b.exit_code == 0, 'decline --native build: ${b.output}'
	errf := os.join_path(dir, 'strict.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)} ${tiny} 2>${os.quoted_path(errf)}")
	list := os.read_file(errf) or { '' }
	assert run.output == want, 'decline native ${run.output} vs walker ${want}'
	assert run.exit_code == 3, 'decline strict=list rc ${run.exit_code}: ${list}'
	assert list.contains('the columnar pass declined'), 'decline strict=list: ${list}'
	only := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}-only -- ${tiny}")
	assert only.exit_code != 0, 'decline --native-only built: ${only.output}'
	assert only.output.contains('the columnar pass declined'), 'decline --native-only: ${only.output}'
}
