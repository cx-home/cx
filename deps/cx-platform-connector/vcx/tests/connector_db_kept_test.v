module main

import os
import testenv
import time

// connector_db_kept_test.v — connector-61-kept-001: a kind=db WRITE call's
// record parts are kept (cx-platform-connector#61, #58 P3 cut 18): c--record-p
// keeps the parts of a page write whose outcome carries exactly one [result]
// under the verb, the result's changes=, the decision and the status, and a
// later call with the same key rebuilds its [audit] row from them with a
// fresh at=. The pin runs ONE program — seven page writes through
// \$connector:session (2, 2, 1, 3, 2 rows, then a page whose first row repeats
// a key: CXER6307 (sqlite 19), refused, nothing written, then 2 rows) — over the module as
// it is and with the db key switched off (every call derives its parts), and
// asserts the same answers and the same records (at= masked, records as a
// sorted list). The writes must be real: the cx must carry \$sql-exec-many
// (a cx without it answers every write fail=CXER0136 — the test reads red).
//
// connector-61-r5-001 — R5's proof of absence for a page of rows (cut 19):
// \`plan\` gives an act whose every field is a [row] one \$string of the act and
// one \$str-contains a needle before the per-slot walk. Nine values (plain, an
// address, two handles, CR, LF, NUL, ':/' and a false 'xhandle:' hit) in three
// shapes (the first row's at, the second row's at, a row's id) read the same
// answer, code and message with the proof and with the walk alone.
//
// connector-61-class-001 — the db adapter's default class row read once (cut
// 20): the module rewritten so c--db-class-row computes that row BOTH ways
// (the adapter table's "db-default" and the walk c--db-class-row-of) and
// refuses CXER9999 when they differ; kept-001's and r5-001's programs run on
// it with no refusal and their answers unchanged.
//
// connector-61-kit-001 — c--send's kit for kind=db (cut 21): the module with
// the kit's condition switched off (every db call through the generic send)
// reads kept-001's and r5-001's programs exactly as the module does.
//
// connector-61-typed-001 — the per-row path binds a row's value AS WRITTEN
// (RULING (DISPATCHER, DECIDE-1) 12:26 ET 12-08 (2): one binding rule on the
// per-row and the named path, db_access.md §7.1): a page of four rows into a
// table with an INTEGER column n and an untyped column u stores an int field
// as an integer in both, a string of digits as text in u (integer in n by the
// column's affinity), a null field as NULL in both (before: the text 'null'),
// and a decimal field as its text, as before (§7.1 binds no decimal; the named
// path refuses one and falls back here).
//
// connector-61-named-001 — NAMED ROWS (RULING (DISPATCHER, DECIDE-1) 08:32 ET
// 12-08 (4) and 12:26 (1), db_access.md §7.5): a page whose statement's :name
// placeholders are exactly its first row's field names rides on the call as
// the act wrote it and reaches ONE \$sql-exec-many as named rows; a refusal
// found before any row ran (CXER0100: a decimal §7.1 binds no way, or a cx
// whose \$sql-exec-many takes no named rows) re-runs today's per-row path.
// typed-001's program reads the SAME answer and the SAME stored bytes (typeof
// and quote of every cell: int, digit string, null, decimal; INTEGER and
// untyped columns) with the module as it is and with the named path switched
// off. On a cx that takes named rows, the module with the fallback broken
// still writes typed-001's three exact rows, so the named path ran.
//
// The module read is CX_CONNECTOR_LIB when set, else this repository's
// stdlib/connector.cx; CONNECTOR_CX the cx binary.

