module main

import os
import time
import strings
import crypto.sha256
import fixtures

// I2 extraction-gate CLI lane — the second half of the Ring-0 byte-for-byte
// gate (partition spec §7): drives the MONOLITH `cx` and the `data`-profile
// `cx` over every Ring-0-tagged conformance case through their SHARED
// surface, and requires stdout, stderr, and exit code identical per
// invocation.
//
// The shared surface is the verb set (canonical/hash/eq/diff/validate) plus
// the EXPLICIT `--from=` convert pipeline. The bare `cx FILE` surface is
// deliberately NOT compared: on the monolith it is the run surface
// (evaluates), on the data profile it is the data reading (parses inert) —
// a ruled profile difference, not drift (partition spec §4).
//
// Usage: extraction_gate_cli <monolith cx> <data-profile cx> [corpus dir]

struct Diverge {
	suite string
	cid   string
	argv  string
	what  string
	// idx — the comparison's GLOBAL work index, i.e. its line in the verdict
	// transcript (#1590). A divergence names its transcript position so a
	// sharded red and a serial red can be shown to be the SAME red: same case
	// id, same argv, same line. `-1` for the profile-refusal rows, which are
	// outside the transcript.
	idx int = -1
}

struct Gate {
mut:
	mono    string
	data    string
	tmp     string
	n_inv   int
	divergs []Diverge
	suite   string
	cid     string
	// VERDICT TRANSCRIPT (RULED: VC-29). The ABI lane has always been provable
	// byte-for-byte — its two transcripts are `cmp`d and the hash recorded.
	// THIS lane, the expensive one (10,579 invocation pairs, 91% of the
	// extraction gate's wall clock), reported only counts and an exit code. So
	// a refactor of it could not be shown verdict-identical: dropping a
	// comparison, reordering one, or comparing less would all still print OK
	// with the same count. That is not an acceptable basis for changing the
	// lane that certifies `libcx-core == libcx`.
	//
	// One line per invocation pair, in encounter order: case identity, argv,
	// the agreed rc, and content hashes of both streams. The digest of the
	// whole thing prints in the OK line on EVERY run, so a change shows up in
	// the gate log with nobody opting in.
	tx []TxLine
	// PROCESS SHARDING (RULED: VC-32). Threads are unavailable here: a bounded
	// worker pool deadlocked vgc's stop-the-world, because a thread parked in a
	// blocking read never reaches a safepoint (#973). Separate PROCESSES have
	// separate heaps and no shared collector, so the same parallelism is
	// available without that hazard.
	//
	// Every shard walks the corpus identically and advances `widx` on every
	// comparison — including ones it will not run — so a work item's global
	// index is the same in all shards and the parent can restore exact serial
	// order. `active` is what gates execution; a shard owns a whole CASE, never
	// part of one, so the fixture files a case writes are written by exactly one
	// shard.
	widx   int
	active bool = true
}

// tx_line records one comparison. Scratch paths are stripped: they embed
// os.temp_dir(), which would make the digest host-specific and useless for
// comparing a before/after or one machine against another.
fn (mut g Gate) tx_line(idx int, args []string, a RunResult, b RunResult) {
	argv := args.join(' ').replace(g.tmp + '/', '').replace(g.tmp, '')
	agree := if a.rc == b.rc && a.out == b.out && a.err == b.err { '=' } else { 'DIVERGE' }
	// The index is carried ALONGSIDE the body, never inside it. The transcript
	// FILE gets `idx<TAB>body` so the parent can restore serial order; the
	// DIGEST is taken over bodies alone, in both modes, so a sharded digest and
	// a serial one are the same number for the same verdict. (Folding the index
	// into the body made the two modes disagree with each other and with the
	// recorded baseline — caught by the digest doing its job.)
	g.tx << TxLine{
		idx:  idx
		body: '${g.suite}#${g.cid}\t${argv}\t${a.rc}\t${sha256.hexhash(a.out)}\t${sha256.hexhash(a.err)}\t${agree}'
	}
}

struct RunResult {
	rc  int
	out string
	err string
	// hung — the run passed its deadline and was killed (#1912). Never a
	// flake: a cx run that does not end is a soundness failure (a livelocked
	// collector, a deadlock), so compare() reds it at once, without the retry.
	hung bool
	// signaled — the run ended on a signal it did not choose (a SIGKILL by
	// hand, a SIGSEGV, an OOM kill): a verdict about the binary, never a
	// spawn-level flake, so compare() reds it without the retry (#1913: seven
	// hung shards killed by hand on 2026-10-09 retried into "TRANSIENT flake
	// (agreed on retry)" and the step printed OK).
	signaled bool
	ms       i64
}

// run_limit_ms — the deadline of ONE spawned run (cx-private#1912).
// EXTRACTION_GATE_RUN_SECONDS, default 120: the longest case runs in under 2 s
// at load 100, so 120 s is a hang, not a slow box. Measured on gaps2's gate16
// (2026-10-09): 7 of 28 shards held the gate ~90 minutes, each on a fork child
// livelocked in a GC before exec (cx-home/v#16), and nothing named it.
// 0 turns the deadline off.
fn run_limit_ms() i64 {
	v := os.getenv('EXTRACTION_GATE_RUN_SECONDS')
	if v == '' {
		return 120_000
	}
	return i64(v.f64() * 1000)
}

// shard_limit_s — the backstop on a whole shard, in the parent (#1912).
// EXTRACTION_GATE_SHARD_SECONDS, default 1800 (a shard's whole share runs in
// 2-6 minutes at load 25-100); 0 turns it off.
fn shard_limit_s() i64 {
	v := os.getenv('EXTRACTION_GATE_SHARD_SECONDS')
	if v == '' {
		return 1800
	}
	return v.i64()
}

