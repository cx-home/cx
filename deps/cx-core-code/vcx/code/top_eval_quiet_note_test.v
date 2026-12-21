module code

// top_eval_quiet_note_test.v — https://github.com/cx-home/cx-core-code/issues/368 S1b
// (design-core368d DESIGN (d), issuecomment-7541813682): force() notes a forced def to the
// collector's load-quiet epoch only in a process's first top-level evaluation (g_top_evals,
// compiled_def.v; the cx-core-code#387 retention rule). The CLI's one evaluation is
// eval_code_streaming_opts; for a program it does not stream, its body falls back to the one-shot
// eval_code_parsed, and both reset the compiled caches — so the one evaluation counted twice and
// no def was ever noted in the CLI (the walk read qe=0 on 64aa4f5b9 vs qe=1 on d0c5f9f9d).
//   a — the process's first evaluation, a non-streamed program through eval_code_streaming_opts:
//       the def it forces is noted (one top-level evaluation counted)
//   b — a second top-level evaluation (eval_code) in the same process notes none
// Its own file: g_top_evals is per process, and this test reads it from 0.

fn tq_payload() fn () {
	mut s := ['[; quiet note ]']
	for i in 0 .. 4 {
		s << '[?def h${i} scope=public pure (\$x) [+ \$x ${i}]]'
	}
	set_bundled_modules({
		'tq.cx': s.join('\n') + '\n'
	})
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn tq_noted() u64 {
	$if vgc ? {
		return C.vgc_atomic_add_u64(&vgc_ll_count, 0)
	}
	return 0
}

fn test_a_def_forced_in_the_cli_evaluation_is_noted_and_not_in_a_second() {
	$if vgc ? {
		restore := tq_payload()
		defer {
			restore()
		}
		caps_set_all()
		assert g_top_evals == 0, 'the test process begins with no top-level evaluation'
		// cx-core-code#407 rev 3: the note is ON by default again — guide_build's loss was a stale V
		// compiler binary (pre-K1 store gate over the K1 runtime), not the load-quiet epoch
		assert g_quiet_note == true, 'cx-core-code#407: a CLI evaluation notes its forced defs by default'
		mut chunks := []string{}
		mut cref := &chunks
		sink := fn [mut cref] (chunk string) ! {
			cref << chunk
		}
		// a — the CLI's path: one evaluation, not streamed (a [?lib] call answers one value)
		n0 := tq_noted()
		eval_code_streaming_opts('', "[?lib './tq.cx' as=q] [\$q:h1 1]", 'text', sink,
			false) or { panic('streaming eval: ${err}') }
		n1 := tq_noted()
		top_a := g_top_evals
		// b — a second top-level evaluation in the same process
		got := eval_code('', "[?lib './tq.cx' as=q] [\$q:h2 1]", 'text') or { panic('eval_code: ${err}') }
		n2 := tq_noted()
		green_a := top_a == 1 && n1 > n0
		green_b := n2 == n1
		eprintln('TQ ROW a ${if green_a { 'GREEN' } else { 'RED' }} want 1 top-level evaluation and a def noted, got ${top_a} evaluations, ${n1 - n0} noted (out ${chunks.join('').trim_space()})')
		eprintln('TQ ROW b ${if green_b { 'GREEN' } else { 'RED' }} want no def noted in a second evaluation, got ${n2 - n1} (out ${got.trim_space()})')
		assert chunks.join('').contains('2'), 'h1 1 answers 2: ${chunks}'
		assert got.contains('3'), 'h2 1 answers 3: ${got}'
		assert top_a == 1, 'the CLI evaluation counted ${top_a} top-level evaluations, want 1'
		assert n1 > n0, 'the def forced in the first evaluation was not noted to the load-quiet epoch'
		assert n2 == n1, 'a second top-level evaluation noted ${n2 - n1} defs, want 0'
	}
}
