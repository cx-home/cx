module main

import os
import testenv

// native_map_get_absent_test.v — cx-private#2047 (j1q3): [$map:get M K] over
// an opaque map (a parsed JSON object) with no member K. The walker's map-get
// (the special-head call, eval_map_builtin) answers absence, which a `(…)`
// literal drops: ([$map:get $m "t"], [$map:get $m "k"], 9) is (1, 9). The
// native 'bfn map-get' site asked the stdlib chain (dispatch_call_fallback),
// whose map-get answers none there, and the built program refused at run time
// with CXER0001 after the read had acted. Built plain --native the executable
// answers the walker's answer; built --native-only it is refused at build or
// answers it under CX_NATIVE_STRICT=top with no fallback.

fn nmg_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const nmg_head = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/json' as=json]
"

struct NmgRun {
	code int
	out  string
}

fn nmg_run(cmd string) NmgRun {
	r := os.execute("perl -e 'alarm 600; exec @ARGV' ${cmd}")
	return NmgRun{
		code: r.exit_code
		out:  r.output.trim_space()
	}
}

// nmg_check: BODY (@ is a fresh directory) answers WANT on the walker, under
// CX_NATIVE=0, built plain --native, and built --native-only (or that build
// is refused, naming the fallback)
fn nmg_check(name string, body string, want string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nmg-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, nmg_head + body.replace('@', dir)) or { panic(err) }
	q := os.quoted_path(cx)
	qp := os.quoted_path(prog)
	walker := nmg_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert walker.code == 0 && walker.out == want, '${name} walker: exit ${walker.code} ${walker.out}'
	interp := nmg_run('env CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert interp.code == 0 && interp.out == want, '${name} CX_NATIVE=0: exit ${interp.code} ${interp.out}'
	if !nmg_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	plain := os.join_path(dir, '${name}-n')
	b := nmg_run('${hd} ${q} build --native --allow-all ${qp} -o ${os.quoted_path(plain)}')
	assert b.code == 0, '${name} --native build: ${b.out}'
	run := nmg_run('${hd} ${os.quoted_path(plain)}')
	assert run.code == 0 && run.out == want, '${name} built --native: exit ${run.code} ${run.out} vs walker ${want}'
	strict := os.join_path(dir, '${name}-s')
	bs := nmg_run('${hd} ${q} build --native --native-only --allow-all ${qp} -o ${os.quoted_path(strict)} 2>&1')
	if bs.code != 0 {
		assert bs.out.contains('fell back'), '${name} --native-only build failed without naming a fallback: ${bs.out}'
		return
	}
	errf := os.join_path(dir, 'strict.err')
	rs := nmg_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(strict)} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == want, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${want}'
}

// a missing member of a parsed object read after an effect: absence, dropped
// from the literal; a present member is its value
fn test_a_missing_member_of_an_opaque_map_is_absent() {
	nmg_check('absent', '[?let [= \$w [\$io:write-file "@/a.json" "{\\"k\\":1}"]]
      [= \$m [\$json:parse [\$io:read-file "@/a.json"]]]
  ([\$map:get \$m "t"], [\$map:get \$m "k"], 9)]',
		'(1, 9)')
}

// the absence tested: [?else] gives the default where the member is missing
// (a control: the [?else] site answers it natively today)
fn test_a_missing_member_of_an_opaque_map_takes_the_default() {
	nmg_check('default', '[?let [= \$w [\$io:write-file "@/a.json" "{\\"k\\":1}"]]
      [= \$m [\$json:parse [\$io:read-file "@/a.json"]]]
  ([?else [\$map:get \$m "t"] 0], [\$map:get \$m "k"])]',
		'(0, 1)')
}