fn dk_cx() string {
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

fn dk_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const dk_on = '[?if [and [= [\$name \$request] "call"] [= [\$str-trim-chars [\$string [?else \$request@op ""]] ":"] "write"]]'
const dk_off = '[?if false'

const dk_prog = r"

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
      [= $page [?fn ($ids) [do 'orders-61/add-orders' [?splice [?for [in $i $ids] [yield [row [id [$concat 'o-' [$string $i]]] [at '2026-09-13T09:00:00Z']]]]]]]]
      [= $one [?fn ($hh $ids) [?match [$connector:run $hh 'add-orders' [$page $ids]]
                                [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']]
                                [case $a [$cx:serialize $a]]]]]
      [= $out [$connector:session $h 'order-store' [?fn ($hh) [?to-sequence (
               [$one $hh (1, 2)], [$one $hh (3, 4)], [$one $hh (5)], [$one $hh (6, 7, 8)], [$one $hh (9, 10)], [$one $hh (10, 11)], [$one $hh (12, 13)])]]]]
      [= $q [?to-sequence [$audit:query {module: 'connector'}]/audit]]
  [?do [?to-sequence [?for [in $l $out] [yield [$env:write-line [?str 'A {$l}']]]]]
       [$env:write-line [?str 'RECORDS {[$count $q]}']]
       [?to-sequence [?for [in $r $q] [yield [$env:write-line [$cx:serialize $r]]]]]]]

"

fn dk_run(tag string, lib string) string {
	dir := os.join_path(os.temp_dir(), 'cx-dk-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dk_prog.replace('@LIB@', lib).replace('@DIR@', dir)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1')
	mut out := []string{}
	for l in r.output.split_into_lines() {
		mut x := l
		i := x.index(" at='") or { -1 }
		if i >= 0 {
			j := x.index_after("'", i + 5) or { -1 }
			if j > i {
				x = x[..i] + ' at=X' + x[j + 1..]
			}
		}
		out << x
	}
	s := out.join('\n')
	k := s.index('RECORDS ') or { return s }
	mut recs := s[k..].split('\n\n')
	recs.sort()
	return s[..k] + recs.join('\n\n')
}

const dk_proof = '[= \$t [?if [and [> \$nk 0] [= \$nk [\$count [?to-sequence \$intent/row]]]] [then [\$string \$intent]] [else ()]]]'
const dk_walk = '[= \$t ()]'

const dk_slots = r"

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
      [= $vals ('plain', 'http://evil.example/x', 'handle:orders/x', 'handle:orders/sandbox/store', [$concat 'a' @Q@\r@Q@ 'b'], [$concat 'a' @Q@\n@Q@ 'b'], [$concat 'a' @Q@\u0000@Q@ 'b'], 'a:/b', 'xhandle:y')]
      [= $one [?fn ($hh $a) [?match [$connector:run $hh 'add-orders' $a]
                                [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']]
                                [case $r [?str 'OK {[$string $r@rows]}']]]]]
      [= $out [$connector:session $h 'order-store' [?fn ($hh) [?to-sequence [?for [in $k [$range 1 [$count $vals]]]
               [yield [?let [= $v [$nth $vals $k]] [= $u [$concat 'u' [$string $k]]]
                        [$str-join ([$one $hh [do 'orders-61/add-orders' [row [id [$concat $u 'a']] [at $v]] [row [id [$concat $u 'b']] [at 'ok']]]],
                                    [$one $hh [do 'orders-61/add-orders' [row [id [$concat $u 'c']] [at 'ok']] [row [id [$concat $u 'd']] [at $v]]]],
                                    [$one $hh [do 'orders-61/add-orders' [row [id [$concat $u $v]] [at 'ok']]]]) ' | ']]]]]]]]
  [?to-sequence [?for [in $l $out] [yield [$env:write-line [?str 'S {$l}']]]]]]

"

fn dk_slot_run(tag string, lib string) string {
	dir := os.join_path(os.temp_dir(), 'cx-dk5-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dk_slots.replace('@LIB@', lib).replace('@DIR@', dir).replace('@Q@', '"')) or { panic(err) }
	return os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1').output
}

fn test_61_r5_001_the_rows_proof_of_absence_answers_what_the_walk_answers() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk5-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-r5: cannot read ${dk_src()}: ${err}') }
	assert src.count(dk_proof) == 1, 'db-r5: plan carries its rows proof exactly once'
	proof := os.join_path(dir, 'connector-proof.cx')
	walk := os.join_path(dir, 'connector-walk.cx')
	os.write_file(proof, src) or { panic(err) }
	os.write_file(walk, src.replace(dk_proof, dk_walk)) or { panic(err) }
	a := dk_slot_run('proof', proof)
	b := dk_slot_run('walk', walk)
	assert a.starts_with('S OK 2 | OK 2 | OK 1'), 'db-r5: clean pages are written (the cx must carry sql-exec-many): ${a#[..400]}'
	for code in ['CXER6319', 'CXER6311'] {
		assert a.contains(code), 'db-r5: some needle refuses ${code}: ${a#[..1200]}'
	}
	assert a == b, 'db-r5: the proof and the walk answer the same for every value and shape'
	mutant := src.replace('[\$str-contains \$x "\\n"]', 'false')
	assert mutant != src, 'db-r5: the LF needle is spelt as the mutant expects'
	os.write_file(os.join_path(dir, 'connector-mutant.cx'), mutant) or { panic(err) }
	assert dk_slot_run('mutant', os.join_path(dir, 'connector-mutant.cx')) != b, 'db-r5: a proof without the LF needle reads differently'
}

const dk_dflt = '[then [\$map-get [\$map-get \$c--adapter-table "db-default"] "row"]]'
const dk_both = '[then [?let [= \$k1 [\$map-get [\$map-get \$c--adapter-table "db-default"] "row"]] [= \$k2 [\$c--db-class-row-of \$a \$outcome \$backend \$code]] [?if [= [\$cx:serialize \$k1] [\$cx:serialize \$k2]] [then \$k1] [else [?element "err" [?attr "code" "cx-err:CXER9999"] [?attr "message" "the db default row differs"]]]]]]'

fn test_61_class_001_the_db_default_row_read_once_is_the_walks_row() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk6-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-class: cannot read ${dk_src()}: ${err}') }
	assert src.count(dk_dflt) == 1, 'db-class: c--db-class-row reads the default row exactly once'
	both := os.join_path(dir, 'connector-both.cx')
	own := os.join_path(dir, 'connector-own.cx')
	os.write_file(both, src.replace(dk_dflt, dk_both)) or { panic(err) }
	os.write_file(own, src) or { panic(err) }
	a := dk_run('both', both)
	assert !a.contains('CXER9999'), 'db-class: the default row differs from the walk: ${a#[..600]}'
	assert a == dk_run('own', own), 'db-class: checking both rows changes no answer and no record'
	s2 := dk_slot_run('both-slots', both)
	assert !s2.contains('CXER9999'), 'db-class: the default row differs from the walk: ${s2#[..600]}'
	assert s2 == dk_slot_run('own-slots', own), 'db-class: checking both rows changes no slot answer'
}

const dk_kit = '[?if [and [?let [= \$kk [\$string \$kept@kind]] [or [= \$kk "bus"] [= \$kk "db"]]] [and [= [\$string \$kept/policy@backoff] "exponential"] [= [\$string \$kept/policy@jitter] "equal"]]]'

fn test_61_kit_001_the_db_send_kit_answers_what_the_generic_send_answers() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk7-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-kit: cannot read ${dk_src()}: ${err}') }
	assert src.count(dk_kit) == 1, 'db-kit: c--send carries its kit condition exactly once'
	kit := os.join_path(dir, 'connector-kit.cx')
	gen := os.join_path(dir, 'connector-generic.cx')
	os.write_file(kit, src) or { panic(err) }
	os.write_file(gen, src.replace(dk_kit, '[?if false')) or { panic(err) }
	a := dk_run('kit', kit)
	assert a.contains("A [result changes='3' "), 'db-kit: the pages are written: ${a#[..400]}'
	assert a == dk_run('generic', gen), 'db-kit: the kit and the generic send read the same answers and records'
	assert dk_slot_run('kit-slots', kit) == dk_slot_run('generic-slots', gen), 'db-kit: the kit and the generic send answer the same slot refusals'
}

