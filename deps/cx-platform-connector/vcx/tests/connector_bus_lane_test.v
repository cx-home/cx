module main

import os
import testenv
import time

// connector_bus_lane_test.v — R7 for the kind=bus PUBLISH attempt lane
// (cx-platform-connector#55, #58 P3 cut 9; DESIGN design-conn58a 08:54 rule
// R7, HEARTBEAT design-connector45k 11:18): `c--attempt` hands a bus [call]
// op=publish with no [credential-header] to `c--attempt-bus-publish`, and
// everything that lane declines to `c--attempt-any`. The pin runs ONE program
// over the module twice — as it is, and with that one dispatch line sending
// the publish to `c--attempt-any` (today's path whole) — and asserts both
// read the same answers and the same audit records (at= masked):
//   four publishes on the declared subject, one on a subject beneath it, one
//   outside it (CXER6327, refused before any attempt), a walk-each over the
//   same gateway whose callback publishes on every message it is handed (a
//   held walk; it ends at max-pages=50, CXER6302), and a publish on a handle
//   whose host handed no [fabric]. The records are compared as a sorted list (the
//   audit query answers records of one instant in no fixed order).
//
// connector-58-lane-002 — R5's proof of absence on a kept plan (cut 10):
// c--plan-slots-fault answers () for an act whose every slot is a payload
// word or a name found plain when one $string of the act carries none of the
// needles; any hit runs the per-slot walk. Nine values ('plain', an address,
// a handle, an address on the embedded fabric's own URL, CR, LF, NUL, ':/'
// and a false 'xhandle:' hit) in five act shapes (the slot alone, after and
// before a clean slot, nested under a subject, under a header-like name) read
// the same code and message through the module as it is and with the proof
// switched off (the per-slot walk alone); a mutant proof that forgets LF
// reads red.
//
// connector-58-lane-003 — the kept [call] template (cut 11): the module is
// rewritten so the kept plan builds its [call] BOTH ways (c--bus-plan-build-kept
// and the builder c--bus-plan-build) and refuses CXER9999 when their
// serializations differ; lane-001's and lane-002's programs run on it and no
// call refuses, and their answers are the module's own.
//
// connector-58-lane-004 — a kept publish record holds no instant (cut 13,
// design-connector45l condition (a)): after three publishes the [audit] row the
// handle keeps (read by a public probe appended to a copy of the module) has
// module= .. decision= and no at=, and every emitted record carries its own at=.
//
// connector-58-lane-005 — c--send's bus kit (cut 14): the module with the
// kit's condition switched off (every bus call through the generic send:
// c--send-retry -> c--send-retry-exponential, jitter=equal) reads lane-001's
// and lane-002's programs exactly as the module does.
//
// connector-88-lane-001 — the kept publish lane (cx-platform-connector#88,
// DESIGN-88 P5 kit-forms): c--run-bound sends a publish on a kept, confined
// position through c--bus-lane, which builds no [call] and reads the plan, K
// and the kept record row. The module as it is and with that lane switched off
// (every publish through c--run-bound-full) read lane-001's program — receipts,
// a subject beneath the declared one, a refusal outside it, publishes inside a
// held walk, a host with no [fabric] — and lane-002's slot refusals the same:
// answers and records (at= masked, sorted). lane-001 and lane-005 read their
// own paths with this lane switched off in both arms.
//
// connector-58-lane-001. The module read is CX_CONNECTOR_LIB when set, else
// this repository's stdlib/connector.cx.

