module code

import os

// fused_kept_arena_test.v — cx-core-code#309 piece 142 (kept_arena; TPC-H q21's $final, q04, q12,
// cx build --native): a selection worker (fs_kept_range) keeps two arrays for its range of
// chunks — the chunk's row numbers under judgement and the range's kept rows — and took both from
// the heap: large spans handed out under the heap's lock to every worker of the pass at once,
// the first zero-filled, the second grown as the range's rate became known. In 30 sampled cold
// runs of q21 (cell box-p-cea55, box-p arm64, V 5679b15117) the selection workers read 255 samples,
// 98 of them waiting on that lock, 48 in the zero fill and 30 mapping — 28 judging rows. A
// worker of a pass of two or more now takes both from one mapping of its own (room for a
// chunk's rows and for every row of its range: address space — only the pages it writes are
// ever resident), and fs_kept_rows_cmp unmaps each once the workers' rows are in the answer.
// g_fs_kept_arenas counts the mappings made, g_fs_kept_arena_live those not yet released (0
// after every pass, a declined one too); g_fs_kept_arena_off (CX_FUSED_KEPT_ARENA=0): the heap's
// arrays, as before. Every answer the walker's on 1, 2, 4, 5 and 16 workers, on and off.

fn fka_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,c,r,a,b'
	mut x := u64(309142)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ', 'zzzzzzzzzzzzzzzz', 'A']
	for i in 0 .. rows {
		mut q := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			q[j] = x >> 33
		}
		cd := '199${q[0] % 7 + 2}-0${q[1] % 9 + 1}-${q[2] % 19 + 10}'
		rd := if q[3] % 9 == 0 { cd } else { '199${q[3] % 7 + 2}-0${q[4] % 9 + 1}-${q[5] % 19 + 10}' }
		sb << '${i * 4 + 1},${int(q[0] % u64(rows / 4)) + 1},${q[1] % 7 + 10},${cd},${rd},${words[q[2] % 12]},${words[q[4] % 11]}'
	}
	return sb.join('\n') + '\n'
}

fn fka_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_selection_workers_arrays_come_from_a_mapping_of_its_own() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-arena-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_kept_arena_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fka_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fk: [cast \$r.fk :int], t: [cast \$r.t :int], c: \$r.c, r: \$r.r, a: \$r.a, b: \$r.b}]]]\n'
	wheres := {
		'date': '[where [< \$l.c \$l.r]]'
		'word': '[where [>= \$l.a \$l.b]]'
		'int':  '[where [> \$l.t 13]]'
		'both': '[where [> \$l.t 12]] [where [< \$l.c \$l.r]]'
		'all':  '[where [<= \$l.c \$l.c]]'
		'none': '[where [!= \$l.c \$l.c]]'
	}
	start := g_fs_kept_arenas
	for name, w in wheres {
		prog := head +
			'  [?let [= \$late [?to-map [?for [in \$l \$o] ${w} [group-by \$l.fk] [yield (\$key, true)]]]]\n' +
			'    [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$late \$x.ok]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]]'
		walk := fka_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fs_kept_arena_off = off
			for workers in [1, 2, 4, 5, 16] {
				g_fused_workers = workers
				before := g_fs_kept_arenas
				fused := fka_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fs_kept_arena_live == 0, '${name} on ${workers} off ${off}: ${g_fs_kept_arena_live} selection mappings were not released'
				if off || workers == 1 {
					assert g_fs_kept_arenas == before, '${name} on ${workers} off ${off}: a mapping was made'
				}
			}
		}
	}
	// the selection workers took the forms at all: on macOS their arrays came from mappings
	$if macos {
		assert g_fs_kept_arenas > start, 'no selection worker took its arrays from a mapping of its own'
	}
}

// a counted map of the kept rows: one worker with the switch off and two, three and sixteen with
// it on answer the same bytes (the workers' rows joined in row order)
fn test_a_ranges_rows_are_the_same_from_the_heap_and_from_a_mapping() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-arena-k-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_kept_arena_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fka_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fk: [cast \$r.fk :int], t: [cast \$r.t :int], c: \$r.c, r: \$r.r, a: \$r.a, b: \$r.b}]]]\n'
	prog := head +
		'  [?let [= \$late [?to-map [?for [in \$l \$o] [where [> \$l.t 11]] [where [< \$l.c \$l.r]] [group-by \$l.fk] [yield (\$key, \$count)]]]]\n' +
		'    [?to-array [?for [in \$x \$o] [where [> [\$map:get \$late \$x.ok] 1]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]]'
	g_fused_workers = 1
	g_fs_kept_arena_off = true
	one := fka_eval(prog, false)
	assert !one.starts_with('ERR ') && !one.contains('CXER'), one.limit(200)
	g_fs_kept_arena_off = false
	for workers in [2, 3, 16] {
		g_fused_workers = workers
		got := fka_eval(prog, false)
		assert got == one, 'on ${workers}: the answer differs from one worker\'s with the switch off'
		assert g_fs_kept_arena_live == 0
	}
}
