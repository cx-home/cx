module main

import os
import testenv

// native_fabric_client_test.v — the fabric client builds natively with no
// walker fallback (cx-private#2048, the fabric half of its bar: a program over
// stdlib/fabric.cx's open, publish, subscribe, request and serve; the store
// half rides family B piece 3). Each program rides an embedded fabric over a
// mem:// journal (capability-free, as the fabric conformance cases do) and is
// graded as native_effects_forms_test grades its own: the interpreter's lines;
// the training run of `cx build --native` answers the same; the built
// executable writes every line once in the walker's order, runs native
// functions with no bail, refusal or evaluator call, and passes the
// fail-on-fallback check (CX_NATIVE_STRICT=list, cx-private#2045).
// Red on core 2850b6a8 (box-2 17:4x ET 11-19, kit of merge 155's head):
//   cx-compiled: refused (f) at cx.ProgramDirective receive
//   cx-native: refused (o, i) at an effect call beside a compiled-tree node
//   cx-native: fell back at main: an impure def ran on the walker

const nfc_grants = '--allow-env --allow-clock'

// publish in a comprehension, a group subscription drained by [?receive]
const nfc_durable_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-platform/journal']
[?lib 'cx-platform/fabric' as=fabric]
[?def pump impure (\$f \$n)
  [\$count [?to-sequence [?for [in \$i [\$range 1 \$n]]
    [yield [\$fabric:publish \$f \"orders\" [do :order.placed] {actor: \"u\" authority: \"g\"}]]]]]]
[?def drain impure (\$f)
  [?let [= \$s [\$fabric:subscribe \$f \"orders\" :order.* {group: \"g1\"}]]
        [= \$got [?receive from=\$s max=100000]]
        [= \$w [\$env:write-line [?str \"got {[\$count \$got]}\"]]]
    [\$count \$got]]]
[?def main impure (\$n)
  [?let [= \$j [\$journal:open \"mem://t\" \"acme\"]]
        [= \$f [\$fabric:open \$j]]
        [= \$p [\$pump \$f \$n]]
        [= \$w [\$env:write-line [?str \"published {\$p}\"]]]
    [\$drain \$f]]]
[\$env:write-line [?str \"total {[\$main 50]}\"]]
"

// the transient plane (emit / read) and request-reply (respond / request)
const nfc_request_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-platform/journal']
[?lib 'cx-platform/fabric' as=fabric]
[?def call impure (\$f \$v)
  [?let [= \$r [\$fabric:respond \$f \"acme/svc/dbl\" [?fn (\$x) [* \$x 2]]]]
    [\$fabric:request \$f \"acme/svc/dbl\" \$v]]]
[?def main impure (\$n)
  [?let [= \$j [\$journal:open \"mem://t\" \"acme\"]]
        [= \$f [\$fabric:open \$j]]
        [= \$e [\$fabric:emit \$f \"acme/coord/map\" \$n]]
        [= \$v [\$fabric:read \$f \"acme/coord/map\"]]
        [= \$w [\$env:write-line [?str \"read {\$v}\"]]]
    [\$call \$f \$n]]]
[\$env:write-line [?str \"total {[\$main 21]}\"]]
"

fn nfc_lines(out string) []string {
	return out.split_into_lines().filter(!it.starts_with('cx-'))
}

// nfc_grade builds PROGRAM natively and grades it against the interpreter;
// WANT_N is the interpreter's line count (the top level's value, null, is
// the last), TOTAL the line before it
fn nfc_grade(tag string, program string, want_n int, total string) {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nfc_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), program) or { panic(err) }
	env := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))}'
	walker := os.execute('${env} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${nfc_grants} p.cx')
	assert walker.exit_code == 0, '${tag} walker: ${walker.output}'
	want := nfc_lines(walker.output)
	assert want.len == want_n, '${tag} walker: ${walker.output}'
	assert want[want.len - 2] == total, '${tag} walker: ${walker.output}'
	emit := os.join_path(dir, 'emit')
	t := os.execute('${env} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} ${nfc_grants} p.cx')
	assert t.exit_code == 0, '${tag} training: ${t.output}'
	assert nfc_lines(t.output) == want, '${tag} training ${t.output} vs walker ${walker.output}'
	out := os.join_path(dir, 'out')
	b := os.execute('${env} ${os.quoted_path(cx)} build --native ${nfc_grants} p.cx -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, '${tag} build: ${b.output}'
	r := os.execute('${env} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	rl := r.output.split_into_lines()
	falls := rl.filter(it.contains('crun bail') || it.contains('through the evaluator')
		|| it.contains('cx-compiled: refused') || it.contains('cx-native: refused')
		|| it.contains('cx-native: bail') || it.contains('cx-native: fell back at'))
	assert falls.len == 0, '${tag}: a def left native code: ${falls}'
	assert r.exit_code == 0, '${tag} built (strict): ${r.output}'
	assert rl.any(it.starts_with('cx-native: ran ')), '${tag}: no native function ran: ${r.output}'
	assert nfc_lines(r.output) == want, '${tag} built ${r.output} vs walker ${walker.output}'
}

fn test_publish_subscribe_and_receive_run_native() {
	// published 50, got 50, then the total
	nfc_grade('durable', nfc_durable_program, 4, 'total 50')
}

fn test_emit_read_respond_and_request_run_native() {
	// read 21, then the doubled answer of the request
	nfc_grade('request', nfc_request_program, 3, 'total 42')
}
