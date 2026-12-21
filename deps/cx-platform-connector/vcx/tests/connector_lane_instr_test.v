module main

import os
import testenv
import time

// connector_lane_instr_test.v — the instructions ONE kept-lane kind=bus
// PUBLISH spends in the kit's own cx code, outside the fabric call and the
// audit emit (https://github.com/cx-home/cx-platform-connector/issues/55,
// DESIGN-55 piece P4 kit-lane, issuecomment-7579400252: "a budget row over
// 2,000 kept-lane publishes at 16 B and 8 KB on the embedded mem:// tier").
//
// The program publishes N messages of P bytes through `$connector:run` over
// the embedded fabric (mem:// journal, ack=on-process) — the kept publish
// lane from the second publish on. The module is rewritten so its two calls
// that live in other repos are constant stubs: `$fabric:publish` answers one
// receipt, `$audit:emit` answers null (cx-platform-fabric and
// cx-platform-store own those costs: DESIGN-55 pieces fabric-wire,
// store-append, audit-emit). What is left is the kit's lane and the caller's
// loop. The caller's loop is read on its own arm — the same program with
// `run` itself a constant stub — and taken out.
//
// Instructions retired are the process's (macOS `/usr/bin/time -l`, Linux
// `perf stat -e instructions:u`), read as the difference of 3,000 and 1,000
// publishes over 2,000 so start-up cancels. Each count runs twice after one
// warm run (the module cache) and the lower read counts. Two bars:
//   connector-55-lane-001 — the kit's own instructions a 16 B publish at most
//     cl55_own_bar: 0.15 M (DESIGN-55 §4 kit-lane; ~0.80 M on connector main
//     27dd0b4, cx v0.18.0-dev+349f5b3e86);
//   connector-55-lane-002 — at most cl55_slope_bar instructions more a payload
//     byte between 16 B and 8 KB: 2 (42 on that main — the slot proof's five
//     `$str-contains` scans of the act's one `$string`).
//
// The two bars assert under CL55_BARS=1 only: after DESIGN-55 P4's step 2 the
// lane reads over the design's 0.3 M rule line, so the rest is core's
// (https://github.com/cx-home/cx-core-code/issues/413); every run prints the
// numbers.
//
// The module read is CX_CONNECTOR_LIB when set, else this repository's
// stdlib/connector.cx; the cx is CONNECTOR_CX when set.

const cl55_own_bar = 150000.0

const cl55_slope_bar = 2.0

