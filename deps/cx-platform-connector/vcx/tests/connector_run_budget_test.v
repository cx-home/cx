module main

import os
import testenv
import time

// connector_run_budget_test.v — the BUDGET of a run call (cx-platform-connector#58
// C2, #55 bus publish, #61 db write; DESIGN design-conn58a 08:54 section 3 C2,
// JUDGED design-connector45k 09:34 / 09:53 owed item (1)): what ONE
// `$connector:run` costs in the kit, counted, not timed. The module is wrapped
// as connector_walk_budget_test.v wraps it (every private def `c--*` counts its
// calls; every `$session-token-get` / `-put` goes through a counted def), and
// three differences are read:
//   a PUBLISH — a kind=bus act over the embedded fabric (mem:// journal), 30
//     publishes minus 5, over 25;
//   a WRITE CALL — a kind=db act (sqlite, a sealed credential) inside
//     `$connector:session`, 3 calls of 20 rows minus 1 call of 20 rows, over 2;
//   a ROW — 3 calls of 60 rows minus 3 calls of 20 rows, over 120.
// The ceilings are the counts the run path reads at the commit that set them
// (a regression pin: a cut lowers them in the same commit); the design's
// instruction bars (a call <= 0.5 M above raw, a row <= 2 K) are read by the
// kit-row harness, not here. A row may make NO private def call and NO
// session-token call (R5: the rows are handed to the db untouched).
//
// A write call counts only when it answers the page's [result rows=N] for its
// N rows (a binary with no \$sql-exec-many answers an outcome carrying
// fail=CXER0136, which is no write: the counts would be a failure's).
//
// connector-58-budget-002. The module read is CX_CONNECTOR_LIB when set, else
// this repository's stdlib/connector.cx.

fn rb_cx() string {
	p := os.getenv('CONNECTOR_CX')
	if p != '' {
		return p
	}
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

fn rb_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

// rb_wrap — the counted module: each `[?def c--<name> … ($a $b)]` whose header
// is one line of plain parameters becomes `c--<name>--raw`, and a def of the
// old name counts `N:c--<name>` and calls it. Counting is an effect, so every
// def becomes impure.
fn rb_wrap(src string) string {
	mut out := []string{}
	mut wrappers := []string{}
	body :=
		src.replace('[\$session-token-get ', '[\$c--zz-stg ').replace('[\$session-token-put ', '[\$c--zz-stp ') +
		'\n[?def c--zz-stg scope=private impure [returns any] (\$a \$b)\n  [\$session-token-get \$a \$b]]\n[?def c--zz-stp scope=private impure [returns any] (\$a \$b \$c)\n  [\$session-token-put \$a \$b \$c]]\n'
	for ln in body.split('\n') {
		mut l := ln
		if l.starts_with('[?def ') {
			l = l.replace(' scope=private pure ', ' scope=private impure ').replace(' scope=public pure ',
				' scope=public impure ')
		}
		if !l.starts_with('[?def c--') || !l.trim_right(' ').ends_with(')') || !l.contains('(') {
			out << l
			continue
		}
		name := l.all_after('[?def ').all_before(' ')
		open := l.index('(') or { -1 }
		if open < 0 {
			out << l
			continue
		}
		mid := l[6 + name.len..open]
		params := l[open + 1..l.trim_right(' ').len - 1]
		toks := params.fields()
		mut names := []string{}
		mut plain := true
		for t in toks {
			if !t.starts_with('$') || t.contains('=') {
				plain = false
				break
			}
			names << t.all_before('::')
		}
		if !plain {
			out << l
			continue
		}
		out << '[?def ${name}--raw${mid}(${params})'
		mut cs := ['\$${name}--raw']
		cs << names
		call := cs.join(' ')
		wrappers << '[?def ${name}${mid}(${params})\n  [?let [= \$zz [\$prof-counter-inc "N:${name}"]] [${call}]]]'
	}
	return out.join('\n') + '\n' + wrappers.join('\n') + '\n'
}

const rb_bus = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=order-events version='1'
              [verbs [verb name=publish-order via=order-events effect=act
                       [summary 'Publish one order event on the declared subject.']
                       [intent [do :publish-order]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=100]]]]]
      [= $j [$journal:open 'mem://budget58/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://budget58/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $ok [$count [?to-sequence [?for [in $k [$range 1 @N@]]
               [where [?match [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [order [$string $k]]]]
                        [case [outcome @seq=$s] true] [else false]]]
               [yield $k]]]]]
      [= $cs [$prof-counter-all]]
  [?do [$env:write-line [?str 'RUN ok={$ok}']]
       [?to-sequence [?for [in $k [$map-keys $cs]] [yield [$env:write-line [?str 'P {$k} {[$map-get $cs $k]}']]]]]]]
