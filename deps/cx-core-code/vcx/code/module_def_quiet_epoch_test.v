module code

// module_def_quiet_epoch_test.v — https://github.com/cx-home/cx-core-code/issues/368 piece P7
// (design-core368a C5): a forced library def is code that never dies, but it is built after the
// interpreter's start-up epoch, so every collection traced it again (the a-std walk forces ~312
// defs; the ablation of an epoch after them took C2's lift cost from 1.12-1.15x back to 1.00-1.06x,
// issuecomment-7524330357). force() notes each forced def to the collector (vgc_note_long_lived);
// once the count stands still for 2 collections the collector takes a load-quiet epoch and the
// forced defs join the permanent generation (cx-home/v pcore368-w2/quiet-epoch).
//   a — 300 payload defs forced (each called once), then 24 collections over churn: one load-quiet
//       epoch is taken, and at least 9 in 10 forced closures lie in permanent spans
//   b — every def still answers after the promotion, and again after more collections
import cx
import os

const mq_defs = 300

fn mq_def(i int) string {
	return '[?def g${i} scope=public pure (\$x)
  [?let [= \$a [+ \$x ${i}]]
    [?if [> \$a 10] [then [* \$a 2]] [else \$a]]]]'
}

fn mq_payload() fn () {
	mut s := ['[; quiet ]']
	for i in 0 .. mq_defs {
		s << mq_def(i)
	}
	set_bundled_modules({
		'q.cx': s.join('\n') + '\n'
	})
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn mq_lazy(env MatchEnv, name string) &LazyDef {
	mut st := env.state
	mod := st.module_get_from('./q.cx', '') or { panic('the payload module is not in the table') }
	sc := st.module_scope_get(module_scope_key(mod)) or { panic('no module scope') }
	c := closure_at(unsafe { &sc.closures }, name)
	assert !isnil(c), '${name} is not in the module scope'
	assert !isnil(c.lazy), '${name} is built lazily'
	return c.lazy
}

@[noinline]
fn mq_churn(k int) int {
	mut xs := []string{cap: 2048}
	for i in 0 .. 2048 {
		xs << 'churn-${k}-${i:06}'
	}
	return xs.len
}

fn test_forced_defs_join_the_permanent_generation_once_forcing_goes_quiet() {
	if os.getenv('CX_LAZY_MODULE_DEFS') == '0' || os.getenv('VGC_QUIET_EPOCH') == '0' {
		return
	}
	$if vgc ? {
		restore := mq_payload()
		defer {
			restore()
		}
		caps_set_all()
		assert g_quiet_note, 'cx-core-code#407: the note is on by default'
		mut calls := ["[?lib './q.cx' as=q]"]
		for i in 0 .. mq_defs {
			calls << '[\$q:g${i} ${i}]'
		}
		prog := cx.parse_program(calls.join('\n')) or { panic('parse: ${err}') }
		mut env := new_env()
		epochs0 := vgc_quiet_epochs()
		eval(prog.body, mut env) or { panic('eval: ${err}') }
		mut n := 0
		for k in 0 .. 24 {
			n += mq_churn(k)
			gc_collect()
		}
		epochs := vgc_quiet_epochs() - epochs0
		mut in_perm := 0
		for i in 0 .. mq_defs {
			f := C.atomic_load_ptr(unsafe { voidptr(&mq_lazy(env, 'g${i}').forced) })
			assert f != unsafe { nil }, 'g${i} was not forced'
			if vgc_test_in_perm_span(f) {
				in_perm++
			}
		}
		// b — the defs answer after the promotion and after more collections
		mut check := ["[?lib './q.cx' as=q]"]
		for i in 0 .. mq_defs {
			check << '[\$q:g${i} ${i}]'
		}
		check << '[?str "ok"]'
		for k in 0 .. 3 {
			n += mq_churn(100 + k)
			gc_collect()
		}
		cprog := cx.parse_program(check.join('\n')) or { panic('parse: ${err}') }
		out := eval(cprog.body, mut env) or { panic('eval after the promotion: ${err}') }
		green := epochs >= 1 && in_perm * 10 >= mq_defs * 9
		eprintln('MQ ROW a ${if green { 'GREEN' } else { 'RED' }} want a load-quiet epoch and >= 90 % of ${mq_defs} forced closures permanent, got ${epochs} epochs, ${in_perm} permanent (churn ${n})')
		assert epochs >= 1, 'no load-quiet epoch after ${mq_defs} forced defs and 24 quiet collections'
		assert in_perm * 10 >= mq_defs * 9, 'only ${in_perm} of ${mq_defs} forced closures are permanent'
		assert out.str().contains('ok'), 'the defs after the promotion: ${out.str()}'
	}
}
