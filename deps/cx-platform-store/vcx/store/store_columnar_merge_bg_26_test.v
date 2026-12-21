module store

import cx
import os
import time
import sync.stdatomic

// cx-platform-store#26: a put-docs commit on a local columnar table merges its
// refs levels on a worker, off the commit (store_columnar_merge_bg.v). The
// merge was the commit's longest leg (store_columnar_level_merge 1,250 of
// put-docs' 6,391 main-thread samples, w26 2M on box-2, store 8d7c298). The
// commit that finds a merge due leaves the levels as they are and starts the
// merge as a job; commits while it runs push their levels above it; the first
// commit that finds it done names the merged level in place of the levels it
// joined. Every row reads at every step, and a close leaves only the files the
// manifest names.
// Gated on -d cxstore_columnar like store_columnar_test.v.

const mb26_rows = 200

fn mb26_rm(path string) {
	dir := os.dir(path)
	base := os.base(path)
	for e in os.ls(dir) or { []string{} } {
		if e == base || e.starts_with(base + '.') {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
}

fn mb26_is_err(n cx.Node) bool {
	return n.is_element() && n.element().name == 'err'
}

fn mb26_row(i int) cx.Node {
	t := '[row id=\'${i}\' [customer \'c${i % 9973}\'] [total \'${(i * 37) % 100000}.${i % 100}\'] [status \'paid\']]'
	d := cx.parse(t) or { panic('parse ${t}') }
	return d.elements[0]
}

fn mb26_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << mb26_row(i)
		names << cx.mk_string('orders/${i}')
	}
	opts := cx.mk_map([sw_kv('aliases', store_seq(names))])
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs), opts]) or {
		panic('put-docs')
	}
	assert !mb26_is_err(r), 'put-docs refused: ${r}'
}

fn mb26_reads(h cx.Node, i int) {
	key := store_stdlib_builtin_inner('store-get-alias', [h, store_str('orders/${i}')]) or {
		panic('alias')
	}
	assert !mb26_is_err(key), 'alias orders/${i}: ${key}'
	txt := store_arg_str(store_stdlib_builtin_inner('store-get-doc-text', [h, key]) or {
		panic('get')
	}) or { '' }
	assert txt.contains("[customer 'c${i % 9973}']") || txt.contains('[customer c${i % 9973}]'), 'row ${i}: ${txt}'
}

fn mb26_job_wait(ms &MemStore) {
	for stdatomic.load_u64(&ms.col.merge.done) == 0 {
		time.sleep(time.millisecond)
	}
}

fn test_a_put_docs_commit_merges_its_levels_on_a_worker_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_mb26_${os.getpid()}.parquet')
		mb26_rm(path)
		defer {
			mb26_rm(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !mb26_is_err(h), 'open: ${h}'
		mut ms, _, ok := store_get_open(h)
		assert ok
		// these levels are small: every group goes to the worker here
		ms.col.merge_bg_min = 0
		mut b := 0
		// (a) batches until a commit finds a merge due: it leaves a job, and
		// the stack still holds every level the job joins
		for ms.col.merge == unsafe { nil } {
			assert b < 12, 'no merge job after ${b} batches'
			mb26_put(h, b * mb26_rows, mb26_rows)
			b++
		}
		job := ms.col.merge
		assert job.k >= cold_group_fanin
		assert ms.cold.names[job.at..job.at + job.k] == job.names[job.at..job.at + job.k]
		assert store_columnar_merge_group(ms.cold.levels.map(it.size()), store_cold_cap(ms)) == job.k
		for i in [0, b * mb26_rows - 1] {
			mb26_reads(h, i)
		}
		// (b) commits while the job runs push their levels above it: no
		// second job, no splice, every row reads
		mb26_job_wait(ms) // the job is done, but held unseen for (b)
		mut depth := ms.cold.levels.len
		ms.col.merge_hold = true
		for _ in 0 .. 2 {
			mb26_put(h, b * mb26_rows, mb26_rows)
			b++
			assert ms.col.merge == job, 'a commit started a second job or took a held one'
			assert ms.cold.levels.len == depth + 1
			depth = ms.cold.levels.len
			mb26_reads(h, b * mb26_rows - 1)
			mb26_reads(h, 0)
		}
		// (c) the next commit finds it done: the merged level stands where
		// the levels it joined stood, and the manifest names it
		ms.col.merge_hold = false
		merged := job.path
		mb26_put(h, b * mb26_rows, mb26_rows)
		b++
		assert ms.col.merge != job
		assert os.base(merged) in ms.cold.names
		// the job's k levels became one, and this commit pushed one
		assert ms.cold.levels.len <= depth - job.k + 2
		for i in [0, mb26_rows, b * mb26_rows - 1, (b * mb26_rows) / 2] {
			mb26_reads(h, i)
		}
		// (d) more batches, then close: a job still in flight is joined and
		// its file goes; every level file left is one the manifest names
		for _ in 0 .. 8 {
			mb26_put(h, b * mb26_rows, mb26_rows)
			b++
		}
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		man := os.read_file(path + store_columnar_manifest_suffix) or { panic('manifest') }
		mut named := []string{}
		for line in man.split_into_lines() {
			if line.starts_with('L\t') {
				named << line.all_after_last('\t')
			}
		}
		for e in os.ls(os.dir(path)) or { []string{} } {
			k := store_columnar_file_kind(os.base(path), e)
			assert k != 'tmp', 'a temp file stayed: ${e}'
			if k == 'level' {
				assert e in named, 'a level file the manifest does not name stayed: ${e}'
			}
		}
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !mb26_is_err(h2), 'reopen: ${h2}'
		for i := 0; i < b * mb26_rows; i += 97 {
			mb26_reads(h2, i)
		}
		mb26_reads(h2, b * mb26_rows - 1)
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

// a group too small for a worker to pay off (fewer records than
// col_merge_bg_min) merges on the commit as before: forty small put-docs
// commits start no job, and the levels stay geometric (store.md §8 Reads; the
// bound store_columnar_test.v's resident-state test reads)
fn test_a_small_group_merges_on_the_commit_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_mb26s_${os.getpid()}.parquet')
		mb26_rm(path)
		defer {
			mb26_rm(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !mb26_is_err(h), 'open: ${h}'
		mut ms, _, ok := store_get_open(h)
		assert ok
		assert ms.col.merge_bg_min == col_merge_bg_min
		assert 40 * 25 * 2 < col_merge_bg_min
		for b in 0 .. 40 {
			mb26_put(h, b * 25, 25)
			assert ms.col.merge == unsafe { nil }, 'commit ${b} left a job for a small group'
		}
		assert ms.cold.levels.len <= 6, 'the levels merge geometrically: ${ms.cold.levels.len} for 40 commits'
		mb26_reads(h, 0)
		mb26_reads(h, 999)
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
	}
}