fn bl_cx() string {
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

fn bl_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const bl_lane = '[then [\$c--attempt-bus-publish \$conn \$kept \$gateway \$request \$now \$opts]]'
const bl_any = '[then [\$c--attempt-any \$conn \$kept \$gateway \$request \$now \$opts]]'

const bl88_on = '[case [kept @kind=bus] true] [else false]]'
const bl88_off = '[case [kept @kind=bus] false] [else false]]'

const bl_proof = '[?if [and [= [\$count \$odd] 0]'
const bl_walk = '[?if [and false'

const bl_slots = r"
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
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats]]]]
      [= $j [$journal:open 'mem://r5/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://r5/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $vals ('plain', 'http://evil.example/x', 'handle:orders/x', 'mem://r5/bus/y', [$concat 'a' @Q@\r@Q@ 'b'], [$concat 'a' @Q@\n@Q@ 'b'], [$concat 'a' @Q@\u0000@Q@ 'b'], 'a:/b', 'xhandle:y')]
      [= $one [?fn ($a) [?match [$connector:run $c 'order-events/publish-order' $a]
                          [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']]
                          [case [outcome @seq=$s] 'OK']
                          [else 'OTHER']]]]
      [= $out [?to-sequence [?for [in $v $vals]
                [yield [$str-join ([$one [do 'order-events/publish-order' [order $v]]],
                                   [$one [do 'order-events/publish-order' [note 'fine'] [order $v]]],
                                   [$one [do 'order-events/publish-order' [order $v] [note 'fine']]],
                                   [$one [do 'order-events/publish-order' [subject 'cx.orders.eu'] [order [?element 'line' $v]]]],
                                   [$one [do 'order-events/publish-order' [authorization $v]]]) ' | ']]]]]
  [?to-sequence [?for [in $l $out] [yield [$env:write-line $l]]]]]
"

const bl_prog = r"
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
                       [summary 'Drain the order events.']
                       [intent [do :drain-orders]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=2]]]]]
      [= $j [$journal:open 'mem://lane58/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane58/bus' stream=orders]]]]
      [= $bare [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane58/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $pub [?fn ($cc $i) [?match [$connector:run $cc 'order-events/publish-order' $i] [case [err @code=$ec @message=$em] [?element 'refused' [?attr 'code' [$string $ec]] [?attr 'message' [$string $em]]]] [case $v $v]]]]
      [= $a1 [?to-sequence [?for [in $k [$range 1 4]] [yield [$pub $c [do 'order-events/publish-order' [order [$string $k]]]]]]]]
      [= $a2 [$pub $c [do 'order-events/publish-order' [subject 'cx.orders.eu'] [order 'eu-1']]]]
      [= $a3 [$pub $c [do 'order-events/publish-order' [subject 'other.x'] [order 'x-1']]]]
      [= $a4 [?match [$connector:walk-each $c 'order-events/drain-orders' [do 'order-events/drain-orders']
               [?fn ($m) [$pub $c [do 'order-events/publish-order' [order 'in-walk']]]]] [case [err @code=$ec @message=$em] [?element 'refused' [?attr 'code' [$string $ec]] [?attr 'message' [$string $em]]]] [case $v $v]]]
      [= $cb [$connector:open $bare 'order-events']]
      [= $a5 [$pub $cb [do 'order-events/publish-order' [order 'bare-1']]]]
      [= $q [?to-sequence [$audit:query {module: 'connector'}]/audit]]
  [?do [?to-sequence [?for [in $x $a1] [yield [$env:write-line [?str 'A1 {[$cx:serialize $x]}']]]]]
       [$env:write-line [?str 'A2 {[$cx:serialize $a2]}']]
       [$env:write-line [?str 'A3 {[$cx:serialize $a3]}']]
       [$env:write-line [?str 'A4 {[$cx:serialize $a4]}']]
       [$env:write-line [?str 'A5 {[$cx:serialize $a5]}']]
       [$env:write-line [?str 'RECORDS {[$count $q]}']]
       [?to-sequence [?for [in $r $q] [yield [$env:write-line [$cx:serialize $r]]]]]]]
"

// bl_run — the program over one module; its output with every at= masked.
fn bl_run(dir string, tag string, lib string) string {
	return bl_run_prog(dir, tag, lib, bl_prog)
}

fn bl_run_prog(dir string, tag string, lib string, program string) string {
	prog := os.join_path(dir, '${tag}.cx')
	os.write_file(prog, program.replace('@LIB@', lib)) or { panic(err) }
	r :=
		os.execute('CX_NATIVE=0 ${bl_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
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
	return out.join('\n')
}

fn bl_slot_run(dir string, tag string, lib string) string {
	prog := os.join_path(dir, '${tag}.cx')
	os.write_file(prog, bl_slots.replace('@LIB@', lib).replace('@Q@', '"')) or { panic(err) }
	return os.execute('CX_NATIVE=0 ${bl_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1').output
}

fn test_58_lane_002_the_proof_of_absence_answers_what_the_per_slot_walk_answers() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl2-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl_proof) == 1, 'bus-lane: c--plan-slots-fault carries its proof of absence exactly once'
	for tag, text in {
		'proof': src
		'walk':  src.replace(bl_proof, bl_walk)
	} {
		os.write_file(os.join_path(dir, 'connector-${tag}.cx'), text) or { panic(err) }
	}
	a := bl_slot_run(dir, 'proof', os.join_path(dir, 'connector-proof.cx'))
	b := bl_slot_run(dir, 'walk', os.join_path(dir, 'connector-walk.cx'))
	assert a.split_into_lines().len >= 9, 'bus-lane: nine values were read: ${a}'
	assert a.starts_with('OK | OK | OK | OK | ERR cx-err:CXER6311'), 'bus-lane: a clean act publishes: ${a#[..300]}'
	for code in ['CXER6319', 'CXER6310', 'CXER6311'] {
		assert a.contains(code), 'bus-lane: some needle refuses ${code}'
	}
	assert a == b, 'bus-lane: the proof of absence and the per-slot walk answer the same code and message for every value and shape'
	// the mutant: a proof that forgets LF lets an LF through unrefused
	mutant := src.replace('[\$str-contains \$t "\\n"]', 'false')
	assert mutant != src, 'bus-lane: the LF needle is spelt as the mutant expects'
	os.write_file(os.join_path(dir, 'connector-mutant.cx'), mutant) or { panic(err) }
	m := bl_slot_run(dir, 'mutant', os.join_path(dir, 'connector-mutant.cx'))
	assert m != b, 'bus-lane: a proof without the LF needle reads differently from the walk'
}

