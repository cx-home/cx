module main

import os
import testenv
import time

// connector_drain_budget_test.v — the BUDGET of a drained bus message
// (cx-platform-connector#55 slice B2, DESIGN-55 design-connector61i 02:42 ET
// 12-17): what one message of a `walk-each` over a kind=bus gateway costs in
// the kit, counted, not timed. The module is wrapped as
// connector_run_budget_test.v wraps it (every private def `c--*` counts its
// calls), and every `$cx:serialize` goes through a counted def too. The
// counters are read right before and right after the walk, so the publishes
// are not in them. Messages published on an embedded fabric are drained with a
// consumer group, ack=on-process, 100 a page. A drained page of 100 makes
//   at most 2 private def calls a message (200 a page), and
//   no `$cx:serialize` of a message where the fabric states the entry's bytes=.
// A fabric that states none (cx-platform-fabric#33 owes it) leaves the module to
// measure each payload: the test then holds it to ONE serialize a message and
// prints that the bar of none is not read.
//
// connector-55-budget-003. The module read is CX_CONNECTOR_LIB when set, else
// this repository's stdlib/connector.cx.

fn dr_cx() string {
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

fn dr_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

// dr_wrap — the counted module: each `[?def c--<name> … ($a $b)]` whose header
// is one line of plain parameters becomes `c--<name>--raw`, and a def of the
// old name counts `N:c--<name>` and calls it. Counting is an effect, so every
// def becomes impure.
fn dr_wrap(src string) string {
	mut out := []string{}
	mut wrappers := []string{}
	body :=
		src.replace('[\$session-token-get ', '[\$c--zz-stg ').replace('[\$session-token-put ', '[\$c--zz-stp ').replace('[\$cx:serialize ', '[\$c--zz-ser ') +
		'\n[?def c--zz-stg scope=private impure [returns any] (\$a \$b)\n  [\$session-token-get \$a \$b]]\n[?def c--zz-stp scope=private impure [returns any] (\$a \$b \$c)\n  [\$session-token-put \$a \$b \$c]]\n[?def c--zz-ser scope=private impure [returns any] (\$a)\n  [\$cx:serialize \$a]]\n'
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

const dr_bus = r"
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
                       [summary 'Drain the order events the consumer group has not committed.']
                       [intent [do :drain-orders]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=100]]]]]
      [= $j [$journal:open 'mem://budget55/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://budget55/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $ok [$count [?to-sequence [?for [in $k [$range 1 @N@]]
               [where [?match [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [order [$string $k]]]]
                        [case [outcome @seq=$s] true] [else false]]]
               [yield $k]]]]]
      [= $c0 [?to-sequence [?for [in $k [$map-keys [$prof-counter-all]]] [yield [?str 'A {$k} {[$map-get [$prof-counter-all] $k]}']]]]]
      [= $_0 [?to-sequence [?for [in $l $c0] [yield [$env:write-line $l]]]]]
      [= $w [$connector:walk-each $c 'order-events/drain-orders' [do 'order-events/drain-orders'] [?fn ($o) null]]]
      [= $cs [$prof-counter-all]]
  [?do [?let [= $sub [$fabric:subscribe $fab 'orders' [?fn ($m) true] {group: 'probe', window: 1}]]
             [= $es [?to-sequence [?receive from=$sub max=1]]]
         [$env:write-line [?str 'BYTES {[$count [?to-sequence [?for [in $x $es] [where [?match $x@bytes [case $n::int true] [else false]]] [yield 1]]]]}']]]
       [$env:write-line [?str 'RUN ok={$ok} {[$cx:serialize $w]}']]
       [?to-sequence [?for [in $k [$map-keys $cs]] [yield [$env:write-line [?str 'P {$k} {[$map-get $cs $k]}']]]]]]]
"


