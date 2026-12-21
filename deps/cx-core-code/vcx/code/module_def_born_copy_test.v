module code

// module_def_born_copy_test.v — https://github.com/cx-home/v/issues/134 C1: a bundled module's
// forced def bodies are copied once into the collector's born-permanent spans (module_lazy.v
// born_body_copy), with core's build epoch off (CX_GC_BUILD_EPOCH_KB=0; module_def_build_epoch_test
// reads the same rows with it on). 200 defs of one module are forced with the copy off, 200 defs
// of a second module (the same defs, another string) with it on; two collections after each.
//   a — the copy on: the second collection traces at most a quarter of what the build added to
//       the marked set (the copy off traces all of it: +3,163 of +3,163 KB on core 7b5a08bd). The
//       window is the forces and their first calls: the module's load and the calls' parse come
//       before it (pv134-p5c 12-19: with the load in the window, +188 KB of young bytes no copy
//       touches set the row on a core whose bodies shrank, connector 61 S4b)
//   b — the copy on: the born bytes are at most 1.25 times what the copy-off build added
//       (whole-force routing, pv134-p3a's probe: 5,750 KB born for 3,163 KB)
//   c — every def of both modules answers again after the collections
import cx
import os

const bc_defs = 200

fn bc_def(i int, tag string) string {
	return '[?def h${i} scope=public pure (\$x)
  [?let [= \$a [+ \$x ${i}]]
        [= \$b [?str "h${i}-{\$a}-${tag}"]]
        [= \$c [?if [> \$a 10] [then [* \$a 2]] [else [- \$a 1]]]]
        [= \$d [* \$c [+ \$a ${i}]]]
    [?if [> \$d 1000000000] [then \$b] [else [+ \$c [?if [= \$a ${i}] [then 0] [else 1]]]]]]]'
}

fn bc_payload() fn () {
	mut so := ['[; born copy, off ]']
	mut sn := ['[; born copy, on ]']
	for i in 0 .. bc_defs {
		so << bc_def(i, 'off')
		sn << bc_def(i, 'on')
	}
	set_bundled_modules({
		'bo.cx': so.join('\n') + '\n'
		'bn.cx': sn.join('\n') + '\n'
	})
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn bc_traced() (u64, u64) {
	_, marked, perm := vgc_last_full_probe()
	return marked, if marked > perm { marked - perm } else { u64(0) }
}

fn bc_calls(mod string, k int, tag string) string {
	mut calls := ["[?lib './${mod}.cx' as=m]"]
	for i in 0 .. bc_defs {
		calls << '[\$m:h${i} ${i + k}]'
	}
	calls << '[?str "${tag}"]'
	return calls.join('\n')
}

// bc_arm forces the 200 defs of MOD with the copy on or off: (marked growth, traced growth, born
// bytes) over two collections
fn bc_arm(mod string, copy bool, mut env MatchEnv) (u64, u64, u64) {
	g_pborn_copy = if copy { i8(1) } else { i8(0) }
	// the module's load ([?lib]: its text, heads and lazy defs) and the parse of the calls are not
	// the build of the forced defs: both are done before the baseline, so the rows read the forces
	lp := cx.parse_program("[?lib './${mod}.cx' as=m]\n[?str \"l-${mod}\"]") or { panic('parse: ${err}') }
	lo := eval(lp.body, mut env) or { panic('eval: ${err}') }
	assert lo.str().contains('l-${mod}'), 'the load: ${lo.str()}'
	prog := cx.parse_program(bc_calls(mod, 0, 'ok-${mod}')) or { panic('parse: ${err}') }
	gc_collect()
	gc_collect()
	marked0, traced0 := bc_traced()
	born0 := vgc_perm_born_bytes()
	out := eval(prog.body, mut env) or { panic('eval: ${err}') }
	assert out.str().contains('ok-${mod}'), 'the defs: ${out.str()}'
	born := vgc_perm_born_bytes() - born0
	gc_collect()
	gc_collect()
	marked1, traced1 := bc_traced()
	grew := if marked1 > marked0 { marked1 - marked0 } else { u64(0) }
	traced_grew := if traced1 > traced0 { traced1 - traced0 } else { u64(0) }
	return grew, traced_grew, born
}

fn test_forced_bodies_born_permanent_by_one_copy() {
	if os.getenv('CX_LAZY_MODULE_DEFS') == '0' || os.getenv('VGC_PERM') == '0'
		|| os.getenv('VGC_PERM_BORN') == '0' || os.getenv('CX_PBORN_COPY') == '0' {
		return
	}
	$if vgc_concurrent ? {
		g_build_epoch_kb = 0
		restore := bc_payload()
		defer {
			restore()
		}
		caps_set_all()
		assert g_quiet_note, 'the note is on by default'
		mut env := new_env()
		og, ot, ob := bc_arm('bo', false, mut env)
		copies0 := g_pborn_copies
		ng, nt, nb := bc_arm('bn', true, mut env)
		copies := g_pborn_copies - copies0
		eprintln('BC off: marked +${og / 1024} KB traced +${ot / 1024} KB born ${ob / 1024} KB')
		eprintln('BC on: marked +${ng / 1024} KB traced +${nt / 1024} KB born ${nb / 1024} KB copies ${copies} misses ${g_pborn_copy_miss}')
		ga := ng > 0 && nt * 4 <= ng
		gb := nb > 0 && nb * 4 <= og * 5
		eprintln('BC ROW a ${if ga { 'GREEN' } else { 'RED' }} want the 2nd collection to trace <= 1/4 of the build, got +${nt / 1024} of +${ng / 1024} KB')
		eprintln('BC ROW b ${if gb { 'GREEN' } else { 'RED' }} want born <= 1.25 x the copy-off build, got ${nb / 1024} KB for ${og / 1024} KB')
		assert ob == 0, 'the copy off bore ${ob} bytes'
		assert copies == u64(bc_defs), 'copies ${copies} of ${bc_defs} forced bodies'
		assert ga, 'the collection traced ${nt / 1024} KB of the ${ng / 1024} KB the forced defs added'
		assert gb, '${nb / 1024} KB born for ${og / 1024} KB of bodies'
		// c — both modules' defs answer after the collections
		for mod in ['bo', 'bn'] {
			p := cx.parse_program(bc_calls(mod, 1, 'ok2-${mod}')) or { panic('parse: ${err}') }
			out := eval(p.body, mut env) or { panic('eval after the collections: ${err}') }
			assert out.str().contains('ok2-${mod}'), 'the defs after the collections: ${out.str()}'
		}
		g_pborn_copy = -1
	}
}
