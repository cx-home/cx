module store

import os
import testenv

// cx-platform-store#161 (design issuecomment-7524435365 §5-§6 piece C): the
// bound `$audit:query` runs its fold natively — `audit-window` reads the
// selected streams through journal's own read, matches the closed filter set,
// orders by (at as an instant, stream, seq) and answers only the window — over
// entries whose verdicts the process holds (`emit` marks its own seq; an entry
// the process did not write is validated once, by the script's a--check,
// through `audit-unchecked` / `audit-verdict`).
//
// Three tests, each a cx program the built cx runs:
//   1. DIFFERENTIAL: the native answer's canonical text equals the script
//      fold's (a--query-fold-script: a--read's projection, then a--matches,
//      a--order and a--result — fold-records' core) over a matrix: records
//      of three modules × the 12 filter keys × offsets / limits (negative,
//      zero, the total's edges) / include-foreign × two streams (the sink and
//      a module stream, by the module-prefix default and by streams: :all;
//      the named pair answers main's refusal, store#165) × foreign and
//      dropped entries × `at` with a fraction, a datetime and a numeric
//      offset (stored past emit, store#164).
//   2. ONCE A PROCESS: a process that did not write the entries validates
//      each one once (the first query settles M entries) and never again
//      (the second settles none), with the same answer.
//   3. BOUNDS: one warm query over 500 records reads <= 5 MB
//      (gc-bytes-allocated-total) and M = 1000 <= 2.2x M = 500; instructions
//      of one warm query <= 88 M (design ADDENDUM 1, box-p door: Python's 87.8 M).

fn aw_tmp(tag string) string {
	d := os.join_path(os.temp_dir(), 'aw161-${tag}-${os.getpid()}')
	os.mkdir_all(d) or { panic(err) }
	return d
}

// aw_module writes stdlib/audit.cx with its private defs opened, as `name`,
// so a program reads a--query-fold-script (the oracle) and a--emit-bound
fn aw_module(dir string, name string) {
	src := os.read_file(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'audit.cx')) or {
		panic('audit.cx: ${err}')
	}
	extra := r'
[?def t--unchecked scope=public impure [returns int] ($j $streams)
  [$count [?to-sequence [$audit-unchecked $j $streams 0]]]]
[?def t--script scope=public impure [returns element] ($filter::map {} $opts::map {})
  [?let [= $b [$a--binding]]
        [= $j [$a--journal-of $b]]
        [= $limit [$a--opt-int $opts "limit" [$a--default-query-limit]]]
        [= $streams [$a--streams-for $j $b $filter $opts]]
    [$a--query-fold-script $j $b $filter $opts $streams $limit]]]
'
	os.write_file(os.join_path(dir, name), src.replace('scope=private', 'scope=public') + extra) or {
		panic(err)
	}
}

fn aw_run(dir string, prog string, env string) (int, string) {
	p := os.join_path(dir, 'p.cx')
	os.write_file(p, prog) or { panic(err) }
	r := os.execute('cd "${dir}" && ${env} CX_NATIVE=0 "${testenv.cx_bin()}" --allow-all p.cx 2>&1')
	return r.exit_code, r.output
}

const aw_head = r'[?lib "./audit-o.cx" as=audit]
[?lib "cx-platform/journal"]
[?lib "cx-stdlib/env"]
'

// aw_record — record i of the matrix: three modules, five decisions, three
// actors, two subject trees, and `at` values that tie, carry an offset or a
// fraction, or are datetime-typed
fn aw_record(i int) string {
	mods := ['connector', 'flow', 'cx']
	details := ['[outbound gateway=gw1 n=${i}]', '[confirmation step=${i}]', '[cap-grant cap=net]']
	actions := [':outbound', ':confirm', ':grant']
	decisions := [':permit', ':deny', ':applied', ':refused', ':announced']
	actors := ['service:gw1', 'principal:alice', 'agent:bot']
	m := i % 3
	subj := if i % 2 == 0 { 'bus://orders/${i}' } else { 'mail://box/${i}' }
	at := match i % 6 {
		0 { "at='2026-12-07T23:00:0${i % 4}Z'" }
		1 { "at='2026-12-08T01:00:0${i % 4}+02:00'" }
		2 { "at='2026-12-07T23:00:0${i % 4}.500Z'" }
		3 { 'at=2026-12-07T23:00:0${i % 4}Z' }
		4 { "at='2026-12-07T22:59:59-00:30'" }
		else { "at='2026-12-07T23:00:00Z'" }
	}

	return '[audit module=${mods[m]} action=${actions[m]} actor=\'${actors[i % 3]}\' authority=\'binding:gw1/t${i % 2}\' subject=\'${subj}\' decision=${decisions[i % 5]} ${at} [detail ${details[m]}]]'
}

