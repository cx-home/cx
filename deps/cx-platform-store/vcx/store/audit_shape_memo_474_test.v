@[has_globals]
module store

// audit_shape_memo_474_test.v — https://github.com/cx-home/cx-core-code/issues/474 (RULING
// dispatcher 09:41 ET 12-19: a cheaper shape pass, audit-137 conformance kept). emit's one
// pass (audit_fast_shape_name with the registry's padded rows) tests a record's six core
// values — the decision among the closed five, the actor's prefix, no CR / LF / NUL, the
// lengths — and the detail's registry word on every emit, though an emitting module sends
// the same six values and the same detail on every record and only `at` and the detail's
// own content move. A record whose six values, detail name and registry are those of the
// last record the pass accepted skips those tests; `at`, the detail's walk and its size are
// read on every record.
// (1) 10,000 records of the connector's row with 10,000 different `at`s: the core and
//     registry tests run once (red: 10,000);
// (2) with the memo warm, each of audit-137's eight faults is still refused ("" sends the
//     record to a--check), and so is every record that differs from the memo in one tested
//     value, or reads another registry; a sound record after them is accepted.
// (3) records that each differ from the memo (the store budget row's emit-n: a subject per
//     record, the actor alternating) publish no memo — a heap AuditShapeMemo a record was
//     +152,000 B over 1,000 emits on audit.cx:emit's budget row (red: 10,000 publishes);
//     a new steady row takes the memo on its second record and hits after it.
import cx

fn asm_rec(at string, mod string, decision string, actor string, detail string) cx.Node {
	src := "[audit module='${mod}' action=:outbound actor='${actor}' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:${decision} at='${at}' [detail [${detail} gateway='order-events' verb='order-events/publish-order' attempts=1]]]"
	return (cx.parse(src) or { panic('parse ${src}') }).elements[0]
}

fn asm_ok(at string) cx.Node {
	return asm_rec(at, 'connector', 'announced', 'principal:bus-operator', 'outbound')
}

fn asm_at(i int) string {
	return '2026-12-19T${(i / 3600) % 24:02}:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000000:06}Z'
}

fn asm_src(src string) cx.Node {
	return (cx.parse(src) or { panic('parse ${src}') }).elements[0]
}

fn asm_reg() cx.Node {
	return cx.mk_map([cx.mk_entry('mail', cx.mk_string(' message ')),
		cx.mk_entry('connector', cx.mk_string(' outbound inbound '))])
}

fn asm_name(rec cx.Node, reg cx.Node) string {
	return audit_fast_shape_name(rec, reg, true)
}

fn test_one_core_pass_for_a_module_s_row() {
	reg := asm_reg()
	g_audit_shape_probe = true
	defer {
		g_audit_shape_probe = false
	}
	g_audit_shape_core_tests = 0
	for i in 0 .. 10000 {
		assert asm_name(asm_ok(asm_at(i)), reg) == 'outbound', asm_at(i)
	}
	n := g_audit_shape_core_tests
	assert n <= 1, 'the core and registry tests ran ${n} times for 10,000 records of one row'
}

fn test_a_warm_memo_refuses_every_fault() {
	reg := asm_reg()
	other := cx.mk_map([cx.mk_entry('connector', cx.mk_string(' inbound '))])
	good := '2026-12-19T09:41:00.000001Z'
	// warm
	assert asm_name(asm_ok(good), reg) == 'outbound'
	assert asm_name(asm_ok(good), reg) == 'outbound'
	mut deep := '[outbound'
	for _ in 0 .. 16 {
		deep += ' [d'
	}
	deep += ']'.repeat(17)
	big := "[outbound s='${'x'.repeat(70000)}']"
	faults := {
		// audit-137's eight
		'a core member missing':        "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced [detail [outbound attempts=1]]]"
		'an attribute outside the core': "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subjekt='cx.orders.*' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		'an at without an offset':      "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='2026-12-19T09:41:00' [detail [outbound attempts=1]]]"
		'a malformed at':               "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='2026-02-30T09:41:00Z' [detail [outbound attempts=1]]]"
		'an unregistered module':       "[audit module='connectr' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		'a detail deeper than 16':      "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail ${deep}]]"
		'a detail over 65,536 bytes':   "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail ${big}]]"
		'an element that is not audit': "[audut module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		// one tested value off the memo
		'a decision outside the five':  "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announce at='${good}' [detail [outbound attempts=1]]]"
		'an actor with no kind':        "[audit module='connector' action=:outbound actor='bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		'a LF in the subject':          "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*\\n' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		'an authority over 1024':       "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='${'a'.repeat(1100)}' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound attempts=1]]]"
		'a detail off the row':         "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbund attempts=1]]]"
		'a nonce in the detail':        "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound nonce='n']]]"
		'an audit below the record':    "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound [audit]]]]"
		'two items below detail':       "[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='${good}' [detail [outbound] [outbound]]]"
	}
	for why, src in faults {
		assert asm_name(asm_src(src), reg) == '', 'accepted with the memo warm: ${why}'
		// the memo stays the sound row's: the next sound record is still accepted
		assert asm_name(asm_ok(good), reg) == 'outbound', 'refused a sound record after: ${why}'
	}
	// the same record against another registry (no `outbound` in its row), and with no row
	assert asm_name(asm_ok(good), other) == ''
	assert asm_name(asm_ok(good), cx.mk_map([]cx.MapEntry{})) == ''
	assert asm_name(asm_ok(good), reg) == 'outbound'
	// a reference or a typed value where the memo holds a plain string
	assert asm_name(asm_src("[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject=3 decision=:announced at='${good}' [detail [outbound attempts=1]]]"),
		reg) == ''
	// one argument (no registry): the core tests alone, still refused off the memo
	assert audit_fast_shape_name(asm_rec(good, 'connector', 'permits', 'principal:bus-operator',
		'outbound'), cx.mk_null(), false) == ''
	assert audit_fast_shape_name(asm_ok(good), cx.mk_null(), false) == 'outbound'
}

fn test_records_off_the_memo_publish_no_memo() {
	reg := asm_reg()
	g_audit_shape_probe = true
	defer {
		g_audit_shape_probe = false
	}
	// the memo: the connector's row
	assert asm_name(asm_ok(asm_at(0)), reg) == 'outbound'
	g_audit_shape_memo_publishes = 0
	// the budget row's shape: a subject a record, the actor alternating
	for i in 0 .. 10000 {
		actor := if i % 2 == 0 { 'principal:dana' } else { 'principal:sam' }
		src := "[audit module='connector' action=:login actor='${actor}' authority='d-1' subject='/sso/p13/session/${i}' decision=:permit at='${asm_at(i)}' [detail [outbound attempts=1]]]"
		assert asm_name(asm_src(src), reg) == 'outbound', src
	}
	p := g_audit_shape_memo_publishes
	assert p == 0, '${p} memos published for 10,000 records that each differ from the memo'
	// a new steady row: the memo on its second record, the core tests at most twice
	g_audit_shape_core_tests = 0
	for i in 0 .. 10000 {
		assert asm_name(asm_rec(asm_at(i), 'connector', 'permit', 'service:mta-1', 'outbound'), reg) == 'outbound'
	}
	q := g_audit_shape_memo_publishes
	n := g_audit_shape_core_tests
	assert q == 1, '${q} memos published for a new steady row'
	assert n <= 2, 'the core tests ran ${n} times for a new steady row'
}
