module store

// cx-platform-store#151 piece P1 (jrn-flushcount): the device flushes a journal
// append makes, read by file (cxstore.sync_by_file_begin / _end). store.md
// §10.1: a `full` commit's bytes are on media when it returns — one device
// flush on the commit path, on the active log; a `none` commit makes none; and
// a background job (a refs checkpoint) makes at most one device flush whatever
// the number of files it writes ("One device flush per background job").
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn pfc_append(j cx.Node, i int, level string) {
	id := 'r-${i}'
	ev := (cx.parse("[delta op=:create identity=\"${id}\" [record [id \"${id}\"] [name 'Account x'] [email 'u@example.test']]]") or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([
		cx.mk_entry('stream', cx.mk_string('t/x')),
		cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string(level)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append none') }
	if is_err_value(r) {
		panic(render_canonical(r))
	}
}

fn pfc_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('tenant-1')]) or { panic('open') }
}

// pfc_sum — the flushes of `kind` ('full', 'barrier', 'fsync') on the file
// classes that contain `part`
fn pfc_sum(m map[string]int, kind string, part string) int {
	mut n := 0
	for k, v in m {
		if k.starts_with(kind + ' ') && k.contains(part) {
			n += v
		}
	}
	return n
}

fn pfc_show(m map[string]int) string {
	mut ks := m.keys()
	ks.sort()
	return ks.map('${it}=${m[it]}').join(', ')
}

fn test_a_full_commit_makes_one_device_flush_on_the_active_log_151() {
	$if !macos && !linux {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'pfc151-a-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := pfc_open(root)
	for i in 0 .. 50 {
		pfc_append(j, i, 'none')
	}
	cxstore.sync_by_file_begin()
	for i in 50 .. 249 {
		pfc_append(j, i, 'none')
	}
	none_m := cxstore.sync_by_file_end()
	cxstore.sync_by_file_begin()
	pfc_append(j, 249, 'full')
	full_m := cxstore.sync_by_file_end()
	journal_stdlib_builtin('journal-close', [j]) or {}
	// 199 `none` appends: no device flush and no fsync on the active log
	assert pfc_sum(none_m, 'full', 'cxpack-active') == 0, pfc_show(none_m)
	assert pfc_sum(none_m, 'fsync', 'cxpack-active') == 0, pfc_show(none_m)
	// one `full` append: exactly one device flush, on the active log
	$if macos {
		assert pfc_sum(full_m, 'full', 'cxpack-active') == 1, pfc_show(full_m)
		assert pfc_sum(full_m, 'full', '') == 1, pfc_show(full_m)
	} $else {
		assert pfc_sum(full_m, 'fsync', 'cxpack-active') == 1, pfc_show(full_m)
	}
}

fn test_a_refs_checkpoint_makes_at_most_one_device_flush_151() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'pfc151-b-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := pfc_open(root)
	cxstore.sync_by_file_begin()
	// at `barrier` (#151 P1: a `none` store's checkpoint makes no flush at all,
	// so its count is read where the job still hands its files to the device)
	for i in 0 .. 2000 {
		pfc_append(j, i, 'barrier')
	}
	// the close joins any checkpoint still in flight
	journal_stdlib_builtin('journal-close', [j]) or {}
	m := cxstore.sync_by_file_end()
	// each checkpoint writes one manifest temp; 2,000 appends make several
	ckpts := pfc_sum(m, 'fsync', 'cxpack-manifest.tmp.ckpt') +
		pfc_sum(m, 'full', 'cxpack-manifest.tmp.ckpt')
	assert ckpts > 0, pfc_show(m)
	// at most one device flush per checkpoint job, however many files it wrote
	assert pfc_sum(m, 'barrier', '.ckpt.') + pfc_sum(m, 'full', '.ckpt.') <= ckpts, pfc_show(m)
	// and no F_FULLFSYNC anywhere: no commit asked `full`
	assert pfc_sum(m, 'full', '') == 0, pfc_show(m)
	println('P1 151: 2,000 barrier appends -> ${ckpts} checkpoints; ${pfc_show(m)}')
}


