module code

// module_def_build_epoch_test.v — https://github.com/cx-home/cx-core-code/issues/454 step (a): a
// bundled module's built def bodies are code that never dies, but while a program first uses a
// large module every collection marked them again as young objects — the load-quiet epoch
// (cx-core-code#368 P7) waits for the forcing to stand still for 2 collections, and a module in
// first use never stands still (connector 61's graded row: 0.40 G of 1.247 G instructions in
// collections against the raw twin's 0.03 G).
//   a — 200 module defs are forced in one evaluation, then two collections run (no quiet window):
//       the second collection traces (marked less permanent bytes) at most a quarter of what the
//       build added to the marked set; red before the fix (it traced every body)
//   b — every def still answers after the collections
import cx
import os

const be_defs = 200

fn be_def(i int) string {
	return '[?def h${i} scope=public pure (\$x)
  [?let [= \$a [+ \$x ${i}]]
        [= \$b [?str "h${i}-{\$a}-tail"]]
        [= \$c [?if [> \$a 10] [then [* \$a 2]] [else [- \$a 1]]]]
        [= \$d [* \$c [+ \$a ${i}]]]
    [?if [> \$d 1000000000] [then \$b] [else [+ \$c [?if [= \$a ${i}] [then 0] [else 1]]]]]]]'
}

fn be_payload() fn () {
	mut s := ['[; build epoch ]']
	for i in 0 .. be_defs {
		s << be_def(i)
	}
	set_bundled_modules({
		'be.cx': s.join('\n') + '\n'
	})
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn be_traced() (u64, u64) {
	_, marked, perm := vgc_last_full_probe()
	return marked, if marked > perm { marked - perm } else { u64(0) }
}

fn test_defs_built_in_first_use_are_not_traced_by_every_collection() {
	if os.getenv('CX_LAZY_MODULE_DEFS') == '0' || os.getenv('VGC_PERM') == '0'
		|| os.getenv('CX_GC_BUILD_EPOCH_KB') == '0' {
		return
	}
	$if vgc_concurrent ? {
		restore := be_payload()
		defer {
			restore()
		}
		caps_set_all()
		assert g_quiet_note, 'the note is on by default'
		gc_collect()
		gc_collect()
		marked0, traced0 := be_traced()
		mut calls := ["[?lib './be.cx' as=be]"]
		for i in 0 .. be_defs {
			calls << '[\$be:h${i} ${i}]'
		}
		calls << '[?str "ok"]'
		prog := cx.parse_program(calls.join('\n')) or { panic('parse: ${err}') }
		mut env := new_env()
		out := eval(prog.body, mut env) or { panic('eval: ${err}') }
		gc_collect()
		gc_collect()
		marked1, traced1 := be_traced()
		grew := if marked1 > marked0 { marked1 - marked0 } else { u64(0) }
		traced_grew := if traced1 > traced0 { traced1 - traced0 } else { u64(0) }
		green := grew > 0 && traced_grew * 4 <= grew
		eprintln('BE ROW a ${if green { 'GREEN' } else { 'RED' }} want the 2nd collection after ${be_defs} forced defs to trace <= 1/4 of what they added, got marked +${grew / 1024} KB, traced +${traced_grew / 1024} KB (marked ${marked0 / 1024} -> ${marked1 / 1024} KB, traced ${traced0 / 1024} -> ${traced1 / 1024} KB)')
		assert grew > 0, 'the build added nothing to the marked set'
		assert traced_grew * 4 <= grew, 'the collection traced ${traced_grew / 1024} KB of the ${grew / 1024} KB the forced defs added'
		assert out.str().contains('ok'), 'the defs: ${out.str()}'
		// b — the defs answer again after the collections
		mut again := ["[?lib './be.cx' as=be]"]
		for i in 0 .. be_defs {
			again << '[\$be:h${i} ${i + 1}]'
		}
		again << '[?str "ok2"]'
		aprog := cx.parse_program(again.join('\n')) or { panic('parse: ${err}') }
		out2 := eval(aprog.body, mut env) or { panic('eval after the collections: ${err}') }
		assert out2.str().contains('ok2'), 'the defs after the collections: ${out2.str()}'
	}
}