const bl_kept_call = '[= \$call [\$c--bus-plan-build-kept \$pkt \$pf \$intent]]'
const bl_both_calls = '[= \$call0 [\$c--bus-plan-build-kept \$pkt \$pf \$intent]] [= \$call [?if [= [\$cx:serialize \$call0] [\$cx:serialize [\$c--bus-plan-build \$pf \$intent]]] [then \$call0] [else [?element "err" [?attr "code" "cx-err:CXER9999"] [?attr "message" [\$concat "the kept call differs: " [\$cx:serialize \$call0]]]]]]]'

fn test_58_lane_003_the_kept_call_template_builds_the_builders_call() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl3-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl_kept_call) == 1, 'bus-lane: the kept plan builds its call through c--bus-plan-build-kept exactly once'
	both := os.join_path(dir, 'connector-both.cx')
	os.write_file(both, src.replace(bl_kept_call, bl_both_calls)) or { panic(err) }
	own := os.join_path(dir, 'connector-own.cx')
	os.write_file(own, src) or { panic(err) }
	a := bl_run(dir, 'both', both)
	b := bl_run(dir, 'own', own)
	assert !a.contains('CXER9999'), 'bus-lane: a kept call differs from the builder: ${a#[..800]}'
	assert bl_sorted(a) == bl_sorted(b), 'bus-lane: checking both builds changes no answer and no record'
	s2 := bl_slot_run(dir, 'both-slots', both)
	assert !s2.contains('CXER9999'), 'bus-lane: a kept call differs from the builder: ${s2#[..800]}'
	assert s2 == bl_slot_run(dir, 'own-slots', own), 'bus-lane: checking both builds changes no slot answer'
}

const bl_probe = '\n[?def probe-kept-row scope=public impure [returns any] (\$conn \$verb::string \$pos::string \$stream::string)\n  [\$session-token-get [\$string \$conn@id] [\$concat \$verb [\$concat "\\u001erec\\u001e" [\$concat \$pos [\$concat "\\u001e" [\$concat \$stream "\\u001eannounced\\u001e0\\u001erow\\u001e1\\u001e1"]]]]]]]\n'

const bl_at_prog = r"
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
                       [summary 'Drain the order events.']
                       [intent [do :drain-orders]]]]
              [source [gateway name=order-events kind=bus auth=none rung=complete-ordered
                        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
                        [paginate style=sequence max-pages=50 size=2]]]]]
      [= $j [$journal:open 'mem://lane58/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane58/bus' stream=orders]]]]
      [= $bare [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane58/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $pub [?fn ($cc $i) [?match [$connector:run $cc 'order-events/publish-order' $i] [case [err @code=$ec @message=$em] [?element 'refused' [?attr 'code' [$string $ec]] [?attr 'message' [$string $em]]]] [case $v $v]]]]
      [= $a1 [?to-sequence [?for [in $k [$range 1 3]] [yield [$pub $c [do 'order-events/publish-order' [order [$string $k]]]]]]]]
      [= $row [$connector:probe-kept-row $c 'publish-order' 'cx.orders.*' 'orders']]
      [= $q [?to-sequence [$audit:query {module: 'connector'}]/audit]]
  [?do [$env:write-line [?str 'ROW {[$name $row]} AT {[$count [?to-sequence $row/@at]]} ATTRS {[$str-join [?to-sequence [?for [in $a [$attrs $row]] [yield [$string $a@name]]]] ' ']}']]
       [$env:write-line [?str 'RECORDS {[$count $q]} WITH-AT {[$count [?to-sequence [?for [in $r $q] [where [$exists $r@at]] [yield $r]]]]}']]]]
