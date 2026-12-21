module main

import os
import testenv
import time

// sync_live_test.v — THE LIVE LANE for `cx-platform/sync`'s executing half
// (spec/03-approved/platform/sync.md §10, §3.1, §3.5, §4.7, §5.2; #1434,
// RULED: SYNC-2, SYNC-4, SYNC-9).
//
// Named in the spec (§10) so the round trips that cross a PROCESS boundary
// are a named landing rather than a gap. The corpus grades every decision
// hermetically and the engine's order in one process (sync.cxd's
// sync-l55-004, 008-014); what this file adds is the RESTART: each step below
// is its own `cx` process over one file:// store and journal, so a run can
// only know where the last one stopped by reading the watermark back off its
// stream — the persistence §2.4 and I-1 promise, and §4.7's table.
//
//   1. run one over the seeded order book: three creates, cursor 09:25;
//   2. a NEW process changes o-2 at the source and runs: it starts from the
//      committed 09:25 (never from the start), emits one change, commits 09:55;
//   3. a new process pauses the source; 4. a new process's run is refused
//      CXER6414 — a restart does not un-pause a source (§4.7);
//   5. a new process resumes and runs from the cursor the pause held;
//   6. a new process reads the audit stream back: one record per run, the
//      refusal included (§4.4), and the watermark stream's entries.
//
// No port and no socket: the source is the orders-db package's own kind=db
// gateway over a sqlite file, its URL sealed behind the credential handle
// (reference/connectors/orders-db/mock/orders-host.cx builds the host).
// Skipped when the cx binary is not built.

// sync_root is the repo root, whichever directory the runner started from:
// `v tests/sync_live_test.v` runs from `vcx/`.
fn sync_root() string {
	mut d := os.abs_path('.')
	if os.base(d) == 'vcx' {
		d = os.dir(d)
	}
	return d
}

// sync_pkg_root — the tree the reference package is in: this repository's
// own root, or the pinned checkout under the front door (RULED: RS-12), which
// runs this file from cx-private's root.
fn sync_pkg_root() string {
	if os.is_dir(os.join_path(sync_root(), 'reference', 'connectors', 'orders-db')) {
		return sync_root()
	}
	return os.join_path(sync_root(), 'deps', 'cx-platform-connector')
}

// sync_cx is the RELEASE binary this tree's own build produced (#1682): the
// `cx` beside the `cx-dev` testenv resolves from its own @VMODROOT.
fn sync_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

const sync_driver = "[?lib 'cx-platform/sync']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib 'cx-stdlib/env']
[?lib 'cx-stdlib/path']
[?lib './reference/connectors/orders-db/mock/orders-host.cx' as=oh]
[?let [= \$argv [\$env:argv]]
      [= \$dir [\$nth \$argv 2]]
      [= \$step [\$nth \$argv 3]]
      [= \$url [\$concat 'sqlite://' [\$path:join \$dir 'orders.db']]]
      [= \$seed [?if [= \$step 'run1'] [then [\$oh:seed \$url]] [else null]]]
      [= \$ch [?if [= \$step 'change-run'] [then [\$oh:change \$url 'o-2' '13.00' '2026-09-13T10:00:00Z']] [else null]]]
      [= \$h [\$oh:host './reference/connectors/orders-db' \$dir \$url [\$concat 'file://' [\$path:join \$dir 'store']] [grants]]]
      [= \$s [\$sync:open \$h 'orders-db/order-store' {stream: 'orders-db/orders'}]]
      [= \$j [\$first [?for [in \$x \$h/journal] [yield \$x]]]]
      [= \$out [?if [or [= \$step 'run1'] [or [= \$step 'change-run'] [= \$step 'blocked']]] [then ([\$sync:run \$s])]
               [else [?if [= \$step 'pause'] [then ([\$sync:pause \$s])]
                 [else [?if [= \$step 'resume-run'] [then ([\$sync:resume \$s], [\$sync:run \$s])]
                   [else ([?for [in \$a [\$audit:query {module: 'sync'}]/audit] [in \$c \$a/detail/capture-run]
                            [yield [record decision=\$a@decision run=[\$string \$c@run]]]],
                          [entries [\$count [?to-sequence [\$journal:since \$j 1 [\$string \$s@stream]]]]])]]]]]]]
      [= \$cl [\$sync:close \$s]]
  [live step=\$step
    [?splice [?for [in \$o \$out]
      [yield [?match \$o
        [case [err] [refused code=[\$string \$o@code]]]
        [case [run] [run id=[\$string \$o@id] status=\$o@status seq=\$o@seq
                         before=[\$string [?for [in \$x \$o@cursor-before] [yield \$x]]]
                         after=[\$string [?for [in \$x \$o@cursor-after] [yield \$x]]]
                         create=[\$first [?for [in \$k \$o/counts] [yield \$k]]]@create
                         change=[\$first [?for [in \$k \$o/counts] [yield \$k]]]@change]]
        [case [sync-status] [status state=\$o@state cursor=[\$string \$o@cursor]]]
        [else \$o]]]]]]]
