module main

import os
import testenv

// record_build_count_471_test.v — https://github.com/cx-home/cx-core-code/issues/471:
// one audit record of three [?element]s and ten [?attr]s, every name and nine of the
// values constants, cost 32,000 instructions a turn after its names were no longer
// copied (51,300 on the issue's head): each name and each constant value was a node the
// walker evaluated, checked and converted on every build. The tree makes it from its
// plan (pel_plan_comp): one block copied, the evaluated values put in their places.
//
// Instructions are the process's, 200,000 turns less 50,000, interpreted, on the
// optimized build (the collector's marking of the kept records in them). Two readings
// against one bar: the record with a fixed 'at', and the record as written (its 'at' the
// formatted clock, which makes the loop an impure tree) less the clock expression alone.

const rec_bar = 16000.0

const rec_head = "[?element 'audit' [?attr 'module' 'connector'] [?attr 'action' :outbound] [?attr 'actor' 'principal:bus-operator'] [?attr 'authority' 'binding:order-events/tenant-17'] [?attr 'subject' 'cx.orders.*'] [?attr 'decision' :announced] [?attr 'at' "

const rec_tail = "] [?element 'detail' [?element 'outbound' [?attr 'gateway' 'order-events'] [?attr 'verb' 'order-events/publish-order'] [?attr 'attempts' 1]]]]"