const dk_typed = r"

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
      [= $t [$sql-exec $db 'CREATE TABLE orders (id VARCHAR(16) PRIMARY KEY NOT NULL, n INTEGER, u)']]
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
                         [summary 'Add a page of orders.'] [intent [do :add-orders [id] [n] [u]]]]]
                     [source
                       [gateway name=order-store kind=db backend=sqlite isolation=serializable schema=main
                         [statement name=add-order op=write sql='INSERT INTO orders (id, n, u) VALUES (:id, :n, :u)']]]]]
                 [connector [binding feature=orders-61 gateway=order-store tenant=orders credential='handle:orders/sandbox/store']]
                 $dep]]
      [= $h [$connector:open $host 'orders-61']]
      [= $out [$connector:session $h 'order-store' [?fn ($hh) [?match [$connector:run $hh 'add-orders'
                 [do 'orders-61/add-orders' [row [id 'a'] [n 5] [u 5]] [row [id 'b'] [n '5'] [u '5']] [row [id 'c'] [n null] [u null]] [row [id 'd'] [n 2.5] [u 'x']]]]
                 [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']] [case $a [$cx:serialize $a]]]]]]
      [= $db2 [$sql-open $url]]
      [= $q [$sql-query $db2 'SELECT id, typeof(n) AS tn, quote(n) AS qn, typeof(u) AS tu, quote(u) AS qu FROM orders ORDER BY id']]
  [?do [$env:write-line [?str 'A {$out}']] [$env:write-line [$cx:serialize $q]]]]
"

fn test_61_typed_001_the_per_row_path_binds_a_value_as_written() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk8-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dk_typed.replace('@LIB@', dk_src()).replace('@DIR@', dir)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1')
	o := r.output.replace('\n', ' ').split(' ').filter(it != '').join(' ')
	assert o.contains("A [result changes='4' "), 'db-typed: the page is written: ${o}'
	assert o.contains("[row [id a] [tn integer] [qn '5'] [tu integer] [qu '5'] ]"), 'db-typed: an int field is an integer in both columns: ${o}'
	assert o.contains('[row [id b] [tn integer] [qn \'5\'] [tu text] [qu "\'5\'"] ]'), 'db-typed: a string of digits is text in the untyped column: ${o}'
	assert o.contains("[row [id c] [tn 'null'] [qn NULL] [tu 'null'] [qu NULL] ]"), 'db-typed: a null field is NULL, never the text null: ${o}'
	assert o.contains("[row [id d] [tn real] [qn '2.5']"), 'db-typed: a decimal field binds its text, as before: ${o}'
}

fn test_61_kept_001_a_kept_db_write_record_reads_as_the_derived_one() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-kept: cannot read ${dk_src()}: ${err}') }
	assert src.count(dk_on) == 1, 'db-kept: c--record-kept-key carries its db write branch exactly once'
	on := os.join_path(dir, 'connector-on.cx')
	off := os.join_path(dir, 'connector-off.cx')
	os.write_file(on, src) or { panic(err) }
	os.write_file(off, src.replace(dk_on, dk_off)) or { panic(err) }
	a := dk_run('on', on)
	b := dk_run('off', off)
	assert a.contains("A [result changes='3' "), 'db-kept: a page of three rows is written (the cx must carry sql-exec-many): ${a#[..600]}'
	assert a.contains('A ERR cx-err:CXER6307'), 'db-kept: the page repeating a key is refused: ${a#[..900]}'
	assert a.contains('RECORDS 7'), 'db-kept: every call wrote its one record'
	assert a.contains('rows=3]'), 'db-kept: a record carries its page rows'
	assert a == b, 'db-kept: the kept db record and the derived one read the same answers and records'
}

const dk_named_fit = '[= \$named [and \$paged [and [= \$sp ""] [and [not \$zbind] [not \$cbind]]]]]'
const dk_fallback = "[= \$back [?match \$res0 [case [err @code='cx-err:CXER0100'] true] [else false]]]"

fn dk_run_typed(dir string, name string, lib string, rows string) string {
	src := os.read_file(dk_src()) or { panic(err) }
	if !src.contains(dk_named_fit) || !src.contains(dk_fallback) {
		panic('named-001: the module no longer spells the named fit / fallback this test switches')
	}
	mod := os.join_path(dir, '${name}.cx')
	os.write_file(mod, lib) or { panic(err) }
	sub := os.join_path(dir, name)
	os.mkdir_all(sub) or { panic(err) }
	mut prog := dk_typed.replace('@LIB@', mod).replace('@DIR@', sub)
	if rows != '' {
		prog = prog.replace(" [row [id 'd'] [n 2.5] [u 'x']]", rows)
	}
	pf := os.join_path(dir, '${name}-run.cx')
	os.write_file(pf, prog) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${pf} 2>&1')
	return r.output.replace('\n', ' ').split(' ').filter(it != '').join(' ')
}

fn test_61_named_001_the_named_and_the_per_row_path_store_the_same_bytes() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk9-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic(err) }
	named := dk_run_typed(dir, 'named', src, '')
	perrow := dk_run_typed(dir, 'perrow', src.replace(dk_named_fit, '[= \$named false]'), '')
	assert named.contains("A [result changes='4' "), 'named-001: the page is written: ${named}'
	assert named.contains('[row [id c] [tn \'null\'] [qn NULL]'), 'named-001: null is NULL: ${named}'
	// at= and last-rowid differ by nothing here: one program, one fresh db each.
	assert named == perrow, 'named-001: the named and the per-row path read alike:\nNAMED  ${named}\nPERROW ${perrow}'
	// Does this cx take named rows at all? (kit A and older answer CXER0100.)
	probe := os.join_path(dir, 'probe.cx')
	os.write_file(probe, "[?let [= \$db [\$sql-open 'sqlite://${dir}/probe.db']] [= \$t [\$sql-exec \$db 'CREATE TABLE t (a)']] [\$sql-exec-many \$db 'INSERT INTO t (a) VALUES (:a)' ([row [a 1]])]]") or { panic(err) }
	pr := os.execute('${dk_cx()} --allow-all ${probe} 2>&1')
	if pr.output.contains('CXER0100') || pr.output.contains('CXER0136') || pr.exit_code != 0 {
		eprintln('named-001: this cx takes no named rows (${pr.output.trim_space()}); the fallback carried the page — the named-path arm needs a cx with db d79e49a')
		return
	}
	broken := dk_run_typed(dir, 'nofallback', src.replace(dk_fallback, "[= \$back [?match \$res0 [case [err @code='cx-err:CXER0100'] [\$str-to-int 'the fallback ran']] [else false]]]"), ' ')
	assert broken.contains("A [result changes='3' "), 'named-001: with the fallback broken the page is still written, so the named path ran: ${broken}'
	for row in ['a', 'b', 'c'] {
		i := perrow.index('[row [id ${row}]') or { panic('no row ${row}') }
		rest := perrow[i..]
		k := rest.index('] ]') or { panic('row ${row} unterminated') }
		want := rest[..k + 3]
		assert broken.contains(want), 'named-001: row ${row} stored as on the per-row path (${want}): ${broken}'
	}
}

// connector-94-row-001 — the credential rule reads each FIELD of a page's
// [row] (https://github.com/cx-home/cx-platform-connector/issues/94): a value
// that starts with `handle:` ('handle:orders/x') or is the credential handle
// ('handle:orders/sandbox/store'), in a row's FIRST field (id) or its LAST
// (at), at row 1, 100 or 200 of a 200-row page, is refused CXER6310
// (credential-inline), as the same value in a field of its own is. Before it
// the row was read as its fields' text joined, so only a value in the first
// field was refused and one in `at` was written. A clean page writes 200.
const dk_94 = r"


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
      [= $vals ('handle:orders/x', 'handle:orders/sandbox/store')]
      [= $page [?fn ($tag $v $fld $pos) [do 'orders-61/add-orders' [?splice [?for [in $i [$range 1 200]]
                 [yield [row [id [?if [and [= $i $pos] [= $fld 'id']] [then $v] [else [$concat $tag [$concat '-' [$string $i]]]]]]
                             [at [?if [and [= $i $pos] [= $fld 'at']] [then $v] [else '2026-09-13T09:00:00Z']]]]]]]]]]
      [= $one [?fn ($hh $a) [?match [$connector:run $hh 'add-orders' $a]
                                [case [err @code=$ec] [$string $ec]]
                                [case $r [$concat 'OK ' [$string $r@rows]]]]]]
      [= $vline [?fn ($hh $k $fld $p) [$concat 'V ' [$concat [$string $k] [$concat ' ' [$concat $fld [$concat ' ' [$concat [$string $p] [$concat ' '
                  [$one $hh [$page [$concat 'p' [$concat [$string $k] [$concat $fld [$string $p]]]] [$nth $vals $k] $fld $p]]]]]]]]]]]
      [= $out [$connector:session $h 'order-store'
                [?fn ($hh) [?let [= $c [$one $hh [$page 'c' 'x' 'none' 0]]]
                                 [= $vs [?to-sequence [?for [in $k (1, 2)]
                                          [yield [$str-join [?to-sequence [?for [in $fld ('id', 'at')]
                                            [yield [$str-join [?to-sequence [?for [in $p (1, 100, 200)] [yield [$vline $hh $k $fld $p]]]] '|']]]] '|']]]]]
                             [$concat 'C ' [$concat $c [$concat '|' [$str-join $vs '|']]]]]]]]
  [$env:write-line $out]]