"

// rb_first_prog — one handle's FIRST publish, then its first walk of that one
// message (page 1 and the empty page that commits it), the counters read after
// the open (A), after the publish (B) and after the walk (D).
const rb_first_prog = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=order-events version='1'
              [verbs [verb name=publish-order via=order-events effect=act
                       [summary 'Publish one order event on the declared subject.']
                       [intent [do :publish-order]]]
                     [verb name=drain-orders via=order-events effect=observe
                       [summary 'Drain the order events.'] [intent [do :drain-orders]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=100]]]]]
      [= $j [$journal:open 'mem://budget58/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://budget58/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $a [?if [= [$string $c@id] 'zz'] [then ()] [else [?to-sequence [?for [in $k [$map-keys [$prof-counter-all]]] [yield [?str 'A {$k} {[$map-get [$prof-counter-all] $k]}']]]]]]]
      [= $na [$count $a]]
      [= $r1 [?if [< $na 0] [then ()] [else [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [order '1']]]]]]
      [= $b [?if [= [$string $r1@seq] 'zz'] [then ()] [else [?to-sequence [?for [in $k [$map-keys [$prof-counter-all]]] [yield [?str 'B {$k} {[$map-get [$prof-counter-all] $k]}']]]]]]]
      [= $nb [$count $b]]
      [= $w1 [?if [< $nb 0] [then ()] [else [$connector:walk-each $c 'order-events/drain-orders' [do 'order-events/drain-orders'] [?fn ($o) null]]]]]
      [= $d [?if [= [$string $w1@rows] 'zz'] [then ()] [else [?to-sequence [?for [in $k [$map-keys [$prof-counter-all]]] [yield [?str 'D {$k} {[$map-get [$prof-counter-all] $k]}']]]]]]]
      [= $nd [$count $d]]
  [?do [$env:write-line [?str 'FIRST seq={$r1@seq} rows={$w1@rows} pages={$w1@pages} {$na} {$nb} {$nd}']]
       [$env:write-line [$str-join $a '\n']] [$env:write-line [$str-join $b '\n']] [$env:write-line [$str-join $d '\n']]]]
"