fn aw_mail_record(i int) string {
	return "[audit module=mailbox action=:append actor='service:mx' authority='boot' subject='mail://box/${i}' decision=:applied at='2026-12-07T23:00:0${i % 4}Z' [detail [appended uid=${i}]]]"
}

fn test_the_native_window_answers_what_the_script_fold_answers() {
	dir := aw_tmp('diff')
	aw_module(dir, 'audit-o.cx')
	mut prog := aw_head
	prog += r'[?let [= $u [$audit:unbind]]
      [= $j [$journal:open "mem://aw161/diff" "t1"]]
      [= $b [$audit:bind $j {stream: "cx:audit"}]]
      [= $bb [$audit:a--binding]]
'
	for i in 1 .. 61 {
		if i % 6 == 1 || i % 6 == 4 {
			// an `at` with a numeric offset: emit refuses it on this main
			// (https://github.com/cx-home/cx-platform-store/issues/164), so it
			// comes in as a stored entry and the read's a--check rules on it
			prog += '      [= \$e${i} [\$audit:a--emit-bound ${aw_record(i)} {} \$bb false]]\n'
		} else {
			prog += '      [= \$e${i} [\$audit:emit ${aw_record(i)}]]\n'
		}
	}
	// not emit's path: a valid record (validated on its first read), a junk
	// payload and an invalid record (both [foreign] rows on the sink)
	prog += r'      [= $x1 [$audit:a--emit-bound [audit module=flow action=:confirm actor="service:gw1" authority="boot" subject="bus://orders/x1" decision=:applied at="2026-12-07T23:00:02Z" [detail [confirmation step=0]]] {} $bb false]]
      [= $x2 [$audit:a--emit-bound [junk at="2026-12-07T23:00:02Z" actor="service:gw1" authority="boot"] {} $bb false]]
      [= $x3 [$audit:a--emit-bound [audit module=flow action=:confirm actor="service:gw1" authority="boot" subject="bus://orders/x3" decision=:bogus at="2026-12-07T23:00:02Z" [detail [confirmation step=0]]] {} $bb false]]
'
	// a module stream (mailbox's `mail:` prefix): records and junk written
	// straight to the journal, never through emit (junk there is dropped)
	for i in 1 .. 13 {
		prog += '      [= \$m${i} [\$journal:append \$j ${aw_mail_record(i)} {actor: "service:mx" authority: "boot" stream: "mail:t1:box"}]]\n'
	}
	prog += r'      [= $m13 [$journal:append $j [junk n=1] {actor: "service:mx" authority: "boot" stream: "mail:t1:box"}]]
'
	filters := [
		'{}',
		'{module: "connector"}',
		'{module: ("connector", "flow")}',
		'{module: "mailbox"}',
		'{module: ("mailbox", "cx")}',
		'{action: :outbound}',
		'{action: "confirm"}',
		'{action: (:grant, "outbound")}',
		'{actor: "principal:alice"}',
		'{actor: ("agent:bot", "service:mx")}',
		'{authority: "binding:gw1/t1"}',
		'{subject: "bus://orders/12"}',
		'{subject: ("bus://orders/12", "mail://box/7")}',
		'{subject-prefix: "bus://orders/"}',
		'{decision: :refused}',
		'{decision: ("applied", :deny)}',
		'{from: "2026-12-07T23:00:01Z"}',
		'{to: "2026-12-07T23:00:02Z"}',
		'{from: "2026-12-07T23:00:00.500Z" to: "2026-12-08T01:00:03+02:00"}',
		'{since: "2026-12-07T00:00:00Z"}',
		'{at-seq: 40}',
		'{streams: :all}',
		'{streams: ("cx:audit", "mail:t1:box") module: ("mailbox", "connector")}',
		'{module: "connector" decision: :applied subject-prefix: "bus://"}',
	]
	// offsets and limits main clamps (negative, zero) and the edges of the
	// default read's total (61 records on the sink: 59 and 61)
	optss := ['{}', '{offset: 3 limit: 5}', '{limit: 1}', '{offset: 50 limit: 10}', '{limit: 0}',
		'{offset: 7 include-foreign: false}', '{offset: 500}', '{offset: -1}',
		'{offset: -5 limit: 3}', '{limit: -2}', '{offset: 59}', '{offset: 61}']
	mut n := 0
	mut cells := []string{}
	for f in filters {
		for o in optss {
			n++
			cells << '${f} ${o}'
			// an answer that is an [err] (the named pair, store#165) is
			// compared by its code and message: it never reaches a call
			prog += '      [= \$q${n} [\$audit:query ${f} ${o}]]\n'
			prog += '      [= \$n${n} [?match \$q${n} [case [err] [?str "ERR {\$q${n}@code} {\$q${n}@message}"]] [else [\$format-canonical \$q${n}]]]]\n'
			prog += '      [= \$t${n} [\$audit:t--script ${f} ${o}]]\n'
			prog += '      [= \$s${n} [?match \$t${n} [case [err] [?str "ERR {\$t${n}@code} {\$t${n}@message}"]] [else [\$format-canonical \$t${n}]]]]\n'
			prog += '      [= \$w${n} [\$env:write-line [?if [= \$n${n} \$s${n}] [then "SAME ${n}"] [else [\$concat "DIFF ${n}\\nNATIVE " [\$concat \$n${n} [\$concat "\\nSCRIPT " \$s${n}]]]]]]]\n'
		}
	}
	// the second read of each of these is warm: still the same answer
	prog += r'      [= $r1 [$format-canonical [$audit:query {module: "mailbox"} {}]]]
      [= $r2 [$format-canonical [$audit:t--script {module: "mailbox"} {}]]]
      [= $nf [$count [?to-sequence [$audit:query {} {}]/foreign]]]
      [= $na [$count [?to-sequence [$audit:query {} {}]/audit]]]
      [= $wv [?if [= $r1 $r2] [then "SAME"] [else "DIFF"]]]
  [$env:write-line [?str "WARM {$wv} foreign={$nf} audit={$na}"]]]