"

fn test_94_row_001_a_handle_in_any_field_of_a_row_is_refused() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk94-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dk_94.replace('@LIB@', dk_src()).replace('@DIR@', dir)) or { panic(err) }
	out := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1').output
	assert out.contains('C OK 200'), 'db-94: a clean page writes 200 rows (the cx must carry sql-exec-many): ${out#[..600]}'
	mut n := 0
	for l in out.replace('|', '\n').split_into_lines() {
		if l.starts_with('V ') {
			n++
			assert l.ends_with(' cx-err:CXER6310'), 'db-94: refused credential-inline: ${l}'
		}
	}
	assert n == 12, 'db-94: 2 values x 2 fields x 3 rows read: ${out#[..900]}'
}

// connector-61-call-003 — the kept db plan keeps the slot check on EVERY call
// (https://github.com/cx-home/cx-platform-connector/issues/61, DESIGN-61 (3) S2
// conn61-call cut 1; RULINGS design-connector61g 19:35 and 19:56 ET 12-15):
// c--plan-kept keeps a kind=db page's plan for the session (c--db-plan-kept).
// For EACH needle ('://', 'handle:', the credential handle, CR, LF, NUL) and
// EACH row position (first, middle, last of a 200-row page) the program reads
// that page as the FIRST call of its own process (unkept: `plan`; the kept
// plan lives in the session tokens, which every handle of the feature in one
// process reads by the same id) and, in ONE long session whose
// first call is a clean page (the plan is kept), as a kept call followed by a
// clean page. The kept call answers what the unkept first call answers, err
// code and message (today's `plan` refuses '://' CXER6319 and CR, LF, NUL
// CXER6311; a value holding 'handle:' or the credential handle is a db
// parameter and is written, on both paths); the clean call after it writes
// its 200 rows. Red reads: the module with c--db-plan-kept's needle test switched off
// (a kept path that skips the check) answers the kept calls differently; the
// module whose kept build carries only the page's first row writes ONE row
// on the clean call after a needle, so that call runs kept.
const dk_kept_on = '[then [\$c--db-plan-kept \$conn \$g \$v \$b \$intent]]'
const dk_kept_off = '[then [\$plan \$g \$v \$b \$intent]]'

const dk_needles = r"

[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/secrets' as=secrets]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/path' as=path]
[?lib 'cx-stdlib/process' as=process]
[?let [= $j [$journal:open 'mem://budget58/dbn' 'orders']]
      [= $b [$audit:bind $j {tenant: 'orders'}]]
      [= $d '@DIR@']
      [= $kf [$path:join $d 'master.key']]
      [= $kw [$io:write-file $kf '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n']]
      [= $km [$process:run ('chmod', '600', $kf)]]
      [= $url [$concat 'sqlite://' [$path:join $d 'orders.db']]]
      [= $db [$sql-open $url]]
      [= $t [$sql-exec $db 'CREATE TABLE IF NOT EXISTS orders (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)']]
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
      [= $vals ('http://evil.example/x', 'handle:orders/x', 'handle:orders/sandbox/store', [$concat 'a' @Q@\r@Q@ 'b'], [$concat 'a' @Q@\n@Q@ 'b'], [$concat 'a' @Q@\u0000@Q@ 'b'])]
      [= $poss (1, 100, 200)]
      [= $page [?fn ($tag $bad $pos) [do 'orders-61/add-orders' [?splice [?for [in $i [$range 1 200]]
                 [yield [row [id [$concat $tag [$concat '-' [$string $i]]]] [at [?if [= $i $pos] [then $bad] [else '2026-09-13T09:00:00Z']]]]]]]]]]
      [= $tag [?fn ($c $k $p) [$concat $c [$concat [$string $k] [$concat 'x' [$string $p]]]]]]
      [= $ln [?fn ($c $k $p $a) [$concat $c [$concat ' ' [$concat [$string $k] [$concat ' ' [$concat [$string $p] [$concat ' ' $a]]]]]]]]
      [= $one [?fn ($hh $a) [?match [$connector:run $hh 'add-orders' $a]
                                [case [err @code=$ec @message=$em] [$concat 'ERR ' [$concat [$string $ec] [$concat ' ' [$string $em]]]]]
                                [case $r [$concat 'OK ' [$string $r@rows]]]]]]
      [= $arg [$nth [$env:argv] 2]]
      [= $out [?if [not [= $arg 'kept']]
                [then [$str-join [?to-sequence [?for [in $k [$range 1 [$count $vals]]]
                        [yield [$str-join [?to-sequence [?for [in $p $poss] [where [= [$tag 'f' $k $p] $arg]]
                          [yield [$connector:session $h 'order-store' [?fn ($hh) [$ln 'F' $k $p [$one $hh [$page [$tag 'f' $k $p] [$nth $vals $k] $p]]]]]]]] @Q@\n@Q@]]]] @Q@\n@Q@]]
                [else [$connector:session $h 'order-store'
                 [?fn ($hh) [?let [= $c0 [$one $hh [$page 'c0' 'ok' 0]]]
                                  [= $rest [?to-sequence [?for [in $k [$range 1 [$count $vals]]]
                                             [yield [$str-join [?to-sequence [?for [in $p $poss]
                                               [yield [?let [= $kr [$one $hh [$page [$tag 'k' $k $p] [$nth $vals $k] $p]]]
                                                            [= $ar [$one $hh [$page [$tag 'a' $k $p] 'ok' 0]]]
                                                        [$concat [$ln 'K' $k $p $kr] [$concat @Q@\n@Q@ [$ln 'A' $k $p $ar]]]]]]] @Q@\n@Q@]]]]]
                              [$concat 'C0 ' [$concat $c0 [$concat @Q@\n@Q@ [$str-join $rest @Q@\n@Q@]]]]]]]]]]
  [$env:write-line $out]]

"

fn dk_needle_run(tag string, lib string) map[string]string {
	dir := os.join_path(os.temp_dir(), 'cx-dk6-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, dk_needles.replace('@LIB@', lib).replace('@DIR@', dir).replace('@Q@', '"')) or { panic(err) }
	mut args := ['kept']
	for k in 1 .. 7 {
		for p in [1, 100, 200] {
			args << 'f${k}x${p}'
		}
	}
	mut m := map[string]string{}
	for a in args {
		out := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} ${a} 2>&1').output
		for l in out.split_into_lines() {
			f := l.split_nth(' ', 4)
			if f.len == 4 && f[0] in ['F', 'K', 'A'] {
				m['${f[0]} ${f[1]} ${f[2]}'] = f[3]
			} else if f.len >= 2 && f[0] == 'C0' {
				m['C0'] = l[3..]
			} else if l.trim_space() != '' {
				m['?${a} ${m.len}'] = l
			}
		}
	}
	return m
}