"

fn test_58_lane_004_a_kept_publish_record_holds_no_instant() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl4-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	lib := os.join_path(dir, 'connector-probe.cx')
	os.write_file(lib, src + bl_probe) or { panic(err) }
	prog := os.join_path(dir, 'at.cx')
	os.write_file(prog, bl_at_prog.replace('@LIB@', lib)) or { panic(err) }
	r :=
		os.execute('CX_NATIVE=0 ${bl_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	assert r.output.contains('ROW audit AT 0 ATTRS module action actor authority subject decision'), 'bus-lane: the kept [audit] row carries no at=: ${r.output}'
	assert r.output.contains('RECORDS 3 WITH-AT 3'), 'bus-lane: every emitted record carries its own at=: ${r.output}'
}

const bl_bus_kit = '[?if [and [?let [= \$kk [\$string \$kept@kind]] [or [= \$kk "bus"] [= \$kk "db"]]] [and [= [\$string \$kept/policy@backoff] "exponential"] [= [\$string \$kept/policy@jitter] "equal"]]]'

fn test_58_lane_005_the_bus_send_kit_answers_what_the_generic_send_answers() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl5-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl_bus_kit) == 1, 'bus-lane: c--send carries its bus kit condition exactly once'
	kit := os.join_path(dir, 'connector-kit.cx')
	gen := os.join_path(dir, 'connector-generic.cx')
	os.write_file(kit, src.replace(bl88_on, bl88_off)) or { panic(err) }
	os.write_file(gen, src.replace(bl88_on, bl88_off).replace(bl_bus_kit, '[?if false')) or {
		panic(err)
	}
	a := bl_run(dir, 'kit', kit)
	b := bl_run(dir, 'generic', gen)
	assert a.contains('RECORDS 58'), 'bus-lane: every call wrote its one record: ${a#[..400]}'
	assert bl_sorted(a) == bl_sorted(b), 'bus-lane: the bus kit and the generic send read the same answers and records'
	assert bl_slot_run(dir, 'kit-slots', kit) == bl_slot_run(dir, 'generic-slots', gen), 'bus-lane: the bus kit and the generic send answer the same slot refusals'
}

// bl_sorted — the answers as printed, then the records as a sorted list: the
// audit query answers records of one instant in no fixed order.
fn bl_sorted(out string) string {
	i := out.index('RECORDS ') or { return out }
	mut recs := out[i..].split('\n\n')
	recs.sort()
	return out[..i] + recs.join('\n\n')
}

fn test_58_lane_001_a_publish_reads_the_same_through_the_bus_lane_and_through_attempt_any() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl_lane) == 1, 'bus-lane: c--attempt dispatches a bus publish to c--attempt-bus-publish exactly once'
	lane := os.join_path(dir, 'connector-lane.cx')
	whole := os.join_path(dir, 'connector-any.cx')
	os.write_file(lane, src.replace(bl88_on, bl88_off)) or { panic(err) }
	os.write_file(whole, src.replace(bl88_on, bl88_off).replace(bl_lane, bl_any)) or { panic(err) }
	a := bl_run(dir, 'lane', lane)
	b := bl_run(dir, 'any', whole)
	assert a.contains('A1 [outcome op=publish stream=orders seq=4 '), 'bus-lane: four publishes answer receipts: ${a#[..600]}'
	assert a.contains('A3 [refused code=cx-err:CXER6327'), 'bus-lane: a subject outside the declared one refuses CXER6327'
	assert a.contains('A4 [refused code=cx-err:CXER6302'), 'bus-lane: the held walk ends at its max-pages'
	assert a.contains('A5 [outcome op=publish'), 'bus-lane: a host with no [fabric] still answers as attempt-any does'
	assert a.contains('RECORDS 58'), 'bus-lane: every call wrote its one record'
	assert bl_sorted(a) == bl_sorted(b), 'bus-lane: the lane and c--attempt-any read the same answers and records'
}