'
	rc, out := aw_run(dir, prog, '')
	assert rc == 0, 'the differential program failed (rc ${rc}): ${out#[-3000..]}'
	same := out.count('\nSAME ') + if out.starts_with('SAME ') { 1 } else { 0 }
	diffs := out.split('\n').filter(it.starts_with('DIFF '))
	first := out.all_after('DIFF ')
	fc := first.all_before('\n').int()
	assert diffs.len == 0, '${diffs.len} of ${n} cells differ; the first, cell ${fc} = ${cells[fc - 1] or {
		''
	}}:\nDIFF ${first#[..4000]}'

	assert same == n, 'expected ${n} SAME lines, read ${same}: ${out#[-2000..]}'
	// every entry on the sink reads as a record or as a [foreign] row: 60 of
	// the matrix + the three written past emit
	warm := out.all_after('WARM ')
	assert warm.starts_with('SAME '), 'the warm reads: ${out#[-600..]}'
	nf := warm.all_after('foreign=').all_before(' ').int()
	na := warm.all_after('audit=').all_before('\n').trim_space().int()
	assert nf == 2 && na == 61, 'the warm reads: ${warm#[..200]}'
}

fn aw_writer(dir string, url string, m int) {
	mut prog := aw_head
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "${url}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 ${m}]] [yield [\$name [\$audit:emit [audit module=connector action=:outbound actor="service:gw1" authority="boot" subject=[\$concat "bus://orders/" [\$string \$i]] decision=:applied at="2026-12-07T23:00:00Z" [detail [outbound gateway=gw1]]]]]]]]]]\n'
	prog += '      [= \$c [\$journal:close \$j]]\n  [\$env:write-line [?str "WROTE {\$n}"]]]\n'
	rc, out := aw_run(dir, prog, '')
	assert rc == 0 && out.contains('WROTE ${m}'), 'the writer: ${out#[-1500..]}'
}