// pfc_level_row — 6,000 appends in pages of 200: 199 `none` and the page's last
// at `level`; the journal closed (its background jobs joined) before the count
fn pfc_level_row(level string) (map[string]int, u64, u64) {
	return pfc_page_row(level, 200, 6000)
}

// pfc_page_row — `n` appends in pages of `page`: the page's last at `level`,
// the others `none`; the journal closed (its background jobs joined) before
// the count. Also returns how many deferred `full` flushes of the row's
// background jobs a later device flush covered (cxstore.sync_count_covered)
// and how many the job made itself (sync_count_owned). A checkpoint job starts
// on the first group-commit batch after it is due and the job before it has
// ended; when that batch flushed `full` (ms.lead_full) the job waits up to
// g_ckpt_cover_ms for the leader's next log F_FULLFSYNC to cover its last file
// (cx-private#2037 P33X, store_ckpt_defer_ms): it hands that file to the device
// with a plain fsync and makes no F_FULLFSYNC of its own (cx-platform-store#166).
fn pfc_page_row(level string, page int, n int) (map[string]int, u64, u64) {
	root := os.join_path(os.temp_dir(), 'pfc151-l-${level}-${page}-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := pfc_open(root)
	c0 := cxstore.sync_count_covered()
	o0 := cxstore.sync_count_owned()
	cxstore.sync_by_file_begin()
	for i in 0 .. n {
		pfc_append(j, i, if i % page == page - 1 { level } else { 'none' })
	}
	journal_stdlib_builtin('journal-close', [j]) or {}
	m := cxstore.sync_by_file_end()
	return m, cxstore.sync_count_covered() - c0, cxstore.sync_count_owned() - o0
}

// pfc_full_ckpt_rule — a `full` row's checkpoint jobs: each one's last file is
// on media when the job adopts it, made so by ONE device flush — its own
// F_FULLFSYNC, or a commit's F_FULLFSYNC of the active log that began after
// the file was handed to the device (covered) — and no job makes a second
// one. The commits' own device flushes stay one a `full` commit (`actives`).
fn pfc_full_ckpt_rule(m map[string]int, covered u64, actives int) {
	ckpts := pfc_sum(m, 'fsync', 'cxpack-manifest.tmp.ckpt')
	assert ckpts > 0, pfc_show(m)
	full_ck := pfc_sum(m, 'full', '.ckpt.')
	assert full_ck + int(covered) == ckpts, 'full ${full_ck} + covered ${covered} != ${ckpts} jobs; ${pfc_show(m)}'
	assert pfc_sum(m, 'full', 'cxpack-active') == actives, pfc_show(m)
}

// P1 re-cut (design-store151a ADDENDUM 2): no background job (a seal, a
// checkpoint, a lineage merge, the next log's spare) makes a device flush the
// row did not ask for — a job flushes at the strongest level its store's
// commits asked since the last job, not `full` always. The bar: F_FULLFSYNC in
// the all-`none` row = 0, in the `barrier` row = 0, in the `full` row = one a
// page (30).
fn test_background_jobs_flush_at_the_level_the_commits_asked_151() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	none_m, _, _ := pfc_level_row('none')
	barrier_m, _, _ := pfc_level_row('barrier')
	full_m, full_cov, full_own := pfc_level_row('full')
	println('P1 151 none: ${pfc_show(none_m)}')
	println('P1 151 barrier: ${pfc_show(barrier_m)}')
	println('P1 151 full: ${pfc_show(full_m)} (covered ${full_cov}, owned ${full_own})')
	assert pfc_sum(none_m, 'full', '') == 0, pfc_show(none_m)
	assert pfc_sum(barrier_m, 'full', '') == 0, pfc_show(barrier_m)
	assert pfc_sum(barrier_m, 'barrier', 'cxpack-active') == 30, pfc_show(barrier_m)
	// a store whose commits ask `full` is unchanged: one device flush a
	// checkpoint job (its last file), its own or a commit's that covers it.
	// Which one is load's choice: a job starts on the first batch after the
	// job before it ended, and only one that starts on a page's `full` batch
	// waits to be covered (cx-platform-store#166)
	pfc_full_ckpt_rule(full_m, full_cov, 30)
}

