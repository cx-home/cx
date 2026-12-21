module main

import os
import testenv
import time

// connector_publish_alloc_test.v — what ONE kind=bus PUBLISH allocates in the
// kit's own cx code (https://github.com/cx-home/cx-platform-connector/issues/88,
// DESIGN-88 piece P5 kit-forms, design-connector88b PIECES 20:37 ET 12-08).
//
// The program publishes N messages of P bytes through `$connector:run` over
// the embedded fabric (mem:// journal, ack=on-process, CX_NATIVE=0) and reads
// `$prof-mem-snapshot`'s gc-bytes-allocated-total around the metered publishes.
// The module is rewritten so its two builtin calls of a publish — the one
// `$fabric:publish` and the one `$audit:emit` (the record check in audit.cx
// and the journal append) — each add the bytes they allocate to the counter
// `W`; the KIT'S OWN bytes are the total less W. Those live in other repos
// (cx-platform-fabric#23, cx-platform-store#170) and are not this test's.
//
// A publish is read inside ONE process: 300 publishes first (the defs built,
// the module loaded and its cache read or written), then the bytes of the next
// 1,000 publishes over 1,000, at 1 KB and at 8 KB payloads. It was the
// difference of two processes (2,300 and 1,300 publishes), and each process
// carries its own start: a module-cache miss in one of them (a parallel test
// run shares the cache) moved a 1 KB read from 20.1 KB to 13.3 KB of kit-own
// bytes and failed alloc-002 at 1.87-1.95 B a byte with no copy added
// (https://github.com/cx-home/cx-platform-connector/issues/92). Each size runs
// twice and the lower kit-own read counts. Two bars:
//   connector-88-alloc-001 — the kit's own bytes of a 1 KB publish at most
//     ca88_own_bar: 48 KB, the design's 40 % of the 121 KB connector main
//     0633956 reads (cx core f7bcfad14);
//   connector-88-alloc-002 — the kit's own bytes grow at most ca88_slope_bar
//     bytes per payload byte between 1 KB and 8 KB (the event is not
//     serialized to read its size; the one copy left is the act's $string the
//     slot proof reads, exactly 1 B a byte — the bar allows 1 % of run noise,
//     72 B over the 7,168).
//
// The module read is CX_CONNECTOR_LIB when set, else this repository's
// stdlib/connector.cx; the cx is CONNECTOR_CX when set.

const ca88_own_bar = 48 * 1024

const ca88_slope_bar = 1.0

// the publishes before the metered ones, and the metered ones
const ca88_warm = 300

const ca88_n = 1000

