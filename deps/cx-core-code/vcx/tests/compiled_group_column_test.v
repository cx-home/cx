module main

import os
import testenv

// compiled_group_column_test.v — cx-private#1934 (census item C): a
// `$group/NAME` column read in a [group-by] comprehension's yield (NAME one of
// the comprehension's binders — code.md's group column read, gap-127) compiles
// in the compiled tree and answers as the walker's group_column_read answers:
// the binder's values in frame order, one shape whatever the group's size (a
// group of one is a sequence of one), an absent value contributing none, the
// rest of the path applied to the column. Red before: the compiled tree
// refused the def at the read (`cx-compiled: refused … at cx.ProgramBinding
// group`), so the walker ran it whole.

fn cgc_run(args string) (int, string, string) {
	cx := os.quoted_path(testenv.cx_bin())
	errf := os.join_path(os.temp_dir(), 'cx-cgc-${os.getpid()}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' ${args.replace('@CX@', cx)} 2>${os.quoted_path(errf)}")
	e := os.read_file(errf) or { '' }
	os.rm(errf) or {}
	return r.exit_code, r.output.trim_space(), e
}

const cgc_prog = '[?def sums (\$rows) [?to-array [?for [in \$r \$rows] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.k] [order-by \$key]
   [yield {k: \$key, n: \$count, sv: [\$sum \$group/v], vs: [?to-array \$group/v], first: [\$nth \$group/w 1], ws: [\$count \$group/w]}]]]]
[?let [= \$rows [?to-array [?for [in \$i [\$range 1 7]] [yield {k: [?if [= [% \$i 3] 0] [then "z"] [else [?if [= [% \$i 2] 0] [then "e"] [else "o"]]]], v: \$i, w: [?str "w{\$i}"]}]]]]
      [= \$a [\$sums \$rows]]
  [?for [in \$g \$a] [yield [?str "{\$g.k} {\$g.n} {\$g.sv} {[\$count \$g.vs]} {\$g.first} {\$g.ws}"]]]]
'

// the same read inside a top-level form (no def around it); a group of one
// (3 alone) is a column of one
const cgc_top = '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 5]] [yield {k: [?if [= \$i 3] [then "three"] [else [?if [= [% \$i 2] 0] [then "e"] [else "o"]]]], v: \$i}]]]]
  [?to-array [?for [in \$r \$rows] [= \$v \$r.v] [group-by \$r.k] [order-by \$key] [yield [?str "{\$key}={[\$sum \$group/v]}/{\$count}"]]]]]
'

fn cgc_case(name string, body string) {
	dir := os.join_path(os.temp_dir(), 'cx-cgc-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, body) or { panic(err) }
	qp := os.quoted_path(prog)
	wc, wo, _ := cgc_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 @CX@ ${qp}')
	assert wc == 0, '${name} walker: exit ${wc} ${wo}'
	cc, co, ce := cgc_run('env CX_NATIVE=0 CX_NATIVE_TRACE=1 @CX@ ${qp}')
	assert cc == 0 && co == wo, '${name} compiled: exit ${cc} ${co} vs walker ${wo}'
	assert !ce.contains('cx.ProgramBinding group'), '${name} compiled tree refused the column read: ${ce}'
}

fn test_a_group_column_read_in_a_def_answers_as_the_walker() {
	cgc_case('def', cgc_prog)
}

fn test_a_group_column_read_in_a_top_level_form_answers_as_the_walker() {
	cgc_case('top', cgc_top)
}

// cx-core-code#313: a group the rest reads only as columns keeps those
// columns, not one [item …] member per frame, and a column every read of
// which is [$sum $group/NAME] folds into its partial sum at group_sum_chunk
// (512) values, as the walker's ForGroupSink keeps and folds them (the
// compiled tree built the members: group_by_memory_test marked 1,087 MB vs
// a 50 MB bound). Groups of 1,000 rows each, at top level (the form
// group_by_memory_test measures): an int and a float column read only summed
// (folded), a column read summed and by position (kept whole), a string
// column read by position past the fold point. ([$count $group/NAME] is left
// out: the compiled tree refuses it at top level before and after the fix.)
const cgc_fold = '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 3000]] [yield {k: [% \$i 3], v: \$i, f: [* \$i 0.25], s: [?str "s{\$i}"]}]]]]
  [?to-array [?for [in \$r \$rows] [= \$v \$r.v] [= \$f \$r.f] [= \$s \$r.s] [= \$u [* \$r.v 2]] [group-by \$r.k] [order-by \$key]
   [yield {k: \$key, n: \$count, sv: [\$sum \$group/v], sf: [\$sum \$group/f], s600: [\$nth \$group/s 600], su: [\$sum \$group/u], u700: [\$nth \$group/u 700]}]]]]
'

fn test_a_group_read_only_as_columns_folds_its_summed_columns_as_the_walker() {
	cgc_case('fold', cgc_fold)
}
