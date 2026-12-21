module main

import os
import testenv
import time

// connector_db_call_instr_test.v — what ONE kept kind=db write call costs in
// the kit above the raw loop (https://github.com/cx-home/cx-platform-connector/issues/61,
// DESIGN-61 (3) slice S2 conn61-call, issuecomment-7754219969: "a call <= 0.5 M
// instructions and <= 32 KB allocated above the raw loop").
//
// Two programs write pages of 200 [row]s into a sqlite file:
// - kit: the call goes through `$connector:run` of a `kind=db` op=write verb inside
//   ONE `$connector:session` (the graded row's shape, dc61d w61s-name.cx);
// - raw: BEGIN + ONE `$sql-exec-many` + COMMIT a page on one link (w61raw.cx).
// Each program builds its pages the same way. It makes 50 calls first, so the defs
// are built and the module cache is read or written. Then `$perf:count` meters the
// next 200 calls in the same process. The collector is held off
// (VGC_NEXT_GC_MB=6000), so the instructions are the call path's and not a
// collection's. A call is the meter over 200. Each arm runs twice and the
// lower read counts.
// Two bars:
//   connector-61-call-001 — the kit's instructions a call above raw at most
//     cd61_instr_bar: 0.42 M (DESIGN-61 (5) S7, issuecomment-7805524341; 0.72 M
//     on e424040, 5.25 M on 9afc72a);
//   connector-61-call-002 — the kit's allocated bytes a call above raw at most
//     cd61_bytes_bar: 14 KB (20.5 KB on e424040, 214 KB on 9afc72a).
// The bytes bar asserts every run. The instruction bar asserts under
// CD61_BARS=1. Every run prints the numbers.
//
// The module read is CX_CONNECTOR_LIB when set, else this repository's
// stdlib/connector.cx. The cx is CONNECTOR_CX when set.

const cd61_instr_bar = 420000.0

const cd61_bytes_bar = 14336.0

const cd61_warm = 50

const cd61_meter = 200

fn cd61_cx() string {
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

fn cd61_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const cd61_rows = r"[?splice [?for [in $i [$range [+ [* [- $p 1] 200] 1] [* $p 200]]]
                                   [yield [row [id [$concat 'o-' [$string $i]]] [at '2026-09-13T09:00:00Z']]]]]"