// dk_needle_judge — '' when every kept call answers its fresh first call's
// err and every call after it writes its 200 rows, else the first difference.
fn dk_needle_judge(m map[string]string) string {
	if m['C0'] or { '' } != 'OK 200' {
		return 'the clean first call of the kept session: ${m['C0'] or { 'missing' }}'
	}
	for k in 1 .. 7 {
		for p in [1, 100, 200] {
			f := m['F ${k} ${p}'] or { return 'no fresh read for needle ${k} row ${p}: ${m}' }
			kk := m['K ${k} ${p}'] or { return 'no kept read for needle ${k} row ${p}' }
			a := m['A ${k} ${p}'] or { return 'no call after needle ${k} row ${p}' }
			if kk != f {
				return 'needle ${k} row ${p}: kept "${kk}" != fresh "${f}"'
			}
			if a != 'OK 200' {
				return 'needle ${k} row ${p}: the call after answers "${a}"'
			}
		}
	}
	return ''
}

fn test_61_call_003_a_kept_db_call_refuses_every_needle_at_every_row_as_the_first_call_does() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk6-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-call-003: cannot read ${dk_src()}: ${err}') }
	assert src.count(dk_kept_on) == 1, 'db-call-003: c--plan-kept takes the kept db plan exactly once'
	mk := dk_needle_run('kept', dk_src())
	g := dk_needle_judge(mk)
	assert g == '', 'db-call-003: ${g}'
	for k, code in {'1': 'CXER6319', '4': 'CXER6311', '5': 'CXER6311', '6': 'CXER6311'} {
		for p in ['1', '100', '200'] {
			assert (mk['K ${k} ${p}'] or { '' }).contains(code), 'db-call-003: needle ${k} row ${p} is refused ${code} on a kept call: ${mk['K ${k} ${p}'] or { 'missing' }}'
		}
	}
	i := src.index('[?def c--db-kept-call ') or { panic('db-call-003: no c--db-kept-call') }
	j := src.index_after('\n\n', i) or { src.len }
	def := src[i..j]
	chk := '[then [none]]\n      [else [?element "call"'
	assert def.count(chk) == 1, 'db-call-003: the kept plan spells its needle branch as the mutant expects'
	assert src.count(dk_clo_scan) == 1, 'db-call-003: the kept closure spells its act scan as the mutant expects'
	skip := (src[..i] + def.replace(chk, '[then [?element "call" [?splice [\$attrs [\$first [?to-sequence \$pkt/attrs]]]] [?splice [?to-sequence \$intent/row]] [?splice [?to-sequence [\$first [?to-sequence \$pkt/tail]]/*]]]]\n      [else [?element "call"') + src[j..]).replace(dk_clo_scan,
		'[\$count \$intent/row]')
	os.write_file(os.join_path(dir, 'connector-skip.cx'), skip) or { panic(err) }
	assert dk_needle_judge(dk_needle_run('skip', os.join_path(dir, 'connector-skip.cx'))) != '', 'db-call-003: a kept path that skips the needle test reads red'
	bld := '\$intent\n'
	assert def.count(bld) == 1, 'db-call-003: the kept build is spelt as the mutant expects'
	// the verb's first call keeps the lean bundle (RULING 00:55 ET 12-16), so the call after
	// a needle runs lean: the mutant cuts the lean attempt's rows to the first as well
	assert src.count(dk_lean_rows) == 1, 'db-call-003: the lean attempt hands its rows as the mutant expects'
	assert src.count(dk_page_rows) == 1, 'db-call-003: the lean attempt hands its rows to [$sql-exec-page] as the mutant expects'
	broken := dk_clo_one((src[..i] + def.replace(bld, '[?splice [?to-sequence [\$first [?to-sequence \$intent/row]]]]\n') + src[j..]).replace(dk_lean_rows,
		'[\$string \$bn@backend] [?to-sequence [\$first \$rows]]]').replace(dk_page_rows, '[\$string \$bn@sql] [?to-sequence [\$first \$rows]]]'))
	os.write_file(os.join_path(dir, 'connector-broken.cx'), broken) or { panic(err) }
	mb := dk_needle_run('broken', os.join_path(dir, 'connector-broken.cx'))
	assert (mb['A 1 1'] or { '' }) == 'OK 1', 'db-call-003: the call after a needle runs kept (a kept build of one row writes one): ${mb['A 1 1'] or { 'missing' }}'
}

// connector-61-call-004 / -005 / -006 — the kept db call (DESIGN-61 (3) S2
// conn61-call cut 3: c--db-send-kept, one kept-call def for the session's
// held link; authorize stays on every call). ONE program, two verbs on one
// gateway (add-orders into orders, add-orders-b into orders_b), in ONE
// session: A [1 2], A [3 4], A [1 5] (a repeated key: refused CXER6307,
// nothing written), A [6 7], A [8 9], B [1 2], B [3 4], A [10 11]; then each
// table's row count and every audit record (at= masked, sorted).
// - call-004: the module reads the SAME answers, counts and records, field
//   for field, as the module with the kept db plan and the kept db call
//   both switched off (every call through `plan` and c--send).
// - call-005: a kept call after an err plans again. With the kept build
//   carrying only a page's first row (the kept [call] of c--db-kept-call, and
//   the rows c--db-lean hands the lean attempt), the kept calls write one row; the call
//   after the refused page writes both (planned), the one after it one
//   (kept again). Red: the same module without the drop writes one.
// - call-006: a second verb gets its own plan: B's pages land in orders_b.
//   Red: the module whose kept plan key does not name the verb.
const dk_c3 = r"