fn test_a_process_that_did_not_write_the_entries_validates_each_once() {
	dir := aw_tmp('once')
	aw_module(dir, 'audit-o.cx')
	url := 'file://' + os.join_path(dir, 'jr')
	aw_writer(dir, url, 40)
	mut prog := aw_head
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "${url}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += r'      [= $c0 [$audit:t--unchecked $j ("cx:audit")]]
      [= $q1 [$format-canonical [$audit:query {module: "connector"} {limit: 7}]]]
      [= $c1 [$audit:t--unchecked $j ("cx:audit")]]
      [= $q2 [$format-canonical [$audit:query {module: "connector"} {limit: 7}]]]
      [= $c2 [$audit:t--unchecked $j ("cx:audit")]]
      [= $s1 [$format-canonical [$audit:t--script {module: "connector"} {limit: 7}]]]
  [$env:write-line [?str "UNCHECKED before={$c0} after-1={$c1} after-2={$c2} same={[= $q1 $q2]} oracle={[= $q1 $s1]}"]]]
'
	rc, out := aw_run(dir, prog, '')
	assert rc == 0, 'the reader (rc ${rc}): ${out#[-2000..]}'
	// before the first query all 40 are unchecked: the first query settles
	// them (a--check once each) and the second finds none to check
	assert out.contains('UNCHECKED before=40 after-1=0 after-2=0 same=true oracle=true'), out#[-1500..]
}

fn aw_bytes_prog(m int, queries int) string {
	mut prog := aw_head
	prog += '[?def mark scope=private impure [returns int] () [\$prof-mem-snapshot]/@gc-bytes-allocated-total]\n'
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "mem://aw161/b${m}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 ${m}]] [yield [\$name [\$audit:emit [audit module=connector action=:outbound actor="service:gw1-connector" authority="binding:gw1/tenant-17" subject=[\$concat "bus://orders/created/" [\$string \$i]] decision=:applied at="2026-12-07T23:00:00Z" [detail [outbound gateway=gw1 verb=publish attempts=1 tenant=tenant-17 [bus topic="orders.created" partition=0 offset=42 bytes=512 key="k-1" status=200]]]]]]]]]]]\n'
	prog += '      [= \$w [\$audit:query {module: "connector"}]]\n'
	prog += '      [= \$a0 [\$mark]]\n'
	prog += '      [= \$k [\$count [?to-sequence [?for [in \$i [\$range 1 ${queries}]] [yield [\$count [?to-sequence [\$audit:query {module: "connector"}]/audit]]]]]]]\n'
	prog += '      [= \$a1 [\$mark]]\n'
	prog += '  [\$env:write-line [?str "BYTES M=${m} q=${queries} k={\$k} delta={[- \$a1 \$a0]}"]]]\n'
	return prog
}

fn aw_bytes(dir string, m int) i64 {
	rc, out := aw_run(dir, aw_bytes_prog(m, 3), '')
	assert rc == 0, 'bytes M=${m}: ${out#[-1500..]}'
	line := out.split('\n').filter(it.starts_with('BYTES '))
	assert line.len == 1, out#[-1500..]
	return line[0].all_after('delta=').trim_space().i64() / 3
}

fn aw_instructions(dir string, m int, queries int) i64 {
	p := os.join_path(dir, 'i${queries}.cx')
	os.write_file(p, aw_bytes_prog(m, queries)) or { panic(err) }
	r :=
		os.execute('cd "${dir}" && CX_NATIVE=0 VGC_NEXT_GC_MB=6000 /usr/bin/time -l "${testenv.cx_bin()}" --allow-all ${p} 2>&1')
	assert r.exit_code == 0, r.output#[-1500..]
	for l in r.output.split('\n') {
		if l.contains('instructions retired') {
			return l.trim_space().all_before(' ').i64()
		}
	}
	return -1
}