// rec_run runs SRC on CX under ENV: its output (stdout, stderr after it), exit code first
fn rec_run(cx string, src string, env string) string {
	dir := os.join_path(os.vtmp_dir(), 'rec471-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, src) or { panic(err) }
	cmd := 'env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir, 'cache'))} ${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 2>&1'
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	return 'rc=${r.exit_code}\n${r.output.trim_space()}'
}

fn rec_instr(cx string, body string, n int) i64 {
	src := "[?lib 'cx-stdlib/time' as=time]\n[?let [= \$ps [?to-sequence [?for [in \$k [\$range 1 ${n}]] [yield ${body}]]]] [\$count \$ps]]\n"
	timer := if os.user_os() == 'macos' { '/usr/bin/time -l' } else { '' }
	out := rec_run(cx, src, 'CX_NATIVE=0 ${timer}')
	assert out.contains('${n}'), out
	for l in out.split_into_lines() {
		if l.contains('instructions retired') {
			return l.trim_space().all_before(' ').i64()
		}
	}
	return -1
}

fn test_471_a_ten_attribute_record_is_made_from_its_plan() {
	cx := os.join_path(@VMODROOT, 'target', 'cx')
	if !os.is_file(cx) || !os.execute('${os.quoted_path(cx)} version').output.contains('build    optimized') {
		println('record_build_471: no optimized vcx/target/cx here, no instruction bar')
		return
	}
	clock := '[\$time:format-rfc3339 [\$time:now]]'
	fixed := rec_per(cx, rec_head + "'2026-12-17T07:50:00.123456Z'" + rec_tail) or {
		println('record_build_471: no instruction count on this system')
		return
	}
	written := rec_per(cx, rec_head + clock + rec_tail) or { return }
	alone := rec_per(cx, clock) or { return }
	println('record_build_471: a record ${fixed:.0f} instructions, as written ${written:.0f} less its clock ${alone:.0f} (bar ${rec_bar:.0f})')
	assert fixed <= rec_bar, 'a ten-attribute record costs ${fixed:.0f} instructions to build; the bar is ${rec_bar:.0f}'
	assert written - alone <= rec_bar, 'the record as written costs ${written - alone:.0f} instructions past its clock; the bar is ${rec_bar:.0f}'
}

// rec_per: instructions a turn of BODY, none where the system counts none
fn rec_per(cx string, body string) ?f64 {
	big := rec_instr(cx, body, 200000)
	small := rec_instr(cx, body, 50000)
	if big < 0 || small < 0 {
		return none
	}
	return f64(big - small) / 150000.0
}

// every shape answers what the walker answers (CX_PEL_COMP=0: eval_computed_name_element,
// as before): the plan at each arm — one block, a level at a time, the walker over the plan
fn test_471_a_planned_record_answers_the_walkers_value() {
	mut shapes := []string{}
	for b in [
		rec_head + "[\$string \$i]" + rec_tail,
		// no attribute, no item, both
		"[?element 'e']",
		"[?element :e [?attr :k \$i]]",
		"[?element 'e' \$i]",
		"[?element 'e' hello world.]",
		"[?element 'e' 'a' \$i 'b' 2 :c]",
		"[?element 'e' 1 2 3 4 5 6 \$i]",
		// a value of each kind: a number, a float, a truth, an atom, a date's text, a string
		"[?element 'e' [?attr 'a' \$i] [?attr 'b' [* \$i 1.5]] [?attr 'c' [= \$i 3]] [?attr 'd' [?if [= \$i 2] [then :x] [else 'y']]] [?attr 'f' 2026-12-17] [?attr 'g' 1.5] [?attr 'h' true] [?attr 'i' ''] [?attr 'j' null]]",
		// attributes and items mixed, the values read in written order
		"[?element 'e' [x \$i] [?attr 'a' \$i] 'm' [?attr 'b' [+ \$i 1]] [?element 'in' [?attr 'c' [+ \$i 2]] \$i]]",
		// nested both ways round
		"[row [id \$i] [?element 'k' [?attr 'n' \$i]]]",
		"[row [?element 'k' [?attr 'n' 1]]]",
		"[?element 'e' [row [id \$i] [at 'x']]]",
		// more values than one block takes
		"[?element 'e' \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i]",
		"[?element 'e' \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i]",
		// an item absent, an element, a map, an array
		"[?element 'e' [?attr 'a' \$i] [?if [> \$i 2] [then \$i] [else ()]] [?if [> \$i 3] [then [z \$i]] [else \$i]]]",
		"[?element 'e' {k: \$i} [1, \$i]]",
		// refusals and propagations: an absent, a list and an element value, an err value
		// and child, a computed sequence child, an err in an adopted map
		"[?element 'e' [?attr 'a' [?if [> \$i 2] [then \$i] [else ()]]]]",
		"[?element 'e' [?attr 'a' [1, \$i]]]",
		"[?element 'e' [?attr 'a' [?if [> \$i 4] [then [z 1]] [else \$i]]]]",
		"[?element 'e' [?attr 'a' [/ 1 [- \$i 2]]]]",
		"[?element 'e' [?attr 'a' 1] [/ 1 [- \$i 2]]]",
		"[?element 'e' [\$range 1 \$i]]",
		"[?element 'e' {k: [/ 1 [- \$i 2]]}]",
		// names the plan does not take: computed, coerced, refused, absent, twice
		"[?element [\$concat 'e' [\$string \$i]] [?attr 'a' \$i]]",
		"[?element ' e ' [?attr ' a ' \$i]]",
		"[?element 'e' [?attr 'a' \$i] [?attr 'a' 2]]",
		"[?element 'e' [?attr () \$i] [?attr 'b' 2]]",
		"[?element 'e' [?attr '1a' \$i]]",
		"[?element 'err' [?attr 'code' 'x'] \$i]",
		"[?element 'e' [?attr 'a' 1] [?splice (\$i, 2)]]",
	] {
		shapes << "[?to-sequence [?for [in \$i [\$range 1 5]] [yield ${b}]]]"
		shapes << "[?def f (\$i) ${b}] [?to-sequence [?for [in \$i [\$range 1 5]] [yield [\$f \$i]]]]"
	}
	// the same on an impure def's tree (exec_elem's arm): an effect before and in it
	for b in [
		"[?element 'e' [?attr 'a' [\$tick \$i]] [?attr 'b' 'c'] [?element 'in' [?attr 'n' [\$tick [+ \$i 1]]] 'x' [\$tick \$i]]]",
		"[?element 'e' [?attr 'a' [\$tick \$i]] [x \$i] [y 1] hello world.]",
		"[?element 'e' [?attr 'a' [?if [> [\$tick \$i] 2] [then \$i] [else ()]]]]",
		"[?element 'e' [?attr 'a' [\$tick \$i]] [/ 1 [- \$i 2]]]",
		"[?element 'e' [\$tick \$i] [?if [> \$i 2] [then [z \$i]] [else ()]]]",
	] {
		pre := "[?lib 'cx-stdlib/env' as=env] [?def tick impure (\$i) [?let [= \$w [\$env:write-line [?str \"t{\$i}\"]]] \$i]] "
		shapes << pre + "[?def f impure (\$i) ${b}] [?to-sequence [?for [in \$i [\$range 1 5]] [yield [\$f \$i]]]]"
		shapes << pre + "[?to-sequence [?for [in \$i [\$range 1 5]] [yield ${b}]]]"
	}
	// a yield that reads the clock runs compiled per item (compiled_yield_of): the
	// same answers where the values beside the read are scalars, an element, absent,
	// refused or an err, and past what one block takes
	for b in [
		"[?element 'e' [?attr 'a' [> [\$time:monotonic-now] 0]] [?attr 'b' \$i]]",
		"[?element 'e' [?attr 'a' [> [\$time:monotonic-now] 0]] [?if [> \$i 2] [then [z \$i]] [else ()]]]",
		"[?element 'e' [?attr 'a' [> [\$time:monotonic-now] 0]] [?attr 'b' [?if [> \$i 2] [then \$i] [else ()]]]]",
		"[?element 'e' [?attr 'a' [> [\$time:monotonic-now] 0]] [/ 1 [- \$i 2]]]",
		"[?element 'e' [> [\$time:monotonic-now] 0] \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i \$i]",
		"[> [\$time:monotonic-now] \$i]",
		"[\$string [> [\$time:monotonic-now] \$i]]",
	] {
		pre := "[?lib 'cx-stdlib/time' as=time] "
		shapes << pre + "[?to-sequence [?for [in \$i [\$range 1 5]] [yield ${b}]]]"
		shapes << pre + "[?def f impure (\$i) ${b}] [?to-sequence [?for [in \$i [\$range 1 5]] [yield [\$f \$i]]]]"
	}
	// each record is an element of its own: one changed leaves the others
	shapes << "[?let [= \$s [?to-sequence [?for [in \$i [\$range 1 3]] [yield [?element 'e' [?attr 'a' 1] [k 1]]]]]] [= \$m [?modify [\$nth \$s 2] [set @a 9]]] (\$s, \$m)]"
	cx := testenv.cx_bin()
	mut bad := []string{}
	for s in shapes {
		want := rec_run(cx, s, 'CX_NATIVE=0 CX_PEL_COMP=0')
		for env in ['CX_NATIVE=0', 'CX_NATIVE=0 CX_PEL_FLAT=0', 'CX_NATIVE=0 CX_PEL_KIDS=0',
			'CX_NATIVE=sync'] {
			got := rec_run(cx, s, env)
			if got != want {
				bad << '${env}\n  ${s}\n  want ${want}\n  got  ${got}'
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
	println('record_build_471: ${shapes.len} shapes answer alike')
}