// cx-platform-store#166: the covered path read on purpose, not by load. Every
// commit of this row asks `full`, so every checkpoint job starts on a `full`
// batch and waits for the next one to cover its last file; the cover wait is
// raised past any stop a loaded box puts between two appends. Every job but
// the last (the close hurries it) is covered: its last file gets a plain
// fsync and no F_FULLFSYNC of its own — still one device flush a job.
fn test_a_covered_checkpoint_counts_the_commit_flush_that_covered_it_166() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); a laned row writes no documents, so no checkpoint job runs
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	old := g_ckpt_cover_ms
	g_ckpt_cover_ms = 30000
	defer {
		g_ckpt_cover_ms = old
	}
	m, covered, owned := pfc_page_row('full', 1, 2000)
	println('P1 166 all-full, cover 30 s: ${pfc_show(m)} (covered ${covered}, owned ${owned})')
	assert covered > 0, 'covered 0, owned ${owned}; ${pfc_show(m)}'
	pfc_full_ckpt_rule(m, covered, 2000)
}

// The laned twin of the case above (store#151 P10, RULED: JRNRUN-1; NOTE
// design-store151c 15:29): BGFL-1 is a guarantee the DEFAULT path keeps — with
// the run lane on, a `full` commit is still exactly one device flush on the
// active log, an all-`none` or `barrier` row none at all, and a background job
// (a run seal, a checkpoint, a log rotation) flushes at the level the commits
// asked, never `full` on its own.
fn test_background_jobs_flush_at_the_level_the_commits_asked_laned_151() {
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	// cx-platform-store#154 P19b: a row whose background run seal left >= one
	// seal's worth of sealed runs in the log ends in a close seal, a seal job
	// at the commits' level: its fresh log makes one flush at that level
	// beside the commits' 30 (its .tmp, manifest and pack: one each)
	c0 := g_jrun_close_seals
	none_m, _, _ := pfc_level_row('none')
	c1 := g_jrun_close_seals
	barrier_m, _, _ := pfc_level_row('barrier')
	c2 := g_jrun_close_seals
	full_m, full_cov, full_own := pfc_level_row('full')
	c3 := g_jrun_close_seals
	println('P10 151 laned none: ${pfc_show(none_m)} (close seals ${c1 - c0})')
	println('P10 151 laned barrier: ${pfc_show(barrier_m)} (close seals ${c2 - c1})')
	println('P10 151 laned full: ${pfc_show(full_m)} (covered ${full_cov}, owned ${full_own}, close seals ${c3 - c2})')
	assert pfc_sum(none_m, 'full', '') == 0, pfc_show(none_m)
	assert pfc_sum(barrier_m, 'full', '') == 0, pfc_show(barrier_m)
	// the active log itself (exact name) and its rotation temp
	assert barrier_m['barrier .cxpack-active'] == 30 + int(c2 - c1), pfc_show(barrier_m)
	assert pfc_sum(barrier_m, 'barrier', 'cxpack-active') == 30 + 2 * int(c2 - c1), pfc_show(barrier_m)
	assert full_m['full .cxpack-active'] == 30 + int(c3 - c2), pfc_show(full_m)
	assert pfc_sum(full_m, 'full', 'cxpack-active') == 30 + 2 * int(c3 - c2), pfc_show(full_m)
	// a checkpoint job of a `full` store: one device flush a job (its last file),
	// its own or a commit's that covers it (cx-platform-store#166, as the
	// classic case's pfc_full_ckpt_rule; a laned row may run no checkpoint job)
	full_ckpts := pfc_sum(full_m, 'fsync', 'cxpack-manifest.tmp.ckpt')
	assert pfc_sum(full_m, 'full', '.ckpt.') + int(full_cov) == full_ckpts, 'full ${pfc_sum(full_m,
		'full', '.ckpt.')} + covered ${full_cov} != ${full_ckpts} jobs; ${pfc_show(full_m)}'
}