[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/secrets' as=secrets]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/path' as=path]
[?lib 'cx-stdlib/process' as=process]
[?let [= $j [$journal:open 'mem://budget58/dbc3' 'orders']]
      [= $b [$audit:bind $j {tenant: 'orders'}]]
      [= $d '@DIR@']
      [= $kf [$path:join $d 'master.key']]
      [= $kw [$io:write-file $kf '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n']]
      [= $km [$process:run ('chmod', '600', $kf)]]
      [= $url [$concat 'sqlite://' [$path:join $d 'orders.db']]]
      [= $db [$sql-open $url]]
      [= $t [$sql-exec $db 'CREATE TABLE orders (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)']]
      [= $t2 [$sql-exec $db 'CREATE TABLE orders_b (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)']]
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
                         [summary 'Add a page of orders.'] [intent [do :add-orders [id] [at]]]]
                       [verb name=add-orders-b effect=act via=order-store statement=add-order-b target='main.orders_b'
                         [summary 'Add a page of b orders.'] [intent [do :add-orders-b [id] [at]]]]]
                     [source
                       [gateway name=order-store kind=db backend=sqlite isolation=serializable schema=main
                         [statement name=add-order op=write sql='INSERT INTO orders (id, updated_at) VALUES (:id, :at)']
                         [statement name=add-order-b op=write sql='INSERT INTO orders_b (id, updated_at) VALUES (:id, :at)']]]]]
                 [connector [binding feature=orders-61 gateway=order-store tenant=orders credential='handle:orders/sandbox/store']]
                 $dep]]
      [= $h [$connector:open $host 'orders-61']]
      [= $pa [?fn ($ids) [do 'orders-61/add-orders' [?splice [?for [in $i $ids] [yield [row [id [$concat 'o-' [$string $i]]] [at '2026-09-13T09:00:00Z']]]]]]]]
      [= $pb [?fn ($ids) [do 'orders-61/add-orders-b' [?splice [?for [in $i $ids] [yield [row [id [$concat 'o-' [$string $i]]] [at '2026-09-13T09:00:00Z']]]]]]]]
      [= $page [?fn ($vb $ids) [?if [= $vb 'add-orders'] [then [$pa $ids]] [else [$pb $ids]]]]]
      [= $one [?fn ($hh $vb $ids) [?match [$connector:run $hh $vb [$page $vb $ids]]
                                [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']]
                                [case $a [$cx:serialize $a]]]]]
      [= $out [$connector:session $h 'order-store' [?fn ($hh) [?to-sequence (
               [$one $hh 'add-orders' (1, 2)], [$one $hh 'add-orders' (3, 4)], [$one $hh 'add-orders' (1, 5)], [$one $hh 'add-orders' (6, 7)],
               [$one $hh 'add-orders' (8, 9)], [$one $hh 'add-orders-b' (1, 2)], [$one $hh 'add-orders-b' (3, 4)], [$one $hh 'add-orders' (10, 11)], [$one $hh 'add-orders' (12, 13, 14)])]]]]
      [= $d2 [$sql-open $url]]
      [= $na [$first [$sql-query $d2 'SELECT count(*) AS n FROM orders']/row/n]]
      [= $nb [$first [$sql-query $d2 'SELECT count(*) AS n FROM orders_b']/row/n]]
      [= $q [?to-sequence [$audit:query {module: 'connector'}]/audit]]
  [?do [?to-sequence [?for [in $l $out] [yield [$env:write-line [?str 'A {$l}']]]]]
       [$env:write-line [?str 'COUNTS {$na} {$nb}']]
       [$env:write-line [?str 'RECORDS {[$count $q]}']]
       [?to-sequence [?for [in $r $q] [yield [$env:write-line [$cx:serialize $r]]]]]]]

"

fn dk_c3_run(tag string, lib string) string {
	return dk_c3_run_prog(tag, lib, dk_c3)
}

fn dk_c3_run_prog(tag string, lib string, text string) string {
	dir := os.join_path(os.temp_dir(), 'cx-dk7-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, text.replace('@LIB@', lib).replace('@DIR@', dir)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${dk_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-subprocess --allow-random ${prog} 2>&1')
	mut out := []string{}
	for l in r.output.split_into_lines() {
		mut x := l
		i := x.index(" at='") or { -1 }
		if i >= 0 {
			j := x.index_after("'", i + 5) or { -1 }
			if j > i {
				x = x[..i] + ' at=X' + x[j + 1..]
			}
		}
		out << x
	}
	s := out.join('\n')
	k := s.index('RECORDS ') or { return s }
	mut recs := s[k..].split('\n\n')
	recs.sort()
	return s[..k] + recs.join('\n\n')
}

fn dk_c3_answers(s string) []string {
	mut a := []string{}
	for l in s.split_into_lines() {
		if l.starts_with('A ') {
			x := l[2..]
			a << if x.starts_with('ERR ') { x.split(' ')#[..2].join(' ') } else if x.contains("rows='") { 'OK ' + x.all_after("rows='").all_before("'") } else if x.contains('rows=') { 'OK ' + x.all_after('rows=').all_before(' ').all_before(']') } else { x }
		}
	}
	return a
}

const dk_send_on = '[\$c--db-send-fits \$kept \$signed \$sopts]'
const dk_drop_on = '[= \$_d [\$c--db-plan-drop \$conn \$v \$kept]]'
const dk_pk_on = '[= \$pk [\$concat [\$string [?else \$v@name ""]] "\\u001edb-plan"]]'
const dk_lean_on = '[then [\$c--db-lean-keep \$conn \$verb \$vgb \$opts \$r]]'
const dk_lean_rows = '[\$string \$bn@backend] \$rows]'
// https://github.com/cx-home/cx-platform-db/issues/20: a held link's page is written by
// [$sql-exec-page]; the mutant cuts the rows it is handed to the first as well
const dk_page_rows = '[\$string \$bn@sql] \$rows]'
const dk_lean_signed = '[= \$signed \$req]'
// https://github.com/cx-home/cx-platform-connector/issues/61 DESIGN-61 (4) S1: the kept
// call is one closure (c--db-closure-of); the mutants reach it too — its act
// scan (dk_clo_scan, DESIGN-61 (5) S7: one [$sql-page-rows] over the act), the
// act it hands [$sql-exec-page] as its rows (dk_clo_page) and
// c--db-perform-rows on a refused page (dk_clo_rows), and the trap its first
// binding (dk_clo_first)
const dk_clo_scan = '[\$sql-page-rows \$intent \$ndl]'
const dk_clo_page = '[\$sql-exec-page \$link \$sql \$intent]'
const dk_clo_rows = '[\$c--db-kept-call \$bn \$intent] \$sql \$backend \$rows]'
const dk_clo_first = '[?let [= \$nk [?if [= [\$map-size \$opts] 0] [then [\$sql-page-rows \$intent \$ndl]] [else 0]]]'

// dk_clo_one — the closure's rows cut to the page's first row (the call-003 /
// call-005 kept build of one row)
fn dk_clo_one(src string) string {
	assert src.count(dk_clo_page) == 1 && src.count(dk_clo_rows) == 1, 'db-call: the kept closure hands its rows as the mutant expects'
	return src.replace(dk_clo_page, '[\$sql-exec-page \$link \$sql [?to-sequence [\$first [?to-sequence \$intent/row]]]]').replace(dk_clo_rows,
		'[\$c--db-kept-call \$bn \$intent] \$sql \$backend [?to-sequence [\$first \$rows]]]')
}

fn dk_kept_def(src string) (int, int) {
	i := src.index('[?def c--db-kept-call ') or { panic('db-call: no c--db-kept-call') }
	j := src.index_after('\n\n', i) or { src.len }
	return i, j
}

fn test_61_call_004_005_006_the_kept_db_call() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk7-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-call: cannot read ${dk_src()}: ${err}') }
	for c in [dk_kept_on, dk_lean_on] {
		assert src.count(c) == 1, 'db-call: the module spells `${c}` once'
	}
	for c in [dk_send_on, dk_pk_on] {
		assert src.count(c) == 2, 'db-call: the module spells `${c}` twice (the full path and the lean bundle)'
	}
	assert src.count(dk_drop_on) == 3, 'db-call: the module spells `${dk_drop_on}` three times (the full path, the lean bundle and the kept closure)'
	off := os.join_path(dir, 'connector-off.cx')
	os.write_file(off, src.replace(dk_kept_on, dk_kept_off).replace(dk_send_on, 'false').replace(dk_lean_on, '[then null]')) or { panic(err) }
	a := dk_c3_run('on', dk_src())
	b := dk_c3_run('off', off)
	assert dk_c3_answers(a) == ['OK 2', 'OK 2', 'ERR cx-err:CXER6307', 'OK 2', 'OK 2', 'OK 2', 'OK 2', 'OK 2', 'OK 3'], 'db-call-004: the answers (the cx must carry sql-exec-many): ${a#[..1500]}'
	assert a.contains('COUNTS 13 4'), 'db-call-004/006: orders holds 13 rows and orders_b 4: ${a#[..1500]}'
	assert a == b, 'db-call-004: the kept db call reads the same answers, counts and audit records, field for field, as plan + c--send'
	// call-005: a kept build of the page's first row only
	i, j := dk_kept_def(src)
	def := src[i..j]
	bld := '\$intent\n'
	assert src.count(dk_lean_rows) == 1, 'db-call-005: the lean attempt hands its rows as the mutant expects'
	assert src.count(dk_page_rows) == 1, 'db-call-005: the lean attempt hands its rows to [$sql-exec-page] as the mutant expects'
	one := dk_clo_one((src[..i] + def.replace(bld, '[?splice [?to-sequence [\$first [?to-sequence \$intent/row]]]]\n') + src[j..]).replace(dk_lean_rows,
		'[\$string \$bn@backend] [?to-sequence [\$first \$rows]]]').replace(dk_page_rows, '[\$string \$bn@sql] [?to-sequence [\$first \$rows]]]'))
	os.write_file(os.join_path(dir, 'connector-one.cx'), one) or { panic(err) }
	os.write_file(os.join_path(dir, 'connector-one-nodrop.cx'), one.replace(dk_drop_on, '[= \$_d null]')) or { panic(err) }
	m1 := dk_c3_answers(dk_c3_run('one', os.join_path(dir, 'connector-one.cx')))
	assert m1.len == 9 && m1[1] == 'OK 1' && m1[3] == 'OK 2' && m1[4] == 'OK 1', 'db-call-005: after the refused page the next call plans (2 rows), the one after is kept (1 row): ${m1}'
	m2 := dk_c3_answers(dk_c3_run('one-nodrop', os.join_path(dir, 'connector-one-nodrop.cx')))
	assert m2.len == 9 && m2[3] == 'OK 1', 'db-call-005: without the drop the call after the err stays kept (red): ${m2}'
	// call-006: the kept plan key names no verb
	nokey := src.replace(dk_pk_on, '[= \$pk "db-plan"]')
	os.write_file(os.join_path(dir, 'connector-nokey.cx'), nokey) or { panic(err) }
	n := dk_c3_run('nokey', os.join_path(dir, 'connector-nokey.cx'))
	assert !n.contains('COUNTS 13 4'), 'db-call-006: a kept plan shared by two verbs writes B elsewhere (red): ${n#[..600]}'
}