fn test_one_warm_query_reads_the_window_only() {
	dir := aw_tmp('bounds')
	aw_module(dir, 'audit-o.cx')
	b500 := aw_bytes(dir, 500)
	b1000 := aw_bytes(dir, 1000)
	println('audit_window_161 bytes a warm query: M=500 ${b500} B, M=1000 ${b1000} B (${f64(b1000) / f64(b500):.2f}x)')
	assert b500 <= 5 * 1024 * 1024, 'one warm query over 500 records allocated ${b500} B (bound 5 MiB; main 1,236 MB)'
	assert f64(b1000) <= 2.2 * f64(b500), 'M=1000 ${b1000} B is over 2.2x M=500 ${b500} B'
	i1 := aw_instructions(dir, 500, 1)
	i11 := aw_instructions(dir, 500, 11)
	if i1 < 0 || i11 < 0 {
		println('audit_window_161: /usr/bin/time prints no instruction count on this box; the instruction bound is read on box-p')
		return
	}
	per := (i11 - i1) / 10
	println('audit_window_161 instructions a warm query: M=500 ${per} (bound 88 M)')
	assert per <= 88_000_000, 'one warm query over 500 records retired ${per} instructions (bound 88 M, Python 87.8 M)'
}

// cx-platform-store#161 bar row 3 (Q500, pstore161-d): the RSS a warm query
// adds. Python's pyref2.py 500 holds +2.0-2.1 MB across 11 queries and +1.5-1.6
// MB for one (box-p, design-store151h 09:31 ET 12-09); cx held +3.9 / +2.6 MB.
// The window built and hydrated an [entry] for each of the 500 laned records
// to read 200 payloads (~1.3 MB a query), and the collector's headroom kept it
// as resident pages.
fn aw_rss_prog(m int, queries int) string {
	mut prog := aw_head
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "mem://aw161/r${m}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 ${m}]] [yield [\$name [\$audit:emit [audit module=connector action=:outbound actor="service:gw1-connector" authority="binding:gw1/tenant-17" subject=[\$concat "bus://orders/created/" [\$string \$i]] decision=:applied at="2026-12-07T23:00:00Z" [detail [outbound gateway=gw1 verb=publish attempts=1 tenant=tenant-17 [bus topic="orders.created" partition=0 offset=42 bytes=512 key="k-1" status=200]]]]]]]]]]]\n'
	prog += '      [= \$k [\$count [?to-sequence [?for [in \$i [\$range 1 ${queries}]] [yield [\$count [?to-sequence [\$audit:query {module: "connector"}]/audit]]]]]]]\n'
	prog += '  [\$env:write-line [?str "RSS M=${m} q=${queries} n={\$n} k={\$k}"]]]\n'
	return prog
}

// aw_maxrss — the least maximum resident set size (bytes) of three runs; -1
// where /usr/bin/time has no -l
fn aw_maxrss(dir string, m int, queries int) i64 {
	p := os.join_path(dir, 'rss${queries}.cx')
	os.write_file(p, aw_rss_prog(m, queries)) or { panic(err) }
	mut best := i64(-1)
	for _ in 0 .. 3 {
		r := os.execute('cd "${dir}" && CX_NATIVE=0 /usr/bin/time -l "${testenv.cx_bin()}" --allow-all ${p} 2>&1')
		if r.exit_code != 0 {
			return -1
		}
		assert r.output.contains('RSS M=${m} q=${queries} n=${m}'), r.output#[-1500..]
		for l in r.output.split('\n') {
			if l.contains('maximum resident set size') {
				v := l.trim_space().all_before(' ').i64()
				if best < 0 || v < best {
					best = v
				}
			}
		}
	}
	return best
}