fn test_88_lane_001_a_publish_reads_the_same_through_the_kept_lane_and_the_full_path() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl88-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl88_on) == 1, 'bus-lane: c--run-bound takes the kept publish lane exactly once'
	on := os.join_path(dir, 'connector-on.cx')
	off := os.join_path(dir, 'connector-off.cx')
	os.write_file(on, src) or { panic(err) }
	os.write_file(off, src.replace(bl88_on, bl88_off)) or { panic(err) }
	a := bl_run(dir, 'on', on)
	b := bl_run(dir, 'off', off)
	assert a.contains('A1 [outcome op=publish stream=orders seq=4 '), 'connector-88-lane-001: four publishes answer receipts: ${a#[..600]}'
	assert a.contains('RECORDS 58'), 'connector-88-lane-001: every call wrote its one record: ${a#[..400]}'
	assert bl_sorted(a) == bl_sorted(b), 'connector-88-lane-001: the kept lane and the full path read the same answers and records'
	assert bl_slot_run(dir, 'on-slots', on) == bl_slot_run(dir, 'off-slots', off), 'connector-88-lane-001: the kept lane and the full path answer the same slot refusals'
}

// #55 B1: the kept publish closure when the fabric answers an err. The stream's
// journal closes after four publishes (the fourth runs in the closure), and the
// records go to a journal of their own, so the refusals can be read back. An
// [err] matches `::element` too, and a def handed an err as an argument answers
// it and runs nothing: the first cut of the closure answered a lost publish as
// delivered (seq=0), the second wrote no refusal record.
const bl55_prog = r"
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
                        [paginate style=sequence max-pages=50 size=2]]]]]
      [= $j [$journal:open 'mem://lane55/bus' 'tenant-17']]
      [= $ja [$journal:open 'mem://lane55/audit' 'tenant-17']]
      [= $sink [$audit:bind $ja {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j $fab
                 [connector [binding feature=order-events gateway=order-events fabric='mem://lane55/bus' stream=orders]]]]
      [= $c [$connector:open $host 'order-events']]
      [= $pub [?fn ($i) [?match [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [order $i]]] [case [err @code=$ec @message=$em] [?element 'refused' [?attr 'code' [$string $ec]] [?attr 'message' [$string $em]]]] [case $v $v]]]]
      [= $a1 [?to-sequence [?for [in $k [$range 1 4]] [yield [$pub [$string $k]]]]]]
      [= $w1 [?to-sequence [?for [in $x $a1] [yield [$env:write-line [?str 'A1 {[$cx:serialize $x]}']]]]]]
      [= $cl [$env:write-line [?str 'CLOSED {[$journal:close $j]}']]]
      [= $w2 [$env:write-line [?str 'A2 {[$cx:serialize [$pub 'lost-1']]}']]]
      [= $w3 [$env:write-line [?str 'A3 {[$cx:serialize [$pub 'lost-2']]}']]]
      [= $q [?to-sequence [$audit:query {module: 'connector'}]/audit]]
  [?do [$env:write-line [?str 'RECORDS {[$count $q]}']]
       [?to-sequence [?for [in $r $q] [yield [$env:write-line [$cx:serialize $r]]]]]]]
"

fn test_55_lane_001_a_kept_publish_the_fabric_refuses_is_an_err_and_one_refusal_record() {
	if !os.exists(bl_cx()) {
		eprintln('skip: no cx binary at ${bl_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-bl55-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.read_file(bl_src()) or { panic('bus-lane: cannot read ${bl_src()}: ${err}') }
	assert src.count(bl88_on) == 1, 'bus-lane: c--run-bound takes the kept publish lane exactly once'
	on := os.join_path(dir, 'connector-on.cx')
	off := os.join_path(dir, 'connector-off.cx')
	os.write_file(on, src) or { panic(err) }
	os.write_file(off, src.replace(bl88_on, bl88_off)) or { panic(err) }
	a := bl_run_prog(dir, 'lost-on', on, bl55_prog)
	b := bl_run_prog(dir, 'lost-off', off, bl55_prog)
	assert a.contains('A1 [outcome op=publish stream=orders seq=4 '), 'connector-55-lane-001: four publishes answer receipts: ${a#[..600]}'
	assert a.contains('A2 [refused code='), 'connector-55-lane-001: a publish the fabric refuses is an err, never a receipt: ${a}'
	assert a.contains('A3 [refused code='), 'connector-55-lane-001: and so is the next one: ${a}'
	assert a.contains('RECORDS 6'), 'connector-55-lane-001: every call wrote its one record: ${a}'
	assert a.count('decision=:refused') == 2, 'connector-55-lane-001: each refused publish is recorded :refused: ${a}'
	assert bl_sorted(a) == bl_sorted(b), 'connector-55-lane-001: the closure and the full path read the same answers and records'
}