fn run_bin(bin string, args []string, stdin_data string, wd string) RunResult {
	mut pr := os.new_process(bin)
	pr.set_args(args)
	// Spawn in the scratch dir, never the checkout: a candidate binary that
	// MISBEHAVES can execute a side-effectful verb for real — measured
	// 2026-08-23 red-proofing against a stale three-releases-old monolith, whose bare
	// `lock` refusal probe RAN and wrote ./cx.lock into the repo root
	// (failing release-verify's tree-clean row a run later).
	// MUST be the caller's own scratch dir, not a fixed path. Fixture files are
	// written there and passed as RELATIVE names, so a wrong cwd silently
	// resolves them somewhere else. Measured while building the sharded mode: a
	// hardcoded root here, with shards writing into .../shard-N, made 271
	// comparisons read a STALE doc.cx left by an earlier run — both binaries
	// agreed on the leftover, so the gate reported OK while comparing the wrong
	// file. A green gate testing nothing.
	pr.set_work_folder(wd)
	pr.set_redirect_stdio()
	pr.run()
	if stdin_data != '' {
		pr.stdin_write(stdin_data)
	}
	os.fd_close(pr.stdio_fd[0])
	limit := run_limit_ms()
	if limit <= 0 {
		out := pr.stdout_slurp()
		errs := pr.stderr_slurp()
		pr.wait()
		return RunResult{
			rc:       pr.code
			out:      out
			err:      errs
			signaled: pr.status == .aborted
		}
	}
	// #1912: the deadline. Single-threaded on purpose (VC-32, #973: a thread
	// parked in a read never reaches a vgc safepoint), so the run is polled:
	// drain whatever either pipe holds — a child whose output fills a pipe
	// buffer must never block on us — then ask whether it ended. The 1 ms nap
	// only happens when neither pipe had data; it costs a ~10 ms cx run about
	// half a millisecond.
	sw := time.new_stopwatch()
	mut out := strings.new_builder(4096)
	mut errs := strings.new_builder(256)
	for {
		mut got := false
		for pr.is_pending(.stdout) {
			chunk := pr.stdout_read()
			if chunk == '' {
				break
			}
			out.write_string(chunk)
			got = true
		}
		for pr.is_pending(.stderr) {
			chunk := pr.stderr_read()
			if chunk == '' {
				break
			}
			errs.write_string(chunk)
			got = true
		}
		if !pr.is_alive() {
			break
		}
		if sw.elapsed().milliseconds() > limit {
			pr.signal_kill()
			pr.wait()
			return RunResult{
				rc:   -1
				out:  out.str()
				err:  errs.str()
				hung: true
				ms:   sw.elapsed().milliseconds()
			}
		}
		if !got {
			time.sleep(time.millisecond)
		}
	}
	// It ended: the rest of both pipes is readable to EOF.
	out.write_string(pr.stdout_slurp())
	errs.write_string(pr.stderr_slurp())
	pr.wait()
	return RunResult{
		rc:       pr.code
		out:      out.str()
		err:      errs.str()
		signaled: pr.status == .aborted
		ms:       sw.elapsed().milliseconds()
	}
}

// signaled_what — the divergence text of a run that ended on a signal (#1913).
fn signaled_what(side string, r RunResult) string {
	return 'KILLED (${side}): the run ended on a signal after ${r.ms} ms (status aborted); stdout ${r.out.len}B, stderr ${diverge_payload(r.err)}. A run killed by a signal is a verdict about the binary, never retried as a flake (cx-private#1913)'
}

// hung_what — the divergence text of a killed run (#1912): which binary, how
// long, and what it had written, so the red names the hang without a rerun.
fn hung_what(side string, r RunResult) string {
	limit_s := f64(run_limit_ms()) / 1000.0
	return 'HUNG (${side}): killed at the ${limit_s} s deadline (EXTRACTION_GATE_RUN_SECONDS) after ${r.ms} ms; stdout ${r.out.len}B, stderr ${diverge_payload(r.err)}. A run that does not end is a soundness failure, never retried as a flake (cx-private#1912)'
}

fn (mut g Gate) compare(args []string, stdin_data string) {
	// Advance the global index in EVERY shard, then execute only if this shard
	// owns the case. Skipping the increment would desynchronise the shards'
	// indices and the merge would silently reorder the transcript.
	idx := g.widx
	g.widx++
	if !g.active {
		return
	}
	mut a := run_bin(g.mono, args, stdin_data, g.tmp)
	mut b := run_bin(g.data, args, stdin_data, g.tmp)
	g.n_inv++
	if a.hung || b.hung {
		// #1912: no transcript line (the shard is red on this divergence)
		// and no retry — another 120 s on a livelock proves nothing.
		side := if a.hung && b.hung {
			'monolith and data-profile'
		} else if a.hung {
			'monolith'
		} else {
			'data-profile'
		}
		g.divergs << Diverge{
			suite: g.suite
			cid:   g.cid
			argv:  args.join(' ')
			what:  hung_what(side, if a.hung { a } else { b })
			idx:   idx
		}
		return
	}
	if a.signaled || b.signaled {
		side := if a.signaled && b.signaled {
			'monolith and data-profile'
		} else if a.signaled {
			'monolith'
		} else {
			'data-profile'
		}
		g.divergs << Diverge{
			suite: g.suite
			cid:   g.cid
			argv:  args.join(' ')
			what:  signaled_what(side, if a.signaled { a } else { b })
			idx:   idx
		}
		return
	}
	g.tx_line(idx, args, a, b)
	if a.rc == b.rc && a.out == b.out && a.err == b.err {
		return
	}
	// A REAL divergence is deterministic (two fixed binaries over fixed
	// input); one that vanishes on retry is a spawn-level flake under
	// system load. Measured 2026-08-23 inside release-verify's fully
	// parallel `make test`: ONE case of 1838 diverged (rc 1, empty stdout,
	// 27 B stderr on the monolith side) and the same invocation passed
	// standalone — the gate then failed the record run with no stderr
	// content kept, so the cause needed a re-run to even guess at. Retry
	// once, loudly; report the flake without failing.
	a2 := run_bin(g.mono, args, stdin_data, g.tmp)
	b2 := run_bin(g.data, args, stdin_data, g.tmp)
	if a2.hung || b2.hung {
		side := if a2.hung { 'monolith (retry)' } else { 'data-profile (retry)' }
		r := if a2.hung { a2 } else { b2 }
		g.divergs << Diverge{
			suite: g.suite
			cid:   g.cid
			argv:  args.join(' ')
			what:  hung_what(side, r)
			idx:   idx
		}
		return
	}
	if a2.rc == b2.rc && a2.out == b2.out && a2.err == b2.err {
		eprintln('extraction_gate_cli: TRANSIENT flake (agreed on retry) ${g.suite}#${g.cid} :: ${args.join(' ')} — first run: rc ${a.rc} vs ${b.rc}, stderr A ${diverge_payload(a.err)} B ${diverge_payload(b.err)}')
		return
	}
	a = a2
	b = b2
	mut what := ''
	if a.rc != b.rc {
		what += 'rc ${a.rc}≠${b.rc} '
	}
	if a.out != b.out {
		what += 'stdout diverges (${a.out.len}B vs ${b.out.len}B) '
	}
	if a.err != b.err {
		// Lengths alone made the 27-byte failure above unguessable —
		// carry the payloads.
		what += 'stderr diverges (A ${diverge_payload(a.err)} vs B ${diverge_payload(b.err)})'
	}
	g.divergs << Diverge{
		suite: g.suite
		cid:   g.cid
		argv:  args.join(' ')
		what:  what
		idx:   idx
	}
}