// dr_counts — publishes n messages, drains them, and answers what the DRAIN
// alone called (the counters after the walk minus the counters before it).
fn dr_counts(lib string, n int) map[string]int {
	dir := os.join_path(os.temp_dir(), 'cx-dr-${n}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('drain-budget: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dr_bus.replace('@LIB@', lib).replace('@N@', '${n}')) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${dr_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random ${prog} 2>&1')
	assert r.output.contains('RUN ok=${n} ') && r.output.contains('rows=${n}]'), 'drain-budget: ${n} published, ${n} walked: ${r.output}'
	mut m := map[string]int{}
	for l in r.output.split_into_lines() {
		f := l.fields()
		if l == 'BYTES 1' {
			m['bytes-stated'] = 1
		}
		if f.len == 3 && f[1].starts_with('N:') {
			if f[0] == 'P' {
				m[f[1][2..]] += f[2].int()
			} else if f[0] == 'A' {
				m[f[1][2..]] -= f[2].int()
			}
		}
	}
	return m
}

fn test_55_budget_003_a_drained_message_stays_inside_its_call_budget() {
	if !os.exists(dr_cx()) {
		eprintln('skip: no cx binary at ${dr_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dr-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector-counted.cx')
	os.write_file(lib, dr_wrap(os.read_file(dr_src()) or {
		panic('drain-budget: cannot read ${dr_src()}: ${err}')
	})) or { panic(err) }
	// two full pages minus one: what ONE page of 100 costs, the walk's start and
	// its last empty pull cancelled.
	a := dr_counts(lib, 100)
	b := dr_counts(lib, 200)
	mut defs := 0
	mut ser := 0
	mut rows := []string{}
	for k, n in b {
		if k == 'bytes-stated' {
			continue
		}
		d := n - a[k] or { 0 }
		if k == 'c--zz-ser' {
			ser = d
		} else if !k.starts_with('c--zz-') {
			defs += d
		}
		if d > 0 {
			rows << '${k}=${d}'
		}
	}
	rows.sort()
	println('drain-budget: a page of 100 makes ${defs} def calls, ${ser} serialize calls (${rows.join(' ')})')
	assert defs <= 2 * 100, 'drain-budget: a drained message makes at most 2 private def calls, a page of 100 read ${defs}: ${rows.join(' ')}'
	// one serialize is the page's own [resume at=], not a message's.
	if b['bytes-stated'] or { 0 } > 0 {
		assert ser <= 1, 'drain-budget: a drained page serializes no message, a page of 100 read ${ser} serialize calls'
	} else {
		println('drain-budget: NOT READ: no serialize a message — this fabric states no bytes= on a received entry (cx-platform-fabric#33); ${ser} a page of 100')
		assert ser <= 101, 'drain-budget: a message is serialized at most once, a page of 100 read ${ser} serialize calls'
	}
}

// What the callback of a drain is handed (#55 B2's lean page answers as the
// general page does): every batch with its [resume], then the last, EMPTY batch
// with none, and the walk's own call attributes in the order the plan wrote
// them.
fn test_55_drain_hands_the_callback_every_batch_and_the_last_empty_one() {
	if !os.exists(dr_cx()) {
		eprintln('skip: no cx binary at ${dr_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dr-cb-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'cb.cx')
	src := dr_bus.replace('@LIB@', dr_src()).replace('@N@', '7').replace('size=100]', 'size=3]').replace('[?fn (\$o) null]',
		"[?fn (\$o) [\$env:write-line [?str 'CB {\$o@delivered} {[\$count [?to-sequence \$o/message]]} {[\$count [?to-sequence \$o/resume]]} {[\$string \$o/resume/@at]}']]]")
	assert src.contains('CB {') && src.contains('size=3]')
	os.write_file(prog, src) or { panic(err) }
	r := os.execute('${dr_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random ${prog} 2>&1')
	cbs := r.output.split_into_lines().filter(it.starts_with('CB ')).map(it.fields()[1..4].join(' '))
	assert cbs == ['3 3 1', '3 3 1', '1 1 1', '0 0 0'], 'drain: the callback is handed 3, 3, 1 and the empty batch: ${r.output}'
	assert r.output.contains('[walked pages=4 rows=7]'), r.output
	assert r.output.contains(' backend=nats endpoint=mem://budget55/bus op=consume '), 'drain: the resumed call keeps its attribute order: ${r.output}'
}