fn test_warm_queries_hold_the_rss_python_holds() {
	dir := aw_tmp('rss')
	aw_module(dir, 'audit-o.cx')
	// the allocation site: a warm query reads the window's payloads, not 500 entries
	b500 := aw_bytes(dir, 500)
	println('audit_window_161 rss: bytes a warm query M=500 ${b500} B (bound 768 KiB; 664b59d0 ~1.73 MB)')
	assert b500 <= 768 * 1024, 'one warm query over 500 laned records allocated ${b500} B (bound 768 KiB): the window builds an [entry] a record'
	r0 := aw_maxrss(dir, 500, 0)
	r1 := aw_maxrss(dir, 500, 1)
	r11 := aw_maxrss(dir, 500, 11)
	if r0 < 0 || r1 < 0 || r11 < 0 {
		println('audit_window_161 rss: /usr/bin/time -l reads no maximum resident set size on this box; the RSS bound is read on box-p')
		return
	}
	g1 := r1 - r0
	g11 := r11 - r0
	// printed, not asserted: the RSS half of bar row 3 is read on box-p in the
	// row's own cell (https://github.com/cx-home/cx-platform-store/issues/161,
	// DESIGN-161 S0); the allocation bound above is this test's gate
	println('audit_window_161 rss (https://github.com/cx-home/cx-platform-store/issues/161, printed): maxrss 0 / 1 / 11 queries ${r0} / ${r1} / ${r11} B; growth one ${g1} B (Python +1.5-1.6 MB), 11 ${g11} B (Python +2.0-2.1 MB), query 1 -> 11 ${r11 - r1} B (DESIGN-161 S1: <= 0.35 MB)')
	// DESIGN-161 S1's number, printed and no longer asserted
	// (https://github.com/cx-home/cx-platform-store/issues/161, re-set by the dispatcher's
	// RULING on design-store192a's BAR-ASK 12-13 (a)): it was set on box-2 (196-246 KB); since
	// https://github.com/cx-home/cx-platform-connector/issues/55 P2 kept records hold text, and
	// box-p reads 655-737 KB; bar row 3 (RSS growth vs Python) holds on main in its own cell
	// (box-p-sp47-r3t: 11 queries cx +2.08 MB, Python +2.1 MB)
	println('audit_window_161 rss queries 2-11 (printed): ${r11 - r1} B (S1 box-2 196-246 KB; S0 +2.08 MB)')
}

// ── DESIGN-161 S1 (https://github.com/cx-home/cx-platform-store/issues/161):
// a warm query allocates its answer's spine and nothing else. Each laned
// record's decoded payload (its seven field images, its `at` instant and its
// stripped answer node) is kept beside its run for the journal handle, so a
// later query, with any filter, scans kept records and answers a new sequence
// over kept nodes.

const aw_s1_record = '[audit module=connector action=:outbound actor="service:gw1-connector" authority="binding:gw1/tenant-17" subject=[\$concat "bus://orders/created/" [\$string \$i]] decision=:applied at="2026-12-07T23:00:00Z" [detail [outbound gateway=gw1 verb=publish attempts=1 tenant=tenant-17 [bus topic="orders.created" partition=0 offset=42 bytes=512 key="k-1" status=200]]]]'

// aw_s1_bytes_prog — M records, then the first query, three warm queries of
// the bar's filter and one warm query of a different filter that matches every
// record, each metered by gc-bytes-allocated-total
fn aw_s1_bytes_prog(m int) string {
	mut prog := aw_head
	prog += '[?def mark scope=private impure [returns int] () [\$prof-mem-snapshot]/@gc-bytes-allocated-total]\n'
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "mem://aw161/s1b${m}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 ${m}]] [yield [\$name [\$audit:emit ${aw_s1_record}]]]]]]]\n'
	prog += '      [= \$a0 [\$mark]]\n'
	prog += '      [= \$w [\$count [?to-sequence [\$audit:query {module: "connector"}]/audit]]]\n'
	prog += '      [= \$a1 [\$mark]]\n'
	prog += '      [= \$k [\$count [?to-sequence [?for [in \$i [\$range 1 3]] [yield [\$count [?to-sequence [\$audit:query {module: "connector"}]/audit]]]]]]]\n'
	prog += '      [= \$a2 [\$mark]]\n'
	prog += '      [= \$o [\$count [?to-sequence [\$audit:query {actor: "service:gw1-connector"}]/audit]]]\n'
	prog += '      [= \$a3 [\$mark]]\n'
	prog += '  [\$env:write-line [?str "S1 M=${m} n={\$n} w={\$w} o={\$o} first={[- \$a1 \$a0]} warm3={[- \$a2 \$a1]} other={[- \$a3 \$a2]}"]]]\n'
	return prog
}

struct AwS1 {
	first i64
	warm  i64
	other i64
}