// diverge_line renders one divergence for the report. The transcript position
// leads, so a reader can put a serial red and a sharded red side by side and
// see that the line number, the case and the argv agree (#1590's red-proof);
// a row outside the transcript (a profile refusal) carries no position.
fn diverge_line(d Diverge) string {
	pos := if d.idx >= 0 { 'tx#${d.idx} ' } else { '' }
	return '  ${pos}${d.suite}#${d.cid} :: cx ${d.argv} → ${d.what}'
}

// diverge_payload renders a bounded, newline-escaped view of a stream so a
// divergence report carries its evidence instead of just a byte count.
fn diverge_payload(s string) string {
	if s == '' {
		return '<empty>'
	}
	mut t := s
	if t.len > 200 {
		t = t[..200] + '…'
	}
	return '<${t.len}B: ' + t.replace('\n', '\\n') + '>'
}

// tmpfile writes into this shard's scratch dir and returns the BARE NAME, not
// the absolute path. That is deliberate and load-bearing: run_bin sets the
// child's working folder to the same scratch dir, so a relative name resolves
// identically, and no absolute path enters the child's argv.
//
// Why it matters: several `validate` diagnostics ECHO the file path they were
// given. With absolute paths, a shard's output embedded `…/shard-3/doc.cx`
// while the serial run embedded `…/doc.cx` — same verdict, different bytes, so
// the verdict digest moved for a reason that had nothing to do with the
// verdict. Measured: 6 of 10,579 lines differed, stdout hash only, every one a
// `validate` case, and both binaries agreed within each mode. Relative names
// make the digest path-independent, hence comparable across shard counts and
// across machines.
//
// Only WRITES for a case this shard owns; an inactive case still needs the name
// so argv (and therefore the global index walk) stays identical across shards,
// but writing it would have every shard racing on the same four filenames.
fn (mut g Gate) tmpfile(name string, content string) string {
	if g.active {
		path := os.join_path(g.tmp, name)
		os.write_file(path, content) or { panic('cannot write ${path}: ${err}') }
	}
	return name
}

// ── registry-derived format lists (RULED: CR-3, #1130) ─────────────────────
//
// The two binaries' help texts are NOT comparable as a whole — one describes a
// run surface the other does not have, a ruled profile difference. The
// `--from:` / `--to:` lines are: both are derived from the live codec registry
// through the shared cli.convert_text_format_names, so they must agree
// artifact-for-artifact exactly as the ABI lane's codec inventory must. This is
// the CLI-lane analogue of that record, and it is what would have caught #1126
// from this side: the monolith's derived list printed html/url (its overlay had
// them) while the data profile's hand-written prose claimed JSON it could not
// read.
//
// Deliberately OUTSIDE the verdict transcript: it is a property of the two
// binaries, not a per-case invocation, so folding it into the digest would move
// the digest for a reason unrelated to corpus coverage.
fn format_list_lines(bin string, wd string) []string {
	r := run_bin(bin, ['--help'], '', wd)
	mut out := []string{}
	for ln in r.out.split_into_lines() {
		t := ln.trim_space()
		if t.starts_with('--from:') || t.starts_with('--to:') {
			out << t
		}
	}
	return out
}

// ── the absent-verb roster (RULED: CR-7) ──────────────────────────────────
//
// ONE definition, so the count in the OK line cannot drift from the set that
// was actually probed. It used to be a literal list next to a hardcoded
// `${17}`; when CR-7 moved three verbs out, that pair would have disagreed
// silently and the gate would still have printed OK.
const absent_verbs = ['eval', 'select', 'diagram', 'code-diagram', 'table', 'scaffold',
	'demo', 'lock', 'lsp', 'store-serve', 'fabric-serve', 'store-health',
	'store-rotate-kek', 'store-mint-principal', 'store-operator', 'shell']

fn absent_verb_roster(shard_k int) []string {
	// A shard runs none of these; the parent runs them all exactly once.
	return if shard_k > 1 { []string{} } else { absent_verbs }
}

// ── shared-verb parity: fmt / lint / code-tree (RULED: CR-7, CR-9) ─────────
//
// These three JOINED the data profile's verb set, so the gate's job flips
// from "must refuse" to "must agree". One small invocation each, byte-for-
// byte across both artifacts (stdout + stderr + rc), on a source that
// exercises the property that made fmt hard: a PROGRAM document with
// comments, where the data-only formatter and the program-faithful one
// disagree. Before CR-9 this comparison would have failed on `fmt` — it is
// the regression pin for the whole cone move.
//
// Outside the verdict transcript, like check_format_lists and for the same
// reason: a property of the two binaries, not a per-case corpus invocation.
const shared_verb_probe_src = '[; a comment the lossless lane must keep ]
[?for [in \$n [\$range 1 3]]
  [yield [item [n \$n]]]]
'

fn check_shared_verbs(mono string, data string, wd string) int {
	src_name := 'shared_verb_probe.cx'
	path := os.join_path(wd, src_name)
	os.write_file(path, shared_verb_probe_src) or {
		eprintln('extraction_gate_cli: cannot write ${path}: ${err}')
		return 1
	}
	mut bad := 0
	for verb in ['fmt', 'lint', 'code-tree'] {
		a := run_bin(mono, [verb, src_name], '', wd)
		b := run_bin(data, [verb, src_name], '', wd)
		if a.rc != b.rc || a.out != b.out || a.err != b.err {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` DIVERGES between profiles (RULED: CR-7 put it in the data profile\'s verb set):')
			eprintln('  monolith:     rc ${a.rc}, stdout ${diverge_payload(a.out)}, stderr ${diverge_payload(a.err)}')
			eprintln('  data profile: rc ${b.rc}, stdout ${diverge_payload(b.out)}, stderr ${diverge_payload(b.err)}')
			bad++
			continue
		}
		// A verb that refuses identically in both would also be "identical" —
		// pin that it actually RAN.
		if a.rc != 0 {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` agreed but exited ${a.rc} on both profiles; the probe must exercise the working verb: ${a.err.trim_space()}')
			bad++
		}
	}
	// The two Ring-1 migration sweeps stay OUT of the data profile and must
	// refuse BY NAME (rc 2), never be mistaken for a FILE argument (#426).
	for flag in ['--migrate-predicates', '--collapse-lets'] {
		r := run_bin(data, ['fmt', flag, src_name], '', wd)
		if r.rc != 2 || !r.err.contains('not available in the data profile') {
			eprintln('extraction_gate_cli: FATAL — `cx fmt ${flag}` must refuse rc=2 naming the data profile on the data binary (rc=${r.rc}): ${r.err.trim_space()}')
			bad++
		}
	}
	if bad > 0 {
		return 1
	}
	println('extraction_gate_cli: shared verbs fmt/lint/code-tree byte-identical across profiles; both fmt migration sweeps refuse in the data profile')
	return 0
}

