module code

import os

// fused_find_sweep_test.v — cx-core-code#309 piece 88 (find_sweep; TPC-H q13, cx build --native):
// q13's [where [not [?let [= $ps [$str:split-limit $o.o_comment "special" 1]] [and [= [$count $ps]
// 2] [$contains [$nth $ps 2] "requests"]]]]] read each of 1.5 million comments as a text and
// searched it alone (sf_tree_text -> sf_text_then -> sf_find: a memchr call for each pivot byte of
// the row and one more to its end) — memchr 237, sf_find 84, memcmp / sf_text_then / sf_tree_text
// ~48 samples of q13's query window (cell box-p-cea34, cx build --native, box-p arm64), the largest
// part of its scan. A utf8 column's texts lie end to end in one buffer (its offsets between): the
// field's one text test (or its [not]) is answered for the selection by one sweep of that buffer
// (sf_find_sweep) — memchr runs across rows, a hit is placed in its row by the offsets, a hit that
// crosses into the next row is none of either's, and a row's first occurrence is the first hit in
// it — the pivot byte the literal's rarest in the buffer itself. Every row's keep is sf_tree_text's;
// g_sf_find_sweeps counts the sweeps, g_sf_find_sweep_off (CX_FUSED_FIND_SWEEP=0): a row at a time.

fn ffs_text(x0 u64, n int, words []string) (string, u64) {
	mut x := x0
	mut parts := []string{}
	for _ in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		parts << words[int((x >> 33) % u64(words.len))]
	}
	// no separator at times: words run together (a literal across two words)
	sep := if (x >> 40) % 3 == 0 { '' } else { ' ' }
	return parts.join(sep), x
}

// ffs_buf lays texts end to end as a utf8 column does: offsets (len + 1) and the bytes
fn ffs_buf(texts []string) ([]i32, []u8) {
	mut offs := []i32{cap: texts.len + 1}
	mut bytes := []u8{}
	offs << 0
	for t in texts {
		bytes << t.bytes()
		offs << i32(bytes.len)
	}
	bytes << u8(0) // a buffer of no texts still has an address
	return offs, bytes
}

fn test_the_sweep_keeps_the_rows_the_per_row_tree_keeps() {
	words := ['special', 'requests', 'spec', 'ial', 'requ', 'ests', 'pending', 'deposits', 'p', 's',
		'', 'specialrequests', 'packages', 'sp', 'eci', 'al']
	leaves := [
		&SfTree{
			kind: 4
			op:   3
			s:    'special'
			s2:   'requests'
		},
		&SfTree{
			kind: 4
			op:   0
			s:    'requests'
		},
		&SfTree{
			kind: 4
			op:   3
			s:    'sp'
			s2:   ''
		},
		&SfTree{
			kind: 4
			op:   0
			s:    's'
		},
		&SfTree{
			kind: 4
			op:   3
			s:    'ial'
			s2:   'al'
		},
	]
	mut trees := []&SfTree{}
	for lf in leaves {
		trees << lf
		trees << &SfTree{
			kind: 3
			kids: [lf]
		}
	}
	mut x := u64(309088)
	mut swept := 0
	for round in 0 .. 400 {
		nrows := round % 37
		mut texts := []string{cap: nrows}
		for _ in 0 .. nrows {
			t, x1 := ffs_text(x, int(x % 5), words)
			x = x1
			texts << t
		}
		offs, bytes := ffs_buf(texts)
		for t in trees {
			assert sf_sweep_tree(t), 'a text test or its [not] is swept'
			// every row, then a subset in order (every row whose bit is set)
			for sub in [false, true] {
				mut sel := []int{}
				for i in 0 .. nrows {
					if !sub || (x >> u64(i % 60)) & 1 == 1 {
						sel << i
					}
				}
				mut want := []int{}
				for i in sel {
					if sf_tree_text(t, texts[i]) {
						want << i
					}
				}
				mut ps := sel.clone()
				ps << 0 // room past the end is never read
				before := g_sf_find_sweeps
				m := sf_find_sweep(t, unsafe { &i32(offs.data) }, unsafe { &u8(bytes.data) },
					unsafe { &int(ps.data) }, sel.len, !sub)
				assert g_sf_find_sweeps == before + 1
				got := ps[..m]
				assert got == want, 'tree ${t.kind}/${t.op} `${t.s}` `${t.s2}` over ${texts} (sub ${sub}, sel ${sel}): kept ${got}, the per-row tree keeps ${want}'
				swept++
			}
		}
	}
	assert swept > 0
	// a tree that is not one text test: the rows at a time
	assert !sf_sweep_tree(&SfTree{
		kind: 1
		kids: [leaves[0], leaves[1]]
	})
	assert !sf_sweep_tree(&SfTree{
		kind: 4
		op:   1
		s:    'spec'
	})
}

// ffs_csv: q13's comments, each led by its row's own number (`n<row> `, no literal the tests
// look for), so no two rows hold one text and the column leaves its dictionary in every chunk of
// every load range (cx-core-code#270 R1: random comments of 3 to 9 of 13 words repeat often
// enough that a dictionary of them pays, and the sweep reads utf8)
fn ffs_csv(rows int) string {
	words := ['special', 'requests', 'spec', 'ial', 'pending', 'deposits', 'packages', 'express',
		'carefully', 'final', 'sp', 'requests.', 'specially']
	mut sb := []string{cap: rows + 1}
	sb << 'k,c'
	mut x := u64(309089)
	for i in 0 .. rows {
		t, x1 := ffs_text(x, 3 + int(x % 7), words)
		x = x1
		sb << '${(x >> 20) % 5000 + 1},n${i} ${t}'
	}
	return sb.join('\n') + '\n'
}

fn ffs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_q13s_selection_answers_the_walkers_bytes_swept() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-find-sweep-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sf_find_sweep_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, ffs_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], c: \$r.c}]]]\n"
	q13 := '[not [?let [= \$ps [\$str:split-limit \$x.c "special" 1]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "requests"]]]]'
	progs := {
		// q13's $per, read in key order
		'q13':      '[?to-array [?for [in \$x \$o] [where ${q13}] [group-by \$x.k] [order-by \$key] [yield (\$key, \$count)]]]'
		// a [where] on another field first: the text test sweeps a subset of the rows
		'subset':   '[?to-array [?for [in \$x \$o] [where [> \$x.k 2500]] [where ${q13}] [group-by \$x.k] [order-by \$key] [yield (\$key, \$count)]]]'
		'contains': '[?to-array [?for [in \$x \$o] [where [\$contains \$x.c "requests"]] [group-by \$x.k] [order-by \$key] [yield (\$key, \$count)]]]'
	}
	for name, body in progs {
		prog := head + '  ' + body + ']'
		walk := ffs_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_sf_find_sweeps
			fused := ffs_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
			assert g_sf_find_sweeps > before, '${name} on ${workers}: no sweep'
		}
		g_sf_find_sweep_off = true
		g_fused_workers = 4
		before := g_sf_find_sweeps
		off := ffs_eval(prog, false)
		g_sf_find_sweep_off = false
		assert walk == off, '${name} off: the answer ${off.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_sf_find_sweeps == before, '${name} off: a sweep ran'
	}
}