fn aw_s1_bytes(dir string, m int) AwS1 {
	rc, out := aw_run(dir, aw_s1_bytes_prog(m), '')
	assert rc == 0, 'S1 bytes M=${m}: ${out#[-1500..]}'
	line := out.split('\n').filter(it.starts_with('S1 '))
	assert line.len == 1, out#[-1500..]
	l := line[0]
	assert l.contains('n=${m} w=200 o=200'), l
	return AwS1{
		first: l.all_after('first=').all_before(' ').i64()
		warm:  l.all_after('warm3=').all_before(' ').i64() / 3
		other: l.all_after('other=').trim_space().i64()
	}
}

fn test_a_warm_query_allocates_its_answers_spine_only() {
	dir := aw_tmp('s1')
	aw_module(dir, 'audit-o.cx')
	b500 := aw_s1_bytes(dir, 500)
	b1000 := aw_s1_bytes(dir, 1000)
	println('audit_window_161 S1 (https://github.com/cx-home/cx-platform-store/issues/161): M=500 first ${b500.first} B, warm ${b500.warm} B, other filter ${b500.other} B; M=1000 first ${b1000.first} B, warm ${b1000.warm} B (${f64(b1000.warm) / f64(b500.warm):.2f}x)')
	// the bound counts this harness's own path and count (~19.6 KB) and
	// audit.cx's script around the window (~31 KB): design-store161c's ruling
	// 00:48 ET 12-10 (was 32 KiB when one query cost 1.5 MB)
	assert b500.warm <= 96 * 1024, 'a warm query over 500 laned records allocated ${b500.warm} B (bound 96 KiB; S0 501 KB): the window rebuilds what it read'
	assert b500.other <= 96 * 1024, 'a warm query of a different filter allocated ${b500.other} B (bound 96 KiB)'
	assert f64(b1000.warm) <= 2.2 * f64(b500.warm), 'M=1000 warm ${b1000.warm} B is over 2.2x M=500 ${b500.warm} B'
	// re-set (https://github.com/cx-home/cx-platform-store/issues/161, the dispatcher's RULING
	// 12-13 (a)): a scanned record's strip is built from its text when a window first answers
	// it (https://github.com/cx-home/cx-platform-connector/issues/55 P2, 200 x ~4.9 KB here);
	// main read 2,083,848-2,084,008 B on box-p; bound = that + 3 %
	assert b500.first <= 2_146_528, 'the first query over 500 records allocated ${b500.first} B (bound 2,146,528 B: main 2,084,008 + 3 %)'
}

// a record appended between two queries is in the second answer, and the
// kept records answer what the script's fold answers
fn test_a_record_appended_between_two_queries_appears_in_the_second() {
	dir := aw_tmp('s1app')
	aw_module(dir, 'audit-o.cx')
	mut prog := aw_head
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "mem://aw161/s1app" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 30]] [yield [\$name [\$audit:emit ${aw_s1_record}]]]]]]]\n'
	prog += r'      [= $q1 [$count [?to-sequence [$audit:query {module: "connector"} {limit: 1000}]/audit]]]
      [= $q1b [$count [?to-sequence [$audit:query {module: "connector"} {limit: 1000}]/audit]]]
      [= $e [$audit:emit [audit module=connector action=:outbound actor="service:late" authority="boot" subject="bus://orders/late" decision=:applied at="2026-12-07T22:00:00Z" [detail [outbound gateway=gw9]]]]]
      [= $q2 [$audit:query {module: "connector"} {limit: 1000}]]
      [= $c2 [$count [?to-sequence $q2/audit]]]
      [= $first [$count [?to-sequence [$audit:query {actor: "service:late"} {}]/audit]]]
      [= $s2 [$format-canonical [$audit:t--script {module: "connector"} {limit: 1000}]]]
      [= $o2 [?if [= [$format-canonical $q2] $s2] [then "SAME"] [else "DIFF"]]]
      [= $q3 [$format-canonical [$audit:query {actor: "service:late"} {}]]]
      [= $s3 [$format-canonical [$audit:t--script {actor: "service:late"} {}]]]
  [$env:write-line [?str "APPEND q1={$q1} q1b={$q1b} q2={$c2} first={$first} oracle={$o2} other={[?if [= $q3 $s3] [then "SAME"] [else "DIFF"]]}"]]]
'
	rc, out := aw_run(dir, prog, '')
	assert rc == 0, 'the append program (rc ${rc}): ${out#[-2000..]}'
	assert out.contains('APPEND q1=30 q1b=30 q2=31 first=1 oracle=SAME other=SAME'), out#[-1500..]
}

