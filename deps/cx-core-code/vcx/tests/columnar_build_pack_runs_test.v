module main

import os
import testenv

// columnar_build_pack_runs_test.v — cx-core-code#309 (cx pivots H2O g1q10, cx build --native): a
// group-by whose tuple key packs into one code and opens many groups takes the packed key's run
// route in a `cx build --native` executable as the interpreter does — its rows listed by hash
// partition with the code and the read cells (fa_intern_runs, fanned to cache-sized partitions on
// a near-unique key), each partition folded in one walk over its run. The native tier (fk_on) took
// the row-list partitions instead (fa_part_groups' rows, fa_part_fold), each partition's rows read
// back from the whole list's columns, key part by key part: H2O g1q10 at 1e7 on box-p (cell
// box-p-cea30, stack-r12z19, W/symh30) fa_part_fold 999 of the workers' samples, the query's wall.
// The executable's answer is cx's exactly with the route on and with CX_FUSED_PACK_RUNS=0 (the
// row lists, as before); 150,000 rows, three chunks, a text and two int parts.

const pack_rows = 150000

fn pack_program() string {
	return "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/json' as=json]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id4: [cast \$r.id4 :int], id5: [cast \$r.id5 :int], v3: [cast \$r.v3 :int], v4: [cast \$r.v4 :float]}]]]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [= \$v4 \$r.v4] [group-by (\$r.id1, \$r.id4, \$r.id5)] [yield {id1: [\$nth \$key 1], id5: [\$nth \$key 3], c: \$count, s3: [\$sum \$group/v3], s4: [\$sum \$group/v4]}]]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] \"err\"]] [\$env:exit 0]]]"
}

// id1 one of 300 texts, id4 1 .. 7, id5 the row / 3 (a group about every row, the key packs into
// one code: 300 x 7 x 50,000)
fn pack_csv(path string) {
	mut b := []string{cap: pack_rows + 1}
	b << 'id1,id4,id5,v3,v4'
	for i in 0 .. pack_rows {
		b << 'id${(i * 7) % 300:03},${i % 7 + 1},${i / 3},${(i * 31) % 101},${(i * 17) % 89}.25'
	}
	os.write_file(path, b.join('\n') + '\n') or { panic(err) }
}

fn test_a_native_packed_key_of_many_groups_takes_the_run_route() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-pack-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'pk.cx')
	csv := os.join_path(dir, 'pk.csv')
	out := os.join_path(dir, 'pk')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, pack_program()) or { panic(err) }
	pack_csv(csv)
	b := os.execute('${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(csv)}')
	assert b.exit_code == 0, 'cx build --native failed: ${b.output}'
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(csv)}')
	assert direct.exit_code == 0, 'cx interpreted failed: ${direct.output}'
	assert direct.output.len > 1000 && !direct.output.starts_with('err'), 'the interpreted answer: ${direct.output.limit(200)}'
	for sw in ['', '0'] {
		trace_f := os.join_path(home, 'trace${sw}')
		envs := if sw == '' { '' } else { 'CX_FUSED_PACK_RUNS=${sw} ' }
		built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= CX_FA_DEBUG=1 ${envs}${os.quoted_path(out)} ${os.quoted_path(csv)} 2>${os.quoted_path(trace_f)}')
		trace := os.read_file(trace_f) or { '' }
		assert built.exit_code == 0, 'switch [${sw}]: the built executable failed: ${built.output} ${trace}'
		assert built.output == direct.output, 'switch [${sw}]: the built executable\'s answer differs from cx interpreted'
		took := trace.contains('a packed key of many groups takes the run route (native kernel true')
		if sw == '' {
			assert took, 'OUT folded the packed key by row lists: ${trace.limit(600)}'
		} else {
			assert !took, 'CX_FUSED_PACK_RUNS=0: OUT took the run route: ${trace.limit(600)}'
		}
	}
}