fn ca88_cx() string {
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

fn ca88_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const ca88_snap = "[\$attr [\$prof-mem-snapshot] 'gc-bytes-allocated-total']"

// ca88_wrap — the module with its publish's two builtin calls metered.
fn ca88_wrap(src string) string {
	assert src.contains('[\$fabric:publish '), 'publish-alloc: the module calls \$fabric:publish'
	assert src.contains('[\$audit:emit '), 'publish-alloc: the module calls \$audit:emit'
	body := src.replace('[\$fabric:publish ', '[\$c--zz-pub ').replace('[\$audit:emit ',
		'[\$c--zz-emit ')
	return body +
		'\n[?def c--zz-pub scope=private impure [returns any] (\$a \$b \$c \$d)\n  [?let [= \$w0 ${ca88_snap}] [= \$r [\$fabric:publish \$a \$b \$c \$d]] [= \$_w [\$prof-counter-add "W" [- ${ca88_snap} \$w0]]] \$r]]\n' + '[?def c--zz-emit scope=private impure [returns any] (\$a \$b)\n  [?let [= \$w0 ${ca88_snap}] [= \$r [\$audit:emit \$a \$b]] [= \$_w [\$prof-counter-add "W" [- ${ca88_snap} \$w0]]] \$r]]\n'
}

const ca88_prog = r"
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
      [= $j [$journal:open 'mem://alloc88/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://alloc88/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $payload [$str:repeat 'x' @PAY@]]
      [= $ok0 [$count [?to-sequence [?for [in $k [$range 1 @WARM@]]
                [where [?match [$connector:run $c 'order-events/publish-order'
                                 [do 'order-events/publish-order' [?element 'order' [?attr 'k' [$string $k]] $payload]]]
                         [case [outcome @seq=$s] true] [else false]]]
                [yield $k]]]]]
      [= $t0 [$attr [$prof-mem-snapshot] 'gc-bytes-allocated-total']]
      [= $cs0 [$prof-counter-all]]
      [= $w0 [?if [$map-contains $cs0 'W'] [then [$map-get $cs0 'W']] [else 0]]]
      [= $ok [$count [?to-sequence [?for [in $k [$range [+ @WARM@ 1] [+ @WARM@ @N@]]]
               [where [?match [$connector:run $c 'order-events/publish-order'
                                [do 'order-events/publish-order' [?element 'order' [?attr 'k' [$string $k]] $payload]]]
                        [case [outcome @seq=$s] true] [else false]]]
               [yield $k]]]]]
      [= $t1 [$attr [$prof-mem-snapshot] 'gc-bytes-allocated-total']]
      [= $cs [$prof-counter-all]]
      [= $w1 [?if [$map-contains $cs 'W'] [then [$map-get $cs 'W']] [else 0]]]
  [$env:write-line [?str 'RUN warm={$ok0} ok={$ok} total={[- $t1 $t0]} w={[- $w1 $w0]}']]]
"

struct Ca88Read {
	total i64
	w     i64
}

fn ca88_run(lib string, n int, pay int) Ca88Read {
	dir := os.join_path(os.temp_dir(),
		'cx-ca88-${n}-${pay}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('publish-alloc: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, ca88_prog.replace('@LIB@', lib).replace('@WARM@', '${ca88_warm}').replace('@N@',
		'${n}').replace('@PAY@',
		'${pay}')) or { panic(err) }
	r :=
		os.execute('CX_NATIVE=0 ${ca88_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	assert r.output.contains('RUN warm=${ca88_warm} ok=${n} '), 'publish-alloc: ${ca88_warm} + ${n} publishes of ${pay} bytes answer ok: ${r.output}'
	line := r.output.split_into_lines().filter(it.starts_with('RUN '))[0]
	return Ca88Read{
		total: line.all_after('total=').all_before(' ').i64()
		w:     line.all_after('w=').all_before(' ').i64()
	}
}

// ca88_low — the lower kit-own read of two runs.
fn ca88_low(lib string, n int, pay int) Ca88Read {
	x := ca88_run(lib, n, pay)
	y := ca88_run(lib, n, pay)
	return if x.total - x.w <= y.total - y.w { x } else { y }
}

// ca88_own — the kit's own bytes a publish of `pay` bytes, and the builtins'.
fn ca88_own(lib string, pay int) (f64, f64) {
	b := ca88_low(lib, ca88_n, pay)
	own := f64(b.total - b.w) / f64(ca88_n)
	w := f64(b.w) / f64(ca88_n)
	println('publish-alloc pay=${pay}: own ${own:.0f} B, builtins ${w:.0f} B, whole ${own + w:.0f} B a publish')
	return own, w
}

fn test_88_alloc_001_002_a_publish_allocates_little_in_the_kit_own_code() {
	dir := os.join_path(os.temp_dir(), 'cx-ca88-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector.cx')
	os.write_file(lib, ca88_wrap(os.read_file(ca88_src()) or { panic(err) })) or { panic(err) }
	own1, _ := ca88_own(lib, 1024)
	own8, _ := ca88_own(lib, 8192)
	slope := (own8 - own1) / 7168.0
	println('publish-alloc: own slope ${slope:.2f} B a payload byte')
	assert own1 <= f64(ca88_own_bar), 'connector-88-alloc-001: the kit allocates ${own1:.0f} B of its own a 1 KB publish, over ${ca88_own_bar}'
	assert slope <= ca88_slope_bar * 1.01, 'connector-88-alloc-002: the kit allocates ${slope:.2f} B of its own a payload byte, over ${ca88_slope_bar}'
}
