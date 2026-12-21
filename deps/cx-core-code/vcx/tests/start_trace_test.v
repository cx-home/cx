module main

import os
import testenv

// start_trace_test.v — cx-private#2051 (the time bar is the whole program's
// wall, and a built program's wall above its loop is its start-up): under
// CX_START_TRACE=1 a built executable names each phase of its start-up and
// its cost on stderr, one line a phase — `cx-start: <phase> <name> <n> us` —
// the payload read, the program image's decode, each carried module's parse,
// load and scope (its defs, libs and each const), the native tables where a
// native name resolves, and each lazy def's first-call build (force, body,
// compile); off, nothing is printed. A carried module is decoded from its
// heads image (module_image.v), never parsed.

const prog_src = "[?lib 'cx-stdlib/math' as=math]
[?lib './m.cx' as=m]
[\$m:twice [\$math:floor 2.5e0]]
"

const mod_src = '[?def twice scope=public ($x) [* 2 $x]]
'

fn trace_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn trace_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-start-trace-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'p.cx'),

		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/strings' as=str]\n" + prog_src) or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'm.cx'), mod_src) or { panic(err) }
	return dir
}

// phase_lines answers the `cx-start:` lines of a run's stderr, each checked
// for the line's shape: a phase, a name (may be empty) and a cost in µs.
fn phase_lines(out string) []string {
	mut lines := []string{}
	for line in out.split_into_lines() {
		if !line.starts_with('cx-start: ') {
			continue
		}
		assert line.ends_with(' us'), 'a phase line ends in its cost: ${line}'
		parts := line.split(' ')
		assert parts.len >= 4, 'phase, name, cost: ${line}'
		cost := parts[parts.len - 2]
		assert cost.len > 0 && cost.bytes().all(it.is_digit()), 'the cost is a count of µs: ${line}'
		lines << line
	}
	return lines
}

fn has_phase(lines []string, phase string, name string) bool {
	for l in lines {
		if l.starts_with('cx-start: ${phase} ') && l.contains(name) {
			return true
		}
	}
	return false
}

fn test_a_built_executable_names_its_start_up_phases_under_the_knob() {
	if !trace_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := trace_dir('phases')
	defer {
		os.rmdir_all(dir) or {}
	}
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --allow-all p.cx -o p')
	assert b.exit_code == 0, 'the program builds: ${b.output}'
	r :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_START_TRACE=1 ./p')
	assert r.exit_code == 0, 'the executable runs under the knob: ${r.exit_code} ${r.output}'
	assert r.output.contains('4'), 'the answer: ${r.output}'
	lines := phase_lines(r.output)
	assert lines.len >= 8, 'every start-up phase named: ${r.output}'
	assert has_phase(lines, 'payload read', ''), 'the payload read: ${r.output}'
	assert has_phase(lines, 'program-image decode', ''), 'the program image decoded: ${r.output}'
	for m in ['cx-stdlib/math', 'cx-stdlib/strings', 'cx-stdlib/io', 'm.cx'] {
		// a carried module's heads travel already parsed (module_image.v):
		// the executable decodes them, and parses no module text
		assert has_phase(lines, 'module decode', m), 'module ${m} decoded: ${r.output}'
		assert !has_phase(lines, 'module parse', m), 'module ${m} not parsed: ${r.output}'
		assert has_phase(lines, 'module load', m), 'module ${m} loaded: ${r.output}'
		assert has_phase(lines, 'module scope', m), 'module ${m} scoped: ${r.output}'
	}
	assert has_phase(lines, 'def force', ':twice'), 'the first call of twice builds it: ${r.output}'
	assert has_phase(lines, 'scope defs', 'cx-stdlib/math'), 'the scope sections: ${r.output}'
	// off: silent
	q := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ./p')
	assert q.exit_code == 0, 'the executable runs: ${q.output}'
	assert !q.output.contains('cx-start:'), 'no phase line without the knob: ${q.output}'
}
