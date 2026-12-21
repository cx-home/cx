module main

import os
import testenv

// impure_seq_where_test.v — cx-core-code#208's acceptance: an impure def that
// iterates an impure builtin's sequence of maps directly in a [?for] with a
// [where [$map:get $e …]] and an [order-by] gives the same answer on the
// walker, the compiled path and the native path. (The onboarding failure
// behind #208 was the collector: a map index store into a permanent map went
// unbarriered, cx-home/v#57. This test pins the shape the issue named, on all
// three paths, called often enough that the compiled and native runs engage.)

fn program(path string) string {
	return "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/json' as=json]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/strings' as=str]
[?def events-of impure (\$hire)
  [?to-sequence [?for [in \$e [\$json:parse [\$io:read-file '${path}']]] [where [= [\$string [\$map:get \$e 'hire']] \$hire]]
                  [order-by [\$str:to-int [\$string [\$map:get \$e 'seq']]]] [yield [\$string [\$map:get \$e 'action']]]]]]
[?def all-of impure (\$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$count [\$events-of [?if [= [% \$i 2] 0] [then 'E-1'] [else 'E-2']]]]]]]]
([\$events-of 'E-1'], [\$events-of 'E-2'], [\$count [\$events-of 'E-3']], [\$sum [\$all-of 60]])"
}

const events = '[{"hire": "E-1", "seq": "3", "action": "approved"}, {"hire": "E-2", "seq": "2", "action": "submitted"}, {"hire": "E-1", "seq": "1", "action": "submitted"}, {"hire": "E-2", "seq": "4", "action": "rejected"}, {"hire": "E-1", "seq": "5", "action": "onboarded"}]'

fn run_arm(cx string, envs string, prog string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-read -e ${os.quoted_path(prog)}')
	assert r.exit_code == 0, '${envs}: ${r.output}'
	return r.output.trim_space()
}

fn test_an_impure_def_over_an_impure_builtins_maps_answers_alike_on_every_path() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_impseq_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'events.json')
	os.write_file(path, events) or { panic(err) }
	prog := program(path)
	walker := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', prog)
	// E-1 in seq order, E-2 in seq order, no event of E-3; 30 calls of each
	// hire: 30 x 3 + 30 x 2 events
	assert walker == "((submitted, approved, onboarded), (submitted, rejected), 0, 150)", 'walker: ${walker}'
	compiled := run_arm(cx, 'CX_NATIVE=0', prog)
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	native := run_arm(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync', prog)
	assert native == walker, 'native ${native} vs walker ${walker}'
}