// connector-98-page-001 / -002 — a refused page never leaves its transaction open, and a lone row
// with one field is a row (https://github.com/cx-home/cx-platform-connector/issues/98). The
// call-004 program with the act list swapped:
// - 001: after warm pages, each page the statement cannot take (a missing field, a text row, an
//   empty row, a row of attributes) is refused CXER6307, and the page after it is written. Red
//   on 06785b4: the pages after the first such refusal are refused as well.
// - 002: the verb B writes a one-column table; one row a page, two rows a page, planned and kept,
//   all written. Red on 06785b4: the one-row page is refused, and so is every page after it.
fn dk_98_prog(acts []string) string {
	i := dk_c3.index('[?fn (\$hh) [?to-sequence (') or { panic('db-98: the act list moved') }
	j := dk_c3.index_after(')]]]]\n', i) or { panic('db-98: the act list end moved') }
	mut l := []string{}
	for x in acts {
		vb := if x.starts_with('B ') { 'add-orders-b' } else { 'add-orders' }
		l << "[?match [\$connector:run \$hh '${vb}' [do 'orders-61/${vb}' ${x[2..]}]] [case [err @code=\$ec @message=\$em] [?str 'ERR {\$ec} {\$em}']] [case \$a [\$cx:serialize \$a]]]"
	}
	return dk_c3[..i] + '[?fn (\$hh) [?to-sequence (' + l.join(',\n ') + dk_c3[j..]
}

fn dk_98_page(ids ...string) string {
	return 'A ' + ids.map("[row [id '${it}'] [at 'x']]").join('')
}

fn test_98_page_001_a_refused_page_rolls_back_and_the_next_page_is_written() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	a := dk_c3_answers(dk_c3_run_prog('p98', dk_src(), dk_98_prog([dk_98_page('1', '2'),
		dk_98_page('3'), dk_98_page('4'), "A [row [id 'm']]", dk_98_page('5'), "A [row 'x']",
		dk_98_page('6'), 'A [row]', dk_98_page('7'), "A [row id='q' at='x']", dk_98_page('8', '9')])))
	bad := 'ERR cx-err:CXER6307'
	assert a == ['OK 2', 'OK 1', 'OK 1', bad, 'OK 1', bad, 'OK 1', bad, 'OK 1', bad, 'OK 2'], 'db-98: a refused page is refused alone: ${a}'
}

fn test_98_page_002_a_lone_row_with_one_field_is_written() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	text := dk_98_prog(["B [row [id 'a']]", "B [row [id 'b']]", "B [row [id 'c']][row [id 'd']]",
		"B [row [id 'e']]", "B [row [id 'f']]", dk_98_page('1')]).replace('orders_b (id VARCHAR(16) PRIMARY KEY NOT NULL, updated_at VARCHAR(32) NOT NULL)',
		'orders_b (id VARCHAR(16) PRIMARY KEY NOT NULL)').replace('INSERT INTO orders_b (id, updated_at) VALUES (:id, :at)',
		'INSERT INTO orders_b (id) VALUES (:id)').replace('[do :add-orders-b [id] [at]]', '[do :add-orders-b [id]]')
	s := dk_c3_run_prog('p98b', dk_src(), text)
	a := dk_c3_answers(s)
	assert a == ['OK 1', 'OK 1', 'OK 2', 'OK 1', 'OK 1', 'OK 1'], 'db-98: one row of one field is written: ${a}'
	assert s.contains('COUNTS 1 6'), 'db-98: the one-column table holds 6 rows: ${s#[..900]}'
}