fn cl55_cx() string {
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

fn cl55_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const cl55_run_head = '[?def run scope=public impure [effects [read] [write] [net] [clock] [env] [random]] [returns element]\n     (\$connector::element \$verb::string \$intent::element \$opts::map {})\n'

// cl55_wrap — the module with the publish's fabric call and audit emit
// stubbed; `floor` also stubs `run` (the caller's own loop).
fn cl55_wrap(src string, floor bool) string {
	assert src.contains('[\$fabric:publish '), 'lane-instr: the module calls \$fabric:publish'
	assert src.contains('[\$audit:emit '), 'lane-instr: the module calls \$audit:emit'
	mut body := src.replace('[\$fabric:publish ', '[\$c--zz-pub ').replace('[\$audit:emit ',
		'[\$c--zz-emit ')
	if floor {
		assert body.contains(cl55_run_head), 'lane-instr: the module defines run as read'
		body = body.replace(cl55_run_head, cl55_run_head +
			'  [?if [= \$verb ""] [then [outcome]] [else [outcome op=publish seq=1]]]]\n[?def c--zz-run scope=private impure [returns element] (\$connector::element \$verb::string \$intent::element \$opts::map {})\n')
	}
	return body +
		'\n[?def c--zz-pub scope=private impure [returns any] (\$a \$b \$c \$d) [?element "receipt" [?attr "seq" 1] [?attr "hash" "h"]]]\n' +
		'[?def c--zz-emit scope=private impure [returns any] (\$a \$b) null]\n'
}

const cl55_prog = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?let [= $f [feature name=order-events version='1'
              [verbs [verb name=publish-order via=order-events effect=act
                       [summary 'Publish one order event on the declared subject.']
                       [intent [do :publish-order]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=100]]]]]
      [= $j [$journal:open 'mem://lane55/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane55/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $payload [$str:repeat 'x' @PAY@]]
      [= $ok [$count [?to-sequence [?for [in $k [$range 1 @N@]]
               [where [?match [$connector:run $c 'order-events/publish-order'
                                [do 'order-events/publish-order' [?element 'order' [?attr 'k' [$string $k]] $payload]]]
                        [case [outcome @seq=$s] true] [else false]]]
               [yield $k]]]]]
  [$env:write-line [?str 'RUN ok={$ok}']]]
"

// cl55_instr — instructions retired by one run of `lib` at n publishes of
// pay bytes.
fn cl55_instr(dir string, lib string, n int, pay int) i64 {
	prog := os.join_path(dir, 'run-${n}-${pay}.cx')
	os.write_file(prog, cl55_prog.replace('@LIB@', lib).replace('@N@', '${n}').replace('@PAY@',
		'${pay}')) or { panic(err) }
	tf := os.join_path(dir, 'time-${n}-${pay}.txt')
	cmd := '${cl55_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog}'
	$if macos {
		r := os.execute('/usr/bin/time -l -o ${tf} ${cmd} 2>&1')
		assert r.output.contains('RUN ok=${n}'), 'lane-instr: ${n} publishes of ${pay} bytes answer ok=${n}: ${r.output}'
		for l in (os.read_file(tf) or { '' }).split_into_lines() {
			if l.contains('instructions retired') {
				return l.trim_space().all_before(' ').i64()
			}
		}
		assert false, 'lane-instr: /usr/bin/time -l printed no instructions retired'
	} $else {
		r := os.execute('perf stat -x, -e instructions:u -o ${tf} ${cmd} 2>&1')
		assert r.output.contains('RUN ok=${n}'), 'lane-instr: ${n} publishes of ${pay} bytes answer ok=${n} (perf stat on PATH?): ${r.output}'
		for l in (os.read_file(tf) or { '' }).split_into_lines() {
			if l.contains('instructions') {
				return l.all_before(',').i64()
			}
		}
		assert false, 'lane-instr: perf stat printed no instructions count'
	}
	return 0
}

fn cl55_low(dir string, lib string, n int, pay int) i64 {
	a := cl55_instr(dir, lib, n, pay)
	b := cl55_instr(dir, lib, n, pay)
	return if a < b { a } else { b }
}

// cl55_per — instructions a publish of `lib` at pay bytes (3,000 less 1,000
// over 2,000).
fn cl55_per(dir string, lib string, pay int) f64 {
	cl55_instr(dir, lib, 300, pay)
	a := cl55_low(dir, lib, 1000, pay)
	b := cl55_low(dir, lib, 3000, pay)
	return f64(b - a) / 2000.0
}

fn test_55_lane_001_002_a_kept_lane_publish_spends_little_in_the_kit() {
	dir := os.join_path(os.temp_dir(), 'cx-cl55-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(cl55_src()) or { panic(err) }
	lib := os.join_path(dir, 'connector.cx')
	os.write_file(lib, cl55_wrap(src, false)) or { panic(err) }
	flib := os.join_path(dir, 'connector-floor.cx')
	os.write_file(flib, cl55_wrap(src, true)) or { panic(err) }
	floor := cl55_per(dir, flib, 16)
	w16 := cl55_per(dir, lib, 16)
	w8k := cl55_per(dir, lib, 8192)
	own := w16 - floor
	slope := (w8k - w16) / f64(8192 - 16)
	fm := floor / 1e6
	w16m := w16 / 1e6
	w8km := w8k / 1e6
	ownm := own / 1e6
	barm := cl55_own_bar / 1e6
	println('lane-instr: caller floor ${fm:.3f} M; lane+caller ${w16m:.3f} M at 16 B, ${w8km:.3f} M at 8 KB; kit own ${ownm:.3f} M a publish (bar ${barm:.2f}); ${slope:.2f} instr a payload byte (bar ${cl55_slope_bar:.0f})')
	if os.getenv('CL55_BARS') != '1' {
		// the bars wait on https://github.com/cx-home/cx-core-code/issues/413 (the
		// tree walker's per-form price, DESIGN-55 §4's rule for kit-lane): the
		// numbers print every run; CL55_BARS=1 asserts them
		return
	}
	assert own <= cl55_own_bar, 'connector-55-lane-001: the kit spends ${ownm:.3f} M instructions of its own a 16 B kept-lane publish, over ${barm:.2f} M'
	assert slope <= cl55_slope_bar, 'connector-55-lane-002: the kit spends ${slope:.2f} instructions more a payload byte, over ${cl55_slope_bar:.0f}'
}