"

fn sync_step(driver string, dir string, step string) string {
	cmd := 'cd ${sync_pkg_root()} && ${sync_cx()} --allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net ${driver} ${dir} ${step} 2>&1'
	res := os.execute(cmd)
	return res.output
}

fn test_sync_restarts_read_the_committed_watermark_back() {
	if !os.exists(sync_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-sync-live-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	driver := os.join_path(dir, 'sync_live.cx')
	os.write_file(driver, sync_driver) or { panic(err) }

	// §3.1 — run one over the seeded book: three creates, max(updated_at) − 5m.
	one := sync_step(driver, dir, 'run1')
	assert one.contains("[run id=r-1 status=:complete seq=1 before='' after='2026-09-13T09:25:00Z' create=3 change=0]"),
		'run one did not capture the seeded book:\n${one}'

	// §4.7 row 1 — a NEW process starts from the committed cursor, never from
	// the start: only o-2's change is emitted, and the cursor moves to 09:55.
	two := sync_step(driver, dir, 'change-run')
	assert two.contains("[run id=r-2 status=:complete seq=2 before='2026-09-13T09:25:00Z' after='2026-09-13T09:55:00Z' create=0 change=1]"),
		'the second process did not resume from the committed watermark:\n${two}'

	// §5.2, §4.7 — a pause is persisted; a restart does not un-pause a source.
	paused := sync_step(driver, dir, 'pause')
	assert paused.contains("[status state=:paused cursor='2026-09-13T09:55:00Z']"), 'pause did not hold the cursor:\n${paused}'
	blocked := sync_step(driver, dir, 'blocked')
	assert blocked.contains("[refused code=cx-err:CXER6414]"), 'a paused source ran after a restart:\n${blocked}'

	// resume, in a new process, runs from the cursor the pause held.
	resumed := sync_step(driver, dir, 'resume-run')
	assert resumed.contains("[status state=:running cursor='2026-09-13T09:55:00Z']"), 'resume did not admit the source:\n${resumed}'
	assert resumed.contains("[run id=r-3 status=:complete seq=3 before='2026-09-13T09:55:00Z' after='2026-09-13T09:55:00Z' create=0 change=0]"),
		'the resumed run did not start from the held cursor:\n${resumed}'

	// §4.4 — one audit record per run across every process, the refusal
	// included; the watermark stream holds every commit: three runs, the pause
	// and the resume.
	audit := sync_step(driver, dir, 'audit')
	for want in ["[record decision=:announced run=r-1]", "[record decision=:announced run=r-2]",
		"[record decision=:refused run=r-3]", "[record decision=:announced run=r-3]", '[entries 5]'] {
		assert audit.contains(want), 'the audit stream read back lacks ${want}:\n${audit}'
	}
}

// ── the binary the lane grades (#1682, RULED: CXF-8) ─────────────────────
fn test_the_sync_lane_runs_this_trees_release_build() {
	want := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.exists(want) {
		eprintln('SKIP: cx binary not built')
		return
	}
	assert sync_cx() == want, 'the lane would run ${sync_cx()}, not this tree\'s release build ${want}'
}