const rb_db = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/secrets' as=secrets]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/path' as=path]
[?lib 'cx-stdlib/process' as=process]
[?let [= $j [$journal:open 'mem://budget58/db' 'orders']]
      [= $b [$audit:bind $j {tenant: 'orders'}]]
      [= $d '@DIR@']
      [= $kf [$path:join $d 'master.key']]
      [= $kw [$io:write-file $kf '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n']]
      [= $km [$process:run ('chmod', '600', $kf)]]
      [= $url [$concat 'sqlite://' [$path:join $d 'orders.db']]]
      [= $db [$sql-open $url]]
      [= $t [$sql-exec $db 'CREATE TABLE orders (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)']]
      [= $cl [$sql-close $db]]
      [= $dep [deployment name=orders
                [runtime
                  [secrets [provider name=orders kind=sealed path=[$path:join $d 'orders.sealed'] key-from=[$concat 'file:' $kf]]]
                  [authz tenant=orders
                    [delegation d-orders [tenant orders] [from [principal operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:orders/sandbox'] [assurance :t1] [signature s]]]]]]
      [= $put [$secrets:put [$secrets:open $dep] 'handle:orders/sandbox/store' $url]]
      [= $host [host tenant=orders
                 [features
                   [feature name=orders-61 version='1'
                     [verbs
                       [verb name=add-orders effect=act via=order-store statement=add-order target='main.orders'
                         [summary 'Add a page of orders.'] [intent [do :add-orders [id] [at]]]]]
                     [source
                       [gateway name=order-store kind=db backend=sqlite isolation=serializable schema=main
                         [statement name=add-order op=write sql='INSERT INTO orders (id, updated_at) VALUES (:id, :at)']]]]]
                 [connector [binding feature=orders-61 gateway=order-store tenant=orders credential='handle:orders/sandbox/store']]
                 $dep]]
      [= $h [$connector:open $host 'orders-61']]
      [= $page [?fn ($p) [do 'orders-61/add-orders'
                           [?splice [?for [in $i [$range [+ [* [- $p 1] @ROWS@] 1] [* $p @ROWS@]]]
                                      [yield [row [id [$concat 'o-' [$string $i]]] [at '2026-09-13T09:00:00Z']]]]]]]]
      [= $ok [$connector:session $h 'order-store' [?fn ($hh) [$count [?to-sequence [?for [in $p [$range 1 @N@]]
               [where [?match [$connector:run $hh 'add-orders' [$page $p]] [case [result @rows=$k] [= [$string $k] '@ROWS@']] [else false]]]
               [yield $p]]]]]]]
      [= $cs [$prof-counter-all]]
  [?do [$env:write-line [?str 'RUN ok={$ok}']]
       [?to-sequence [?for [in $k [$map-keys $cs]] [yield [$env:write-line [?str 'P {$k} {[$map-get $cs $k]}']]]]]]]
"

// rb_counts — runs one arm (bus or db, n calls, rows a call) of the counted
// module and answers its private def / session-token call counts.
fn rb_counts(lib string, mode string, n int, rows int) map[string]int {
	dir := os.join_path(os.temp_dir(),
		'cx-rb-${mode}-${n}-${rows}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('run-budget: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := if mode == 'bus' { rb_bus } else { rb_db }
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, src.replace('@LIB@', lib).replace('@N@', '${n}').replace('@ROWS@',
		'${rows}').replace('@DIR@', dir)) or { panic(err) }
	r :=
		os.execute('CX_NATIVE=0 ${rb_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1')
	assert r.output.contains('RUN ok=${n}'), 'run-budget: ${mode} ${n} calls of ${rows} rows answer ok=${n}: ${r.output}'
	mut m := map[string]int{}
	for l in r.output.split_into_lines() {
		if l.starts_with('P N:') {
			f := l[4..].fields()
			if f.len == 2 {
				m[f[0]] = f[1].int()
			}
		}
	}
	return m
}

struct RbRead {
	defs int
	attr int
	st   int
	top  string
}

// rb_diff — b minus a, split into def calls, c--attr and session-token calls,
// with the defs called at least `per` times listed (per the unit).
fn rb_diff(a map[string]int, b map[string]int, per int) RbRead {
	mut defs := 0
	mut st := 0
	mut attr := 0
	mut top := []string{}
	for k, n in b {
		d := n - a[k] or { 0 }
		if k.starts_with('c--zz-') {
			st += d
		} else {
			defs += d
		}
		if k == 'c--attr' {
			attr = d
		}
		if d >= per {
			top << '${k}=${d / per}'
		}
	}
	return RbRead{defs, attr, st, top.join(' ')}
}

fn test_58_budget_002_a_publish_a_write_call_and_a_row_stay_inside_their_call_budget() {
	if !os.exists(rb_cx()) {
		eprintln('skip: no cx binary at ${rb_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-rb-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector-counted.cx')
	os.write_file(lib, rb_wrap(os.read_file(rb_src()) or {
		panic('run-budget: cannot read ${rb_src()}: ${err}')
	})) or { panic(err) }
	pb := rb_diff(rb_counts(lib, 'bus', 5, 1), rb_counts(lib, 'bus', 30, 1), 25)
	println('run-budget: a publish makes ${pb.defs / 25} def calls, ${pb.attr / 25} c--attr, ${pb.st / 25} session-token calls (${pb.top})')
	d1 := rb_counts(lib, 'db', 1, 20)
	d3 := rb_counts(lib, 'db', 3, 20)
	d3w := rb_counts(lib, 'db', 3, 60)
	wc := rb_diff(d1, d3, 2)
	println('run-budget: a write call makes ${wc.defs / 2} def calls, ${wc.attr / 2} c--attr, ${wc.st / 2} session-token calls (${wc.top})')
	wr := rb_diff(d3, d3w, 120)
	println('run-budget: a row makes ${wr.defs} / 120 def calls, ${wr.st} / 120 session-token calls (${wr.top})')
	// connector#55 B1 (the kept closure, c--bus-closure-of): the envelope and one tick an
	// attempt are the two defs; the session tokens are the verb's kept token, the ledger
	// before the call, the ledger read and written by the tick, and the slot a held walk
	// marks (DESIGN-55 asks 3; each of the five is read for an answer that can change)
	assert pb.defs <= 2 * 25, 'run-budget: a publish makes at most 2 private def calls, read ${pb.defs / 25}: ${pb.top}'
	assert pb.attr <= 0 * 25, 'run-budget: a publish makes at most 0 c--attr reads, read ${pb.attr / 25}'
	assert pb.st <= 5 * 25, 'run-budget: a publish makes at most 5 session-token calls, read ${pb.st / 25}'
	// https://github.com/cx-home/cx-platform-connector/issues/61 DESIGN-61 (4) S1
	// (the kept closure, c--db-closure-of): a kept write call is one token read,
	// the act scan, the envelope around the page, one ledger tick and the
	// record — 0 private def calls and 0 c--attr reads. Its session-token calls
	// are 5, the floor of a closure over today's tokens: the [resolved] token
	// (per handle), the session's held slot (per session, so not in the
	// closure), the ledger before the envelope (the record's attempts=) and the
	// tick's get + put inside it (the design's 3 counted neither the slot nor
	// the ledger read; NOTE pc61-p6a 12-17)
	assert wc.defs <= 24 * 2, 'run-budget: a write call makes at most 24 private def calls, read ${wc.defs / 2}: ${wc.top}'
	assert wc.attr <= 2 * 2, 'run-budget: a write call makes at most 2 c--attr reads, read ${wc.attr / 2}'
	assert wc.st <= 5 * 2, 'run-budget: a write call makes at most 5 session-token calls, read ${wc.st / 2}'
	assert wr.st == 0, 'run-budget: a row makes no session-token call, read ${wr.st} over 120 rows'
	assert wr.defs <= 1 * 120, 'run-budget: a row makes at most 1 private def calls, read ${wr.defs} over 120 rows: ${wr.top}'
}

// rb_first — the private defs called between two counter reads of
// rb_first_prog: how many calls, and how many defs were used for the FIRST time
// in the program (each is decoded and compiled then, once a process).
fn rb_first(out string, from string, to string) (int, int, string) {
	mut a := map[string]int{}
	mut b := map[string]int{}
	for l in out.split_into_lines() {
		f := l.fields()
		if f.len != 3 || !f[1].starts_with('N:c--') || f[1].starts_with('N:c--zz-') {
			continue
		}
		if f[0] == from {
			a[f[1][2..]] = f[2].int()
		} else if f[0] == to {
			b[f[1][2..]] = f[2].int()
		}
	}
	mut calls := 0
	mut first := []string{}
	for k, n in b {
		calls += n - a[k] or { 0 }
		if k !in a {
			first << k
		}
	}
	return calls, first.len, first.join(' ')
}

// cx-platform-connector#55 B5: what a program pays ONCE. The first publish of a
// kind=bus verb and the first page of a plain walk used to take the general path
// (plan, confine, send, perform, classify; walk-begin, the options, the page
// facts) and then load the lane every later call takes. They now start from the
// gateway's and the binding's facts. At connector main e424040 this program read
// 339 calls and 85 first-used defs for the publish, 652 calls and 52 for the
// walk. The ceilings are the counts at the commit that set them.
fn test_55_b5_the_first_publish_and_the_first_walk_stay_inside_their_budget() {
	if !os.exists(rb_cx()) {
		eprintln('skip: no cx binary at ${rb_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-rb-first-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector-counted.cx')
	os.write_file(lib, rb_wrap(os.read_file(rb_src()) or {
		panic('run-budget: cannot read ${rb_src()}: ${err}')
	})) or { panic(err) }
	prog := os.join_path(dir, 'first.cx')
	os.write_file(prog, rb_first_prog.replace('@LIB@', lib)) or { panic(err) }
	r :=
		os.execute('CX_NATIVE=0 ${rb_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random ${prog} 2>&1')
	assert r.output.contains('FIRST seq=1 rows=1 pages=2'), 'run-budget: the first publish and its walk answer seq=1 rows=1 pages=2: ${r.output}'
	pc, pf, pn := rb_first(r.output, 'A', 'B')
	wc, wf, wn := rb_first(r.output, 'B', 'D')
	println('run-budget: the first publish makes ${pc} def calls and uses ${pf} defs for the first time (${pn})')
	println('run-budget: the first walk (two pages) makes ${wc} def calls and uses ${wf} defs for the first time (${wn})')
	assert pc <= 180, 'run-budget: the first publish makes at most 180 private def calls, read ${pc}'
	assert pf <= 54, 'run-budget: the first publish uses at most 54 private defs for the first time, read ${pf}: ${pn}'
	assert wc <= 370, 'run-budget: a first walk of two pages makes at most 370 private def calls, read ${wc}'
	assert wf <= 36, 'run-budget: a first walk uses at most 36 private defs for the first time, read ${wf}: ${wn}'
}