// connector-98-capture-001 — the mysql log's rows of a ONE-column table: an insert, a delete and an
// update each answer their [row] (the same field read, c--my-change-rows; read over a copy of
// the module that exports the def). Red on 06785b4: the insert and the delete are an err.
fn test_98_capture_001_a_one_column_table_is_captured() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk98-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-98: cannot read ${dk_src()}: ${err}') }
	def := '[?def c--my-change-rows scope=private'
	assert src.count(def) == 1, 'db-98: the module spells `${def}` once'
	lib := os.join_path(dir, 'connector-open.cx')
	os.write_file(lib, src.replace(def, '[?def c--my-change-rows scope=public')) or { panic(err) }
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, r"[?lib 'cx-stdlib/env' as=env]
[?lib '@LIB@' as=c]
[?let [= $one [?fn ($rs) [$env:write-line [?match [$c:c--my-change-rows $rs] [case [err @message=$m] [?str 'ERR {$m}']]
        [case $v [?str '{[$count $v]} {[$string [$first $v]/cx_op]} {[$string [$first $v]/id]}']]]]]]
  [?do [$one [rows op=insert [row [col name=id 'a']]]] [$one [rows op=delete [row [col name=id 'b']]]]
       [$one [rows op=update [row [before [col name=id 'c']] [after [col name=id 'd']]]]] [$one [rows op=insert [row [col name=id 'e'] [col name=at 'x']]]]]]
".replace('@LIB@', lib)) or { panic(err) }
	r := os.execute('${dk_cx()} --allow-read --allow-env ${prog} 2>&1')
	assert r.output.split_into_lines()#[..4] == ['1 insert a', '1 delete b', '1 update d', '1 insert e'], 'db-98-capture: ${r.output}'
}

// connector-61-call-007 — a db gateway that carries auth= runs unkept: `open`
// takes only no auth= or auth=none on a kind=db gateway (any other scheme is
// CXER6308), and the lean bundle is kept only for a gateway with no auth=
// (authorize is skipped on a lean call). The call-004 program with auth=none
// on its gateway reads the same answers, counts and records, field for field,
// as the all-off module, and as a module whose lean call answers an err if it
// ever runs (so it never runs). Red: the same trap module with no auth= on
// the gateway answers the trap.
fn test_61_call_007_a_db_gateway_with_auth_none_runs_unkept() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk8-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-call-007: cannot read ${dk_src()}: ${err}') }
	gw := 'kind=db backend=sqlite'
	assert dk_c3.count(gw) == 1, 'db-call-007: the call-004 program spells its gateway as the test expects'
	assert src.count(dk_lean_signed) == 1, 'db-call-007: the lean call spells its signed request once'
	prog := dk_c3.replace(gw, 'kind=db auth=none backend=sqlite')
	off := os.join_path(dir, 'connector-off.cx')
	os.write_file(off, src.replace(dk_kept_on, dk_kept_off).replace(dk_send_on, 'false').replace(dk_lean_on, '[then null]')) or { panic(err) }
	trap := os.join_path(dir, 'connector-trap.cx')
	assert src.count(dk_clo_first) == 1, 'db-call-007: the kept closure spells its first binding once'
	os.write_file(trap, src.replace(dk_lean_signed, '[= \$signed [?element "err" [?attr "code" "cx-err:TRAP-LEAN"] [?attr "message" "the lean call ran"]]]').replace(dk_clo_first,
		'[?let [= \$nk [?element "err" [?attr "code" "cx-err:TRAP-LEAN"] [?attr "message" "the lean call ran"]]]')) or { panic(err) }
	a := dk_c3_run_prog('auth-on', dk_src(), prog)
	assert dk_c3_answers(a) == ['OK 2', 'OK 2', 'ERR cx-err:CXER6307', 'OK 2', 'OK 2', 'OK 2', 'OK 2', 'OK 2', 'OK 3'], 'db-call-007: the answers: ${a#[..1500]}'
	assert a == dk_c3_run_prog('auth-off', off, prog), 'db-call-007: auth=none reads as the all-off module, field for field'
	assert a == dk_c3_run_prog('auth-trap', trap, prog), 'db-call-007: auth=none never runs the lean call'
	assert dk_c3_run('trap', trap).contains('TRAP-LEAN'), 'db-call-007: with no auth= the trap module runs the lean call (red)'
}

// dk101_run — runs a cx program with a deadline; false when it was killed at the deadline (the
// red of connector-101-capture-001 is a decode that never ends, not an answer).
fn dk101_run(args []string, limit_ms i64) (bool, string) {
	mut p := os.new_process(dk_cx())
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	sw := time.new_stopwatch()
	for p.is_alive() {
		if sw.elapsed().milliseconds() > limit_ms {
			p.signal_kill()
			p.wait()
			p.close()
			return false, ''
		}
		time.sleep(50 * time.millisecond)
	}
	out := p.stdout_slurp() + p.stderr_slurp()
	p.wait()
	p.close()
	return true, out
}

// connector-101-capture-001 — the mysql log's rows of a table whose ONLY column is an ENUM or a
// SET: its table map's [column] holds one child, [vals …], and the field read $tm/column answered
// that [vals] in place of the column, so every value was read from an element with no type=,
// meta= or name= (c--my-rows; read over a copy of the module that exports the def). An insert
// (ENUM), a delete (SET) and an update (ENUM) of one row each, and a two-column control. Red on
// e424040: the decode never ends.
fn test_101_capture_001_a_one_column_enum_or_set_table_is_decoded() {
	if !os.exists(dk_cx()) {
		eprintln('skip: no cx binary at ${dk_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-dk101-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(dk_src()) or { panic('db-101: cannot read ${dk_src()}: ${err}') }
	def := '[?def c--my-rows scope=private'
	assert src.count(def) == 1, 'db-101: the module spells `${def}` once'
	lib := os.join_path(dir, 'connector-open.cx')
	os.write_file(lib, src.replace(def, '[?def c--my-rows scope=public')) or { panic(err) }
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, r"[?lib '@LIB@' as=c]
[?let [= $e [table-map table=t [column type=254 meta=63233 name=e [vals [v a] [v b]]]]]
      [= $s [table-map table=t [column type=254 meta=63489 name=e [vals [v a] [v b]]]]]
      [= $two [table-map table=t [column type=254 meta=63233 name=e [vals [v a] [v b]]] [column type=1 meta=0 name=n]]]
      [= $one [?fn ($hex $type $tm) [?match [$c:c--my-rows [$bytes:from-hex $hex] $type $tm] [case [err @message=$m] [err $m]] [case $v $v]]]]
  [probe [$one '010000000000000002000101000200000000' 30 $e]
         [$one '010000000000000002000101000300000000' 32 $s]
         [$one '010000000000000002000101010001000200000000' 31 $e]
         [$one '01000000000000000200020300010500000000' 30 $two]]]
".replace('@LIB@', lib)) or { panic(err) }
	done, out := dk101_run(['--allow-read', prog], 60000)
	assert done, 'db-101-capture: the decode of a one-column ENUM table did not end in 60 s'
	assert out.trim_space() == "[probe [rows op=insert table=t [row [col name=e b]]] [rows op=delete table=t [row [col name=e 'a,b']]] [rows op=update table=t [row [before [col name=e a]] [after [col name=e b]]]] [rows op=insert table=t [row [col name=e a] [col name=n '5']]]]", 'db-101-capture: ${out}'
}