const cd61_head = r"
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/perf' as=perf]
[?let [= $dst [$nth [$env:argv] 2]]
      [= $url [?str 'sqlite://{$dst}']]
      [= $db [$sql-open $url]]
      [= $t [$sql-exec $db 'CREATE TABLE orders (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)']]
      [= $cl [$sql-close $db]]
"

const cd61_kit = r"
[?lib '@LIB@' as=connector]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
@HEAD@
      [= $j [$journal:open 'mem://cd61' 'orders']]
      [= $b [$audit:bind $j {tenant: 'orders'}]]
      [= $dep [deployment name=orders
                [runtime
                  [secrets [provider name=orders kind=env]]
                  [authz tenant=orders
                    [delegation d-orders [tenant orders] [from [principal operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:orders'] [assurance :t1] [signature s]]]]]]
      [= $host [host tenant=orders
                 [features
                   [feature name=orders-61 version='1'
                     [verbs
                       [verb name=add-orders effect=act via=order-store statement=add-order target='main.orders'
                         [summary 'Add a page of orders.'] [intent [do :add-orders [id] [at]]]]]
                     [source
                       [gateway name=order-store kind=db backend=sqlite isolation=serializable schema=main
                         [statement name=add-order op=write sql='INSERT INTO orders (id, updated_at) VALUES (:id, :at)']]]]]
                 [connector [binding feature=orders-61 gateway=order-store tenant=orders credential='handle:orders/db-url']]
                 $dep $j]]
      [= $h [$connector:open $host 'orders-61']]
      [= $page [?fn ($p) [do 'orders-61/add-orders' @ROWS@]]]
      [= $call [?fn ($hh $p) [?match [$connector:run $hh 'add-orders' [$page $p]]
                               [case [err] 0] [else 1]]]]
      [= $loop [?fn ($hh) [?let [= $w [$count [?to-sequence [?for [in $p [$range 1 @WARM@]] [where [= [$call $hh $p] 1]] [yield $p]]]]]
                                [= $m [$perf:count [?fn () [$count [?to-sequence [?for [in $p [$range [+ @WARM@ 1] [+ @WARM@ @METER@]]] [where [= [$call $hh $p] 1]] [yield $p]]]]]]]
                            [?str 'RUN warm={$w} meter={$m@instructions} bytes={$m@bytes}']]]]
      [= $line [$connector:session $h 'order-store' $loop]]
      [= $d2 [$sql-open $url]]
      [= $n [$first [$sql-query $d2 'SELECT count(*) AS n FROM orders']/row/n]]
  [$env:write-line [?str '{$line} rows={$n}']]]
"

const cd61_raw = r"
@HEAD@
      [= $l [$sql-open $url]]
      [= $page [?fn ($p) [pg @ROWS@]]]
      [= $call [?fn ($p) [?let [= $pg [$page $p]]
                                [= $b0 [$sql-exec $l 'BEGIN']]
                                [= $r [$sql-exec-many $l 'INSERT INTO orders (id, updated_at) VALUES (:id, :at)' [?to-sequence $pg/row]]]
                                [= $e [$sql-exec $l 'COMMIT']]
                            [?match $r [case [err] 0] [else 1]]]]]
      [= $w [$count [?to-sequence [?for [in $p [$range 1 @WARM@]] [where [= [$call $p] 1]] [yield $p]]]]]
      [= $m [$perf:count [?fn () [$count [?to-sequence [?for [in $p [$range [+ @WARM@ 1] [+ @WARM@ @METER@]]] [where [= [$call $p] 1]] [yield $p]]]]]]]
      [= $d2 [$sql-open $url]]
      [= $n [$first [$sql-query $d2 'SELECT count(*) AS n FROM orders']/row/n]]
  [$env:write-line [?str 'RUN warm={$w} meter={$m@instructions} bytes={$m@bytes} rows={$n}']]]
"

fn cd61_prog(tmpl string, lib string) string {
	return tmpl.replace('@HEAD@', cd61_head).replace('@ROWS@', cd61_rows).replace('@LIB@',
		lib).replace('@WARM@', '${cd61_warm}').replace('@METER@', '${cd61_meter}')
}

// cd61_read — instructions and bytes a call of one program (the meter over
// cd61_meter calls), from one process.
fn cd61_read(dir string, name string, src string, k int) (f64, f64) {
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	db := os.join_path(dir, '${name}-${k}.db')
	cmd := 'env VGC_NEXT_GC_MB=6000 DB_URL=sqlite://${db} ${cd61_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} ${db}'
	r := os.execute(cmd + ' 2>&1')
	want := 'RUN warm=${cd61_warm} '
	assert r.output.contains(want) && r.output.contains(' rows=${(cd61_warm + cd61_meter) * 200}'), 'call-instr: ${name}: every call wrote its page: ${r.output}'
	line := r.output.split_into_lines().filter(it.contains('RUN warm='))[0]
	instr := line.all_after('meter=').all_before(' ').f64()
	bytes := line.all_after('bytes=').all_before(' ').f64()
	assert instr > 0, 'call-instr: ${name}: \$perf:count gave no instructions on this system: ${line}'
	return instr / f64(cd61_meter), bytes / f64(cd61_meter)
}

fn cd61_low(dir string, name string, src string) (f64, f64) {
	a1, b1 := cd61_read(dir, name, src, 1)
	a2, b2 := cd61_read(dir, name, src, 2)
	return if a1 < a2 { a1 } else { a2 }, if b1 < b2 { b1 } else { b2 }
}

fn test_61_call_001_002_a_kept_db_call_costs_little_above_the_raw_loop() {
	dir := os.join_path(os.temp_dir(), 'cx-cd61-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector.cx')
	os.write_file(lib, os.read_file(cd61_src()) or { panic(err) }) or { panic(err) }
	ki, kb := cd61_low(dir, 'kit', cd61_prog(cd61_kit, lib))
	ri, rb := cd61_low(dir, 'raw', cd61_prog(cd61_raw, lib))
	di := ki - ri
	db := kb - rb
	kim := ki / 1e6
	kbk := kb / 1024.0
	rim := ri / 1e6
	rbk := rb / 1024.0
	dim := di / 1e6
	dbk := db / 1024.0
	ibm := cd61_instr_bar / 1e6
	bbk := cd61_bytes_bar / 1024.0
	println('call-instr: a kept db call: kit ${kim:.3f} M / ${kbk:.1f} KB, raw ${rim:.3f} M / ${rbk:.1f} KB; above raw ${dim:.3f} M (bar ${ibm:.2f}) and ${dbk:.1f} KB (bar ${bbk:.0f})')
	assert db <= cd61_bytes_bar, 'connector-61-call-002: a kept db call allocates ${dbk:.1f} KB above the raw loop, over ${bbk:.0f} KB'
	if os.getenv('CD61_BARS') != '1' {
		// the instruction count moves with the box and its load: CD61_BARS=1
		// asserts it, every run prints it
		return
	}
	assert di <= cd61_instr_bar, 'connector-61-call-001: a kept db call spends ${dim:.3f} M instructions above the raw loop, over ${ibm:.2f} M'
}