// aw_s1_cap_prog — 300 records, then five filters each queried twice and
// compared with the script's fold
fn aw_s1_cap_prog(tag string) string {
	mut prog := aw_head
	prog += '[?let [= \$u [\$audit:unbind]]\n      [= \$j [\$journal:open "mem://aw161/cap${tag}" "t1"]]\n      [= \$b [\$audit:bind \$j {stream: "cx:audit"}]]\n'
	prog += '      [= \$n [\$count [?to-sequence [?for [in \$i [\$range 1 300]] [yield [\$name [\$audit:emit ${aw_s1_record}]]]]]]]\n'
	filters := ['{module: "connector"} {}', '{subject: "bus://orders/created/17"} {}',
		'{subject-prefix: "bus://orders/created/2"} {limit: 50 offset: 3}', '{} {limit: 1000}',
		'{decision: :deny} {}']
	for i, f in filters {
		for r in 0 .. 2 {
			prog += '      [= \$q${i}x${r} [\$format-canonical [\$audit:query ${f}]]]\n'
		}
		prog += '      [= \$s${i} [\$format-canonical [\$audit:t--script ${f}]]]\n'
		prog += '      [= \$w${i} [\$env:write-line [?if [= \$q${i}x0 \$s${i}] [then [?if [= \$q${i}x1 \$s${i}] [then "CAP ${i} SAME"] [else "CAP ${i} DIFF"]]] [else "CAP ${i} DIFF"]]]]\n'
	}
	prog += '  [\$env:write-line "CAP END"]]\n'
	return prog
}

fn test_a_kept_cache_capped_at_64_kib_answers_the_same_and_stays_under_it() {
	dir := aw_tmp('s1cap')
	aw_module(dir, 'audit-o.cx')
	rc0, out0 := aw_run(dir, aw_s1_cap_prog('a'), 'CX_AUDIT_KEEP_TRACE=1')
	assert rc0 == 0 && out0.contains('CAP END'), 'uncapped (rc ${rc0}): ${out0#[-2000..]}'
	rc1, out1 := aw_run(dir, aw_s1_cap_prog('a'), 'CX_AUDIT_KEEP_TRACE=1 CX_AUDIT_KEEP_CAP=65536')
	assert rc1 == 0 && out1.contains('CAP END'), 'capped (rc ${rc1}): ${out1#[-2000..]}'
	caps0 := out0.split('\n').filter(it.starts_with('CAP '))
	caps1 := out1.split('\n').filter(it.starts_with('CAP '))
	assert caps0.len == 6 && caps1.len == 6, out1#[-1500..]
	for i in 0 .. 5 {
		assert caps0[i].starts_with('CAP ${i} SAME'), 'uncapped: ${caps0[i]}'
		assert caps1[i] == caps0[i], 'capped at 64 KiB: ${caps1[i]} vs uncapped ${caps0[i]}'
	}
	// the trace line each window writes: the handle's kept bytes and records
	tr0 := out0.split('\n').filter(it.starts_with('audit-keep '))
	tr1 := out1.split('\n').filter(it.starts_with('audit-keep '))
	assert tr0.len > 0 && tr1.len > 0, 'no audit-keep trace: ${out1#[-1500..]}'
	mut max0 := i64(0)
	for l in tr0 {
		b := l.all_after('bytes=').all_before(' ').i64()
		if b > max0 {
			max0 = b
		}
	}
	assert max0 > 65536, 'uncapped the cache keeps all 300 records: ${tr0.last()}'
	assert tr0.last().contains('kept=300 '), tr0.last()
	mut kept1 := 0
	for l in tr1 {
		b := l.all_after('bytes=').all_before(' ').i64()
		assert b <= 65536, 'capped at 64 KiB the cache holds ${b} B: ${l}'
		k := l.all_after('kept=').all_before(' ').int()
		if k > kept1 {
			kept1 = k
		}
	}
	assert kept1 > 0, 'capped, the cache kept nothing: ${tr1.last()}'
	println('audit_window_161 S1 cap: uncapped max ${max0} B (${tr0.last()}); capped 64 KiB max kept ${kept1} records')
}