// ── `cx corpus` in both profiles (RULED: D56a) ────────────────────────────
//
// D56a moved the grading cores a DATA corpus file needs (the document, diff,
// lint, fmt and streaming-write lanes) and the verb's file-level body into
// cx-core-data's `grading` module, so the data cx grades a data corpus file
// itself and `cx corpus` means the same in both artifacts. Pinned three ways,
// outside the verdict transcript for the same reason as check_shared_verbs:
//   1. a DOCUMENT suite grades byte-identically (stdout + stderr + rc) and
//      passes — the same body over the same cores;
//   2. a suite no lane can judge (a case with no expectation) is REFUSED
//      byte-identically, rc 2 — the refusal is the shared body's too;
//   3. a suite with an `[in-code …]` case: the monolith grades it, the data
//      binary names it OTHER-LANE with the reason — never a pass, never
//      dropped — and grades the document cases with the monolith's lines.
const corpus_probe_doc = '[test-suite name=corpus-verb-probe ring=0
 [case id=cvp-001-canonical level=core
  [in-cx [#
[a   x=1]
#]]
  [out-canonical [#
[a x=1]
#]]
 ]
 [case id=cvp-002-canonical-spacing level=core
  [in-cx [#
[b  y=2 ]
#]]
  [out-canonical [#
[b y=2]
#]]
 ]
'

const corpus_probe_program_case = ' [case id=cvp-003-program level=core
  [in-cx [#
[ignored]
#]]
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
'

const corpus_probe_vacuous_case = ' [case id=cvp-004-no-expectation level=core
  [in-cx [#
[d]
#]]
 ]
'

fn check_corpus_verb(mono string, data string, wd string) int {
	files := {
		'corpus_probe_doc.cxd':     corpus_probe_doc + ']\n'
		'corpus_probe_vacuous.cxd': corpus_probe_doc + corpus_probe_vacuous_case + ']\n'
		'corpus_probe_program.cxd': corpus_probe_doc + corpus_probe_program_case + ']\n'
	}
	for name, body in files {
		os.write_file(os.join_path(wd, name), body) or {
			eprintln('extraction_gate_cli: cannot write ${name}: ${err}')
			return 1
		}
	}
	mut bad := 0
	// 1 and 2: the same bytes from both artifacts.
	for name, want_rc in {
		'corpus_probe_doc.cxd':     0
		'corpus_probe_vacuous.cxd': 2
	} {
		a := run_bin(mono, ['corpus', name], '', wd)
		b := run_bin(data, ['corpus', name], '', wd)
		if a.rc != b.rc || a.out != b.out || a.err != b.err {
			eprintln('extraction_gate_cli: FATAL — `cx corpus ${name}` DIVERGES between profiles (RULED: D56a — one body, one set of cores):')
			eprintln('  monolith:     rc ${a.rc}, stdout ${diverge_payload(a.out)}, stderr ${diverge_payload(a.err)}')
			eprintln('  data profile: rc ${b.rc}, stdout ${diverge_payload(b.out)}, stderr ${diverge_payload(b.err)}')
			bad++
			continue
		}
		if a.rc != want_rc {
			eprintln('extraction_gate_cli: FATAL — `cx corpus ${name}` agreed but exited ${a.rc} on both profiles, expected ${want_rc}: ${a.out.trim_space()} ${a.err.trim_space()}')
			bad++
		}
	}
	// 3: the program case is the one place the artifacts differ, by design.
	a := run_bin(mono, ['corpus', 'corpus_probe_program.cxd'], '', wd)
	b := run_bin(data, ['corpus', 'corpus_probe_program.cxd'], '', wd)
	mono_ok := a.rc == 0 && a.out.contains('PASS cvp-003-program')
		&& a.out.contains('corpus_probe_program.cxd: 3 passed, 0 failed, 0 skipped')
	data_ok := b.rc == 0 && b.out.contains('OTHER-LANE cvp-003-program')
		&& b.out.contains('no evaluator') && !b.out.contains('PASS cvp-003-program')
		&& b.out.contains('corpus_probe_program.cxd: 2 passed, 0 failed, 0 skipped, 1 other-lane')
	mut shared_lines := true
	for id in ['cvp-001-canonical', 'cvp-002-canonical-spacing'] {
		if !a.out.contains('PASS ${id}') || !b.out.contains('PASS ${id}') {
			shared_lines = false
		}
	}
	if !mono_ok || !data_ok || !shared_lines {
		eprintln('extraction_gate_cli: FATAL — `cx corpus` over a suite with an [in-code …] case: the monolith must grade it and the data profile must name it OTHER-LANE (no evaluator), both grading the document cases alike:')
		eprintln('  monolith:     rc ${a.rc}, stdout ${diverge_payload(a.out)}, stderr ${diverge_payload(a.err)}')
		eprintln('  data profile: rc ${b.rc}, stdout ${diverge_payload(b.out)}, stderr ${diverge_payload(b.err)}')
		bad++
	}
	if bad > 0 {
		return 1
	}
	println('extraction_gate_cli: `cx corpus` one body in both profiles — a document suite and a refused suite byte-identical, an [in-code …] case graded by the monolith and OTHER-LANE in the data profile (D56a)')
	return 0
}

// ── absent-verb refusal CLASSES (RULED: CR-7) ─────────────────────────────
//
// Refusing is not enough: the refusal must state the reason that is TRUE for
// the verb. Before CR-7 every absent verb claimed "this artifact has no
// evaluator", including three pure Ring-0 verbs — a refusal that sends the
// reader to diagnose a cause that does not exist. One representative per
// class is pinned here, both for what it MUST say and for what it must NOT.
const refusal_class_probes = [
	// verb, must-contain, must-NOT-contain
	['eval', 'has no evaluator', "not in this profile's verb set"]!,
	['scaffold', "not in this profile's verb set", 'has no evaluator']!,
	['lsp', 'the cli profile', 'has no evaluator']!,
	['store-serve', 'the platform profile carries the store/daemon plane',
		'has no evaluator']!,
]

fn check_refusal_classes(data string, wd string) int {
	mut bad := 0
	for probe in refusal_class_probes {
		verb, want, unwanted := probe[0], probe[1], probe[2]
		r := run_bin(data, [verb], '', wd)
		if r.rc != 2 {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` must refuse rc=2 (got ${r.rc})')
			bad++
			continue
		}
		if !r.err.contains(want) {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` refusal must state its REAL cause, expected to contain "${want}": ${r.err.trim_space()}')
			bad++
		}
		if r.err.contains(unwanted) {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` refusal states a cause that is FALSE for it ("${unwanted}"): ${r.err.trim_space()}')
			bad++
		}
	}
	if bad > 0 {
		return 1
	}
	println('extraction_gate_cli: absent-verb refusal classes honest — evaluator / cli / platform each state their own cause')
	return 0
}

fn check_format_lists(mono string, data string, wd string) int {
	a := format_list_lines(mono, wd)
	b := format_list_lines(data, wd)
	if a.len != 2 {
		eprintln('extraction_gate_cli: FATAL — the monolith help printed ${a.len} format-list lines, expected 2 (--from/--to). The derived list surface is gone or renamed.')
		return 1
	}
	if b.len != 2 {
		eprintln('extraction_gate_cli: FATAL — the data-profile help printed ${b.len} format-list lines, expected 2 (--from/--to). The data profile must derive its lists from the registry, not describe them in prose (#1130).')
		return 1
	}
	if a != b {
		eprintln('extraction_gate_cli: FATAL — the two profiles advertise DIFFERENT convert formats:')
		eprintln('  monolith:     ${a.join(' | ')}')
		eprintln('  data profile: ${b.join(' | ')}')
		return 1
	}
	println('extraction_gate_cli: format lists identical across profiles — ${a.join('  ')}')
	return 0
}

fn (mut g Gate) run_case(c fixtures.FixtureCase) {
	if in_cx := c.sections['in_cx'] {
		g.compare(['canonical'], in_cx)
		g.compare(['hash'], in_cx)
		// explicit --from selects the convert pipeline on BOTH binaries
		g.compare(['--from=cx', '--to=json'], in_cx)
		g.compare(['--from=cx', '--to=xml'], in_cx)
		g.compare(['--from=cx', '--to=cx'], in_cx)
		f := g.tmpfile('doc.cx', in_cx)
		g.compare(['eq', f, f], '')
		if schema := c.sections['schema_cxs'] {
			s := g.tmpfile('schema.cxs', schema)
			g.compare(['validate', f, '--schema=${s}'], '')
			g.compare(['validate', f, '--schema=${s}', '--apply-defaults'], '')
		}
	}
	for key, from in {
		'in_xml':  'xml'
		'in_json': 'json'
		'in_yaml': 'yaml'
		'in_toml': 'toml'
		'in_md':   'md'
	} {
		if input := c.sections[key] {
			g.compare(['--from=${from}', '--to=cx'], input)
			g.compare(['--from=${from}', '--to=json'], input)
		}
	}
	if in_a := c.sections['in_a'] {
		if in_b := c.sections['in_b'] {
			fa := g.tmpfile('a.cx', in_a)
			fb := g.tmpfile('b.cx', in_b)
			g.compare(['diff', '--no-color', fa, fb], '')
			g.compare(['diff', '--format=json', fa, fb], '')
			g.compare(['eq', fa, fb], '')
		}
	}
}

struct TxLine {
	idx  int
	body string
}

// run_sharded is the PARENT (RULED: VC-32). It spawns K copies of itself, each
// owning every Kth case, then merges their transcript slices back into serial
// order and takes the digest — which must equal the serial baseline, or the
// parallelism has changed the verdict and is wrong.
//
// The parent is deliberately SINGLE-THREADED and does NOT redirect the
// children's stdio. Both matter: reading K pipes would need K readers, and a
// thread blocked in a read while another allocates is exactly the vgc STW
// deadlock (#973) that killed the worker-pool attempt. Inheriting stdio also
// means a child's divergence report reaches the operator directly.
// own_scratch_root — THIS process's scratch root, derived from its own pid.
//
// #1215 made the root per-run so two checkouts could not write each other's
// fixture files. The name is a pure function of the pid, which is what lets
// #1511's cleanup below need no bookkeeping at all: a process can compute the
// root it would have created, and a SHARD — which is handed the parent's root
// through `--scratch=` and creates none of its own — computes a path that does
// not exist and removes nothing. Ownership is the pid, not a variable somebody
// has to remember to set.
fn own_scratch_root() string {
	return os.join_path(os.temp_dir(), 'cx_extraction_gate_cli-${os.getpid()}')
}

// remove_own_scratch — registered with `at_exit` in main, so it runs on EVERY
// exit path (#1511).
//
// This gate leaked 247 roots of 153 MB — 36 GB — and filled the data volume,
// which failed the post-merge run on d525094fb: the profile gate's cli grader
// could not open a corpus file and 3821 of 4718 embed programs exited empty,
// after 72 of 72 V test files had passed. An environmental failure, caused
// here.
//
// `defer` would NOT have fixed it. V's `exit()` is C `exit()`, which does not
// unwind, and this file exits from a dozen places — a failed shard, a missing
// transcript, a malformed line, a duplicated work index, a gap in the merge.
// Those are exactly the paths a leak hides behind. `at_exit` is C `atexit`, so
// it fires on every one of them and on a normal return. A `panic` or a signal
// still bypasses it; that is the remaining hole and it is a bounded one,
// because a panic here is a bug to fix rather than a routine exit.
//
// CX_KEEP_SCRATCH=1 keeps the root, for diagnosing a divergence.
fn remove_own_scratch() {
	if os.getenv('CX_KEEP_SCRATCH') != '' {
		return
	}
	os.rmdir_all(own_scratch_root()) or {}
}

fn run_sharded(mono string, data string, corpus string, min_cases int, jobs int, tx_path string) {
	self := os.executable()
	// #1215: a PER-RUN scratch root (the parent's pid), handed to every shard.
	// The old fixed root was shared by every checkout on the host, so two gates
	// running at once wrote each other's fixture files and a run could report a
	// FOREIGN verdict. The transcript strips the prefix, so the digest is unchanged.
	root := own_scratch_root()
	os.mkdir_all(root) or { panic('cannot mkdir ${root}: ${err}') }
	mut parts := []string{}
	mut procs := []&os.Process{}
	for i in 0 .. jobs {
		part := os.join_path(root, 'shard-${i}.tx')
		os.rm(part) or {}
		parts << part
		mut p := os.new_process(self)
		p.set_args([mono, data, corpus, '--min-cases=${min_cases}', '--shard=${i}/${jobs}',
			'--transcript=${part}', '--scratch=${root}'])
		p.run()
		procs << p
	}
	mut failed := 0
	// #1912: the backstop. Each run inside a shard has its own deadline; a
	// shard that hangs in itself (its own collector, outside any run) is
	// killed here once the whole gate has run past EXTRACTION_GATE_SHARD_SECONDS,
	// and named. The parent stays single-threaded: it polls, 1 s apart.
	shard_limit := shard_limit_s()
	sw := time.new_stopwatch()
	mut done := []bool{len: procs.len}
	mut left := procs.len
	for left > 0 {
		for i, mut p in procs {
			if done[i] {
				continue
			}
			if shard_limit > 0 && p.is_alive() {
				if sw.elapsed().seconds() > shard_limit {
					p.signal_kill()
					p.wait()
					eprintln('extraction_gate_cli: shard ${i}/${jobs} HUNG — still running after ${shard_limit} s, killed (cx-private#1912)')
					done[i] = true
					left--
					failed++
				}
				continue
			}
			p.wait()
			done[i] = true
			left--
			if p.code != 0 {
				eprintln('extraction_gate_cli: shard ${i}/${jobs} exited ${p.code}')
				failed++
			}
		}
		if left > 0 && shard_limit > 0 {
			time.sleep(time.second)
		}
	}
	if failed > 0 {
		eprintln('extraction_gate_cli: ${failed} of ${jobs} shard(s) FAILED — verdict is red (see the shard output above)')
		exit(1)
	}
	// Merge by global index. A missing or duplicated index means a shard
	// silently skipped or repeated work, which would weaken the gate while
	// still looking green — so both are fatal rather than tolerated.
	mut lines := []TxLine{}
	for part in parts {
		body := os.read_file(part) or {
			eprintln('extraction_gate_cli: shard transcript missing: ${part}')
			exit(1)
		}
		for ln in body.split('\n') {
			if ln == '' {
				continue
			}
			tab := ln.index('\t') or {
				eprintln('extraction_gate_cli: malformed transcript line in ${part}')
				exit(1)
			}
			lines << TxLine{
				idx:  ln[..tab].int()
				body: ln[tab + 1..]
			}
		}
	}
	lines.sort(a.idx < b.idx)
	mut seen := map[int]bool{}
	for l in lines {
		if l.idx in seen {
			eprintln('extraction_gate_cli: FATAL — work index ${l.idx} appears in more than one shard')
			exit(1)
		}
		seen[l.idx] = true
	}
	mut merged := []string{cap: lines.len}
	for i, l in lines {
		if l.idx != i {
			eprintln('extraction_gate_cli: FATAL — merged transcript has a GAP: expected index ${i}, found ${l.idx}. A comparison was lost.')
			exit(1)
		}
		merged << l.body
	}
	tx_body := merged.join('\n') + '\n'
	if tx_path != '' {
		os.write_file(tx_path, tx_body) or {
			eprintln('extraction_gate_cli: cannot write transcript ${tx_path}: ${err}')
			exit(1)
		}
	}
	// Run once, HERE, in the parent: the shards skip it the way they skip the
	// profile refusals — it is a property of the two binaries, so running it K
	// times would print the same verdict K times.
	if check_format_lists(mono, data, root) != 0 {
		exit(1)
	}
	if check_shared_verbs(mono, data, root) != 0 {
		exit(1)
	}
	if check_corpus_verb(mono, data, root) != 0 {
		exit(1)
	}
	if check_refusal_classes(data, root) != 0 {
		exit(1)
	}
	// The parent owns the profile refusals in sharded mode too (the shards
	// return an empty roster) — running them here keeps the sharded verdict
	// as strong as the serial one.
	mut refusal_bad := 0
	for verb in absent_verbs {
		r := run_bin(data, [verb], '', root)
		if r.rc != 2 || !r.err.contains('not available in the data profile') {
			eprintln('extraction_gate_cli: FATAL — `cx ${verb}` expected rc=2 profile refusal, got rc=${r.rc}')
			refusal_bad++
		}
	}
	if refusal_bad > 0 {
		exit(1)
	}
	println('extraction_gate_cli: OK — ${jobs} shards, ${merged.len} invocation pairs byte-identical (stdout+stderr+rc) + ${absent_verbs.len} profile refusals verified; verdict-digest ${sha256.hexhash(tx_body)}')
}

// scratch_probe — create this process's own scratch root, prove it is there,
// and exit with the code asked for. It exists ONLY to be spawned by
// `--self-test` below: the property under test is "the root is gone after the
// process exits", and the only honest way to test that is from OUTSIDE the
// process, for a run that succeeded AND for a run that failed.
fn scratch_probe(code int) {
	root := own_scratch_root()
	os.mkdir_all(root) or { panic('scratch-probe: cannot mkdir ${root}: ${err}') }
	os.write_file(os.join_path(root, 'planted'), 'x') or {
		panic('scratch-probe: cannot write into ${root}: ${err}')
	}
	if !os.exists(root) {
		eprintln('scratch-probe: the root does not exist after mkdir — the probe proves nothing')
		exit(3)
	}
	println('scratch-probe: planted ${root}, exiting ${code}')
	exit(code)
}

// self_test — #1511's fixture. Spawns the probe twice and asserts the root is
// gone each time. The FAILING run is the half that matters: `defer` and a
// tidy-up on the success path both pass a test that only checks exit 0, and
// every one of the 247 leaked roots came from a run that ended some other way.
fn self_test() {
	self := os.executable()
	mut bad := []string{}
	for code in [0, 1] {
		mut p := os.new_process(self)
		p.set_args(['--scratch-probe=${code}'])
		p.set_redirect_stdio()
		p.run()
		out := p.stdout_slurp()
		p.wait()
		planted := out.all_after('planted ').all_before(', exiting').trim_space()
		if planted == '' {
			bad << 'exit ${code}: the probe printed no root — it did not run'
			continue
		}
		if p.code != code {
			bad << 'exit ${code}: the probe exited ${p.code}'
		}
		if os.exists(planted) {
			bad << 'exit ${code}: ${planted} SURVIVED the process (#1511)'
		}
	}
	// And the audit the issue asks for, as an assertion rather than a note: no
	// root of this gate's naming is left under temp_dir by anything above.
	for e in (os.ls(os.temp_dir()) or { [] }) {
		if e.starts_with('cx_extraction_gate_cli-${os.getpid()}') {
			bad << 'this process left ${e} under ${os.temp_dir()}'
		}
	}
	// #1912: the per-run deadline, from outside the run. A run that sleeps
	// past a 1 s limit is killed and marked hung within a few seconds; a run
	// that ends is not; a run writing past a pipe buffer (200,000 bytes) is
	// drained whole while it runs, so the poll never deadlocks a chatty child.
	os.setenv('EXTRACTION_GATE_RUN_SECONDS', '1', true)
	tmp := os.temp_dir()
	slow := run_bin('/bin/sleep', ['30'], '', tmp)
	if !slow.hung {
		bad << 'a 30 s run under a 1 s deadline was not marked hung (#1912)'
	} else if slow.ms > 5000 {
		bad << 'a 30 s run under a 1 s deadline was killed only after ${slow.ms} ms (#1912)'
	}
	quick := run_bin('/bin/sh', ['-c', 'echo ok; echo e >&2; exit 3'], '', tmp)
	if quick.hung || quick.rc != 3 || quick.out != 'ok\n' || quick.err != 'e\n' {
		bad << 'a quick run under the deadline read rc ${quick.rc} out `${quick.out}` err `${quick.err}` hung ${quick.hung} (#1912)'
	}
	big := run_bin('/bin/sh', ['-c', 'head -c 200000 /dev/zero'], '', tmp)
	if big.hung || big.rc != 0 || big.out.len != 200000 {
		bad << 'a 200000-byte run read ${big.out.len} bytes, rc ${big.rc}, hung ${big.hung} (#1912)'
	}
	// #1913: a run that ends on a signal is marked signaled (compare() reds it
	// without the retry); a run that exits, even non-zero, is not.
	if quick.signaled {
		bad << 'an exit 3 read as signaled (#1913)'
	}
	sig := run_bin('/bin/sh', ['-c', 'echo before; kill -9 $$'], '', tmp)
	if !sig.signaled || sig.hung {
		bad << 'a run killed by SIGKILL read signaled ${sig.signaled} hung ${sig.hung} rc ${sig.rc} (#1913)'
	}
	os.unsetenv('EXTRACTION_GATE_RUN_SECONDS')
	sig0 := run_bin('/bin/sh', ['-c', 'kill -9 $$'], '', tmp)
	if !sig0.signaled {
		bad << 'with the deadline off, a run killed by SIGKILL read signaled false rc ${sig0.rc} (#1913)'
	}
	if bad.len > 0 {
		eprintln('extraction_gate_cli --self-test FAILED (#1511, #1912, #1913):')
		for b in bad {
			eprintln('  ${b}')
		}
		exit(1)
	}
	println('extraction_gate_cli --self-test OK — the scratch root is removed on exit 0 and on exit 1; a run past its deadline is killed and named hung, a quick run and a 200000-byte run are read whole (#1912); a run killed by a signal is marked signaled, with or without the deadline, and an exit is not (#1913)')
}

fn main() {
	// #1511: every exit path, including the dozen `exit(1)`s below, which is
	// why this is at_exit and not defer. Registered FIRST so no path between
	// here and the first mkdir can escape it.
	at_exit(remove_own_scratch) or {
		eprintln('extraction_gate_cli: cannot register scratch cleanup: ${err}')
		exit(2)
	}
	if '--self-test' in os.args {
		self_test()
		return
	}
	for a in os.args[1..] {
		if a.starts_with('--scratch-probe=') {
			scratch_probe(a.all_after('=').int())
		}
	}
	mut positional := []string{}
	mut min_cases := 0
	mut tx_path := ''
	mut shard_i := 0
	mut shard_k := 1
	mut jobs := 0
	mut scratch_root := own_scratch_root() // #1215: per-run, never shared across checkouts
	for a in os.args[1..] {
		if a.starts_with('--min-cases=') {
			min_cases = a.all_after('=').int()
		} else if a.starts_with('--transcript=') {
			tx_path = a.all_after('=')
		} else if a.starts_with('--shard=') {
			spec := a.all_after('=').split('/')
			if spec.len != 2 {
				eprintln('extraction_gate_cli: --shard expects I/K')
				exit(2)
			}
			shard_i = spec[0].int()
			shard_k = spec[1].int()
			if shard_k < 1 || shard_i < 0 || shard_i >= shard_k {
				eprintln('extraction_gate_cli: bad --shard=${a.all_after('=')}')
				exit(2)
			}
		} else if a.starts_with('--jobs=') {
			jobs = a.all_after('=').int()
		} else if a.starts_with('--scratch=') {
			scratch_root = a.all_after('=') // #1215: the parent's per-run root
		} else if a.starts_with('--') {
			eprintln('extraction_gate_cli: unknown flag ${a}')
			exit(2)
		} else {
			positional << a
		}
	}
	if positional.len < 2 {
		eprintln('usage: extraction_gate_cli <monolith cx> <data-profile cx> [corpus dir] [--min-cases=N] [--transcript=PATH]')
		exit(2)
	}
	corpus := if positional.len > 2 { positional[2] } else { 'conformance' }
	if jobs > 1 {
		run_sharded(positional[0], positional[1], corpus, min_cases, jobs, tx_path)
		return
	}
	mut g := Gate{
		mono: positional[0]
		data: positional[1]
		// Per-shard scratch root. The transcript strips this prefix, so the
		// recorded argv is `doc.cx` either way and a sharded digest stays
		// comparable to the serial baseline.
		tmp:  if shard_k > 1 {
			os.join_path(scratch_root, 'shard-${shard_i}')
		} else {
			scratch_root
		}
	}
	// Start from an EMPTY scratch dir. Fixture files are passed as relative
	// names, so any leftover from a previous run is readable by a later one —
	// and a stale-but-valid `doc.cx` is the worst kind of leftover, because both
	// binaries read it, agree, and the gate reports OK over a file no fixture
	// wrote (measured: 271 comparisons, all of them cases that exist to prove
	// malformed input is REJECTED). Correct cwd fixes the cause; wiping the dir
	// removes the class.
	os.rmdir_all(g.tmp) or {}
	os.mkdir_all(g.tmp) or { panic('cannot mkdir ${g.tmp}: ${err}') }
	// Pin the binaries under test (#902 doctrine: which build is under test
	// is a DECISION, not a race). Under the fully parallel `make test`,
	// build-vcx stamps -d cx_build_date=<now> into the compile line, so any
	// recursive $(MAKE) build-vcx (guide-check runs one) RELINKS
	// vcx/target/cx unconditionally — while this lane is exec'ing it
	// thousands of times over several minutes. Measured 2026-08-23 (twice):
	// one invocation pair of 10579 died with 'Exec format error; code: 8'
	// mid-relink and failed the record run. Exec private COPIES taken at
	// gate start; a concurrent relink of the originals is then invisible.
	// rm before cp: macOS caches signature validity per vnode — overwriting
	// a previous run's pin in place re-arms the Code Signature Invalid kill
	// (#883's second half). A fresh inode every run.
	pinned_mono := os.join_path(g.tmp, 'pinned-mono-cx')
	pinned_data := os.join_path(g.tmp, 'pinned-data-cx')
	os.rm(pinned_mono) or {}
	os.rm(pinned_data) or {}
	os.cp(g.mono, pinned_mono) or { panic('cannot pin ${g.mono}: ${err}') }
	os.cp(g.data, pinned_data) or { panic('cannot pin ${g.data}: ${err}') }
	os.chmod(pinned_mono, 0o755) or { panic('cannot chmod ${pinned_mono}: ${err}') }
	os.chmod(pinned_data, 0o755) or { panic('cannot chmod ${pinned_data}: ${err}') }
	g.mono = pinned_mono
	g.data = pinned_data

	mut files := os.ls(corpus) or { panic('cannot list ${corpus}: ${err}') }
	files.sort()
	mut n_cases := 0
	for f in files {
		if !f.ends_with('.cxd') {
			continue
		}
		suite := fixtures.load_suite(os.join_path(corpus, f))
		if suite.ring == '' {
			continue
		}
		for c in suite.cases {
			if suite.case_ring(c) != '0' {
				continue
			}
			g.suite = f
			g.cid = c.name
			// A shard owns whole cases, so a case's fixture files are written
			// by exactly one shard while every shard still walks the same
			// index sequence.
			g.active = n_cases % shard_k == shard_i
			g.run_case(c)
			n_cases++
		}
	}
	// Profile-refusal shape: every monolith-only verb word must refuse (rc 2,
	// refusal text) on the data binary — never fall through to the FILE
	// reading (#426). Asserted against the data binary alone; the monolith
	// legitimately dispatches these.
	// A shard skips these: the parent runs them once (they are 14 spawns, and
	// running them K times would report the same verdict K times).
	//
	// RULED: CR-7 — `fmt`, `lint` and `code-tree` LEFT this roster. They are
	// in the data profile's verb set now, so asserting they refuse would pin
	// the defect instead of the contract. They moved to the SHARED-verb
	// comparison below, which is the stronger assertion: not merely "present"
	// but byte-identical to the monolith.
	for verb in absent_verb_roster(shard_k) {
		r := run_bin(g.data, [verb], '', g.tmp)
		if r.rc != 2 || !r.err.contains('not available in the data profile') {
			g.divergs << Diverge{
				suite: '<profile>'
				cid:   verb
				argv:  verb
				what:  'expected rc=2 profile refusal, got rc=${r.rc}'
			}
		}
	}
	// RULED: CO-6 — a RETIRED verb word (store-token) answers with its
	// retirement in EVERY profile: rc 2 and the word 'retired', never the
	// profile refusal (which implies availability elsewhere) and never the
	// file-argument fall-through. Probed on the data binary here; the
	// monolith side is pinned by cli_umbrella_test.v's #970/CO-6 section.
	if shard_k <= 1 {
		r := run_bin(g.data, ['store-token'], '', g.tmp)
		if r.rc != 2 || !r.err.contains('retired') {
			g.divergs << Diverge{
				suite: '<profile>'
				cid:   'store-token'
				argv:  'store-token'
				what:  'expected rc=2 retirement notice, got rc=${r.rc}'
			}
		}
	}

	// Registry-derived format lists (#1130) — the parent-only check, next to
	// the profile refusals for the same reason: one verdict, one report.
	if shard_k <= 1 {
		if check_format_lists(g.mono, g.data, g.tmp) != 0 {
			exit(1)
		}
		if check_shared_verbs(g.mono, g.data, g.tmp) != 0 {
			exit(1)
		}
		if check_corpus_verb(g.mono, g.data, g.tmp) != 0 {
			exit(1)
		}
		if check_refusal_classes(g.data, g.tmp) != 0 {
			exit(1)
		}
	}

	if g.divergs.len > 0 {
		eprintln('extraction_gate_cli: ${g.divergs.len} DIVERGENCES over ${n_cases} cases / ${g.n_inv} invocation pairs:')
		cap_n := if g.divergs.len > 50 { 50 } else { g.divergs.len }
		for d in g.divergs[..cap_n] {
			eprintln(diverge_line(d))
		}
		exit(1)
	}
	if min_cases > 0 && n_cases < min_cases {
		eprintln('extraction_gate_cli: FATAL — case-count floor violated: ${n_cases} Ring-0 cases < required ${min_cases} (audit F-15 vacuous-pass defense)')
		exit(1)
	}
	mut bodies := []string{cap: g.tx.len}
	mut indexed := []string{cap: g.tx.len}
	for l in g.tx {
		bodies << l.body
		indexed << '${l.idx}\t${l.body}'
	}
	tx_body := bodies.join('\n') + '\n'
	if tx_path != '' {
		os.write_file(tx_path, indexed.join('\n') + '\n') or {
			eprintln('extraction_gate_cli: cannot write transcript ${tx_path}: ${err}')
			exit(1)
		}
		eprintln('extraction_gate_cli: transcript written to ${tx_path} (${g.tx.len} lines)')
	}
	if shard_k > 1 {
		// A shard says nothing on success. It ran a SLICE, so its own counts and
		// digest describe part of the verdict — printing them would put nine
		// "OK … verdict-digest X" lines in the gate log with only one of them
		// authoritative, which is how the wrong number gets read. Divergences
		// still go to stderr, and a nonzero exit still reds the parent.
		return
	}
	println('extraction_gate_cli: OK — ${n_cases} Ring-0 cases (floor ${min_cases}), ${g.n_inv} invocation pairs byte-identical (stdout+stderr+rc) + ${absent_verbs.len} profile refusals verified; verdict-digest ${sha256.hexhash(tx_body)}')
}
