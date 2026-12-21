module main

import os
import testenv

// native_hole_effect_test.v — https://github.com/cx-home/cx-core-code/issues/419 (the built-executable sibling of
// https://github.com/cx-home/cx-core-code/issues/418): in a `cx build --native` program an impure def's walker hole
// (the native 'wlit' host: eval_literal per call) is not marked as an effect that acted (hctx.acted counts 'eff' and
// 'fcomp' sites only), and the two hole refusals of the compiled tree (wnode_holes) are off where native code runs an
// impure def. So a hole that acts — an effect-point directive in it, or a closure it runs whose body is one — then a
// bail before any marked effect site (here [$str:to-int 'x'] answering an err where native code takes an int) makes
// run_compiled_impure answer none, and the walker runs the def again from its start: the hole acts twice.
//
// Each row: def k does native work (a loop — past the host-bound rule, cx-core-code#371), then the hole, then the
// bailing call, then an effect call; the program calls k three times with '1', then once with the run's argument
// under a top-level [?else] (a catching form inside k would keep it off native code), then reads
// [?test-counter name=k]. The built program, run with 'x', must read the walker's count, and its trace must show k
// generated and bailing in native code (the row reaches its target). Red on core main 7b37004e4: the directive and
// closure rows read count=5 for the walker's 4; the call row reads equal (its wlit host bails before the append).

const nhe_loop = '[= \$t [?loop [= \$i 1] [= \$a 0] [?if [> \$i \$m] [then [break \$a]] [else [continue [+ \$i 1] [+ [* \$a 3] [- [* \$i \$i] [+ \$i [* 2 \$i]]]]]]]]]'

struct NheRow {
	name   string
	what   string
	hole   string
	pre    string
	fbody  string = '[?test-counter name=k op=inc]'
	mutant bool   = true
	// tail: k ends with an effect call ([\$env:write-line]); a row without
	// one keeps a 'cn' site in k's unit (cx-private#2055 refuses a 'cn'
	// beside an effect call) and k's unit is a training record, generated
	// at no run (no 'unit k' trace line: the bail at k's str:to-int site
	// is the proof the row reaches k's native run)
	tail bool = true
	// defs: more defs the row's program holds (a pure def the hole calls)
	defs string
	// menv: the mutant arm's switch — the row must read otherwise under it
	menv string = 'CX_EFF_HOLE_GUARD=0'
	// nenv: env the built program's runs (and its mutant arm) take
	nenv string
	// warm: forms the program runs on its main thread before the calls of k
	// (https://github.com/cx-home/cx-core-code/issues/467: calls of \$f there
	// make the training run sign the closure, so the image holds its unit)
	warm string
	// reach: a trace line the built program's run must hold — the row's own
	// proof that it reached its target
	reach string
	// csv: the row's program reads d.csv (a header and one row) — the test
	// writes it beside k.cx
	csv bool
	// flet: bindings the program makes before \$f (a step value \$f uses)
	flet string
}

const nhe_rows = [
	NheRow{
		name: 'directive'
		what: 'an effect-point directive in the hole: [?element "r" [?test-counter name=k op=inc]]'
		hole: '[?element "r" [?test-counter name=k op=inc]]'
	},
	NheRow{
		name: 'closure'
		what: 'a closure the hole runs, its body an effect-point directive: [?map (1) [using \$f]]'
		hole: '[?element "r" [?to-array [?map (1) [using \$f]]]]'
	},
	NheRow{
		name:   'a4'
		what:   'a closure the hole runs whose body calls an impure def holding the directive (design-core413e a4) — the call is refused before it acts by the crun guard, so the guard-off mutant reads equal too'
		hole:   '[?element "r" [?to-array [?map (1) [using \$f]]]]'
		fbody:  '[\$imp]'
		mutant: false
	},
	NheRow{
		name:   'a5'
		what:   'an effect site acted before the hole (design-core413e a5): the hole raises, is evaluated again guard off and the run marked acted — the later bail is refused, never re-run'
		hole:   '[?element "r" [?test-counter name=k op=inc]]'
		pre:    '[= \$b0 [\$env:write-line "pre"]]'
		mutant: false
	},
	NheRow{
		name: 'cn'
		what: 'a hole inside a node the native subset hands to the compiled tree (a \'cn\' site, [?take] over a literal sequence): its CRun runs no exec_wlit guard (no eff_ok) — the host dispatcher opens it (native_host_call_g)'
		hole: '[?to-array [?take 1 ([?element "r" [?test-counter name=k op=inc]])]]'
		tail: false
	},
	NheRow{
		name: 'wlazy'
		what: 'a lazy [?take-while] built at a \'wlazy\' site, its predicate holding the hole, pulled at a [\$first] site before any effect acts: the predicate runs at the pull'
		hole: '[\$first [?take-while (7) [using [?fn (\$x) [?let [= \$q [?element "r" [?test-counter name=k op=inc]]] true]]]]]'
	},
	NheRow{
		name:  'a5c'
		what:  'an effect site acted, then a closure in the hole calls an impure def (https://github.com/cx-home/cx-core-code/issues/420): the compiled-run guard refused the call and the run stopped — lifted after an effect acted (S1)'
		hole:  '[?element "r" [?to-array [?map (1) [using \$f]]]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		fbody: '[\$imp]'
		menv:  'CX_NATIVE_ACTED_LIFT=0'
	},
	NheRow{
		name:  'a5c-call'
		what:  'an effect site acted, then an impure builtin call in the hole (420): S1'
		hole:  '[?element "r" [\$io-append-file "P" "h;"]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		menv:  'CX_NATIVE_ACTED_LIFT=0'
	},
	NheRow{
		name:  'a5c-wlazy'
		what:  'an effect site acted, then a lazy [?take-while] whose predicate calls an impure def, pulled at [\$first] (420): S1 at a pull site'
		hole:  '[\$first [?take-while (7) [using [?fn (\$x) [?let [= \$q [\$imp]] true]]]]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		menv:  'CX_NATIVE_ACTED_LIFT=0'
	},
	NheRow{
		name:  'a5c-else'
		what:  'an effect site acted, then the closure catches the refused call, [?else [\$imp] 7] (https://github.com/cx-home/cx-core-code/issues/421): the run answered and run_compiled threw the answer away — the def ran twice'
		hole:  '[?element "r" [?to-array [?map (1) [using \$f]]]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		fbody: '[?else [\$imp] 7]'
		menv:  'CX_NATIVE_ACTED_LIFT=0'
	},
	NheRow{
		name:  'a5c-elsecall'
		what:  'an effect site acted, then [?else [\$io-append-file "P" "h;"] 7] in the hole (421)'
		hole:  '[?element "r" [?else [\$io-append-file "P" "h;"] 7]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		menv:  'CX_NATIVE_ACTED_LIFT=0'
	},
	NheRow{
		name:  'a4-else'
		what:  'nothing acted, the closure catches the refused call (421): the site bails on the moved refusal count (S3)'
		hole:  '[?element "r" [?to-array [?map (1) [using \$f]]]]'
		fbody: '[?else [\$imp] 7]'
		menv:  'CX_NATIVE_REFUSE_BAIL=0'
	},
	NheRow{
		name:  'a4-elsecall'
		what:  'nothing acted, [?else [\$io-append-file "P" "h;"] 7] in the hole (421): S3'
		hole:  '[?element "r" [?else [\$io-append-file "P" "h;"] 7]]'
		menv:  'CX_NATIVE_REFUSE_BAIL=0'
	},
	NheRow{
		name:  's2'
		what:  'an effect site acted, then a host site of the run notes a compiled-run refusal (CX_TEST_REFUSE_NOTE=1, as a refusal on another thread during the run would: cx_crun_aborts is process-wide; no single-thread shape reaches it, a nested compiled run refuses an impure callee before the walker meets it) — the answer of a run that acted is kept (420 S2), or the walker runs it, and the top-level form holding it, again'
		hole:  '[?element "r" 7]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		menv:  'CX_NATIVE_ACTED_KEEP=0'
		nenv:  'CX_TEST_REFUSE_NOTE=1'
	},
	NheRow{
		name:  'a5c-err'
		what:  'an effect site acted, then the closure calls an impure def and answers an err the walker ignores (420)'
		hole:  '[?element "r" [?to-array [?map (1) [using \$f]]]]'
		pre:   '[= \$b0 [\$env:write-line "pre"]]'
		fbody: '[?let [= \$q [\$imp]] [\$str:to-int "zz"]]'
		mutant: false
	},
	NheRow{
		name:  'par'
		what:  'a closure whose body reaches an effect-point directive for one of its items, run by a [par] map in the hole (https://github.com/cx-home/cx-core-code/issues/440): the workers carry the hole, the directive refuses on its worker before it acts and the hole bails at the join (one item alone counts: two workers\' increments of one [?test-counter] can lose an update on any tier)'
		hole:  '[?element "r" [?to-array [?map (1, 2) [using \$f] [par 2]]]]'
		fbody: '[?if [= \$x 1] [then [?test-counter name=k op=inc]] [else 0]]'
		menv:  'CX_EFF_HOLE_CARRY=0'
	},
	NheRow{
		name:   'par-a4'
		what:   'a [par] map in the hole whose closure calls an impure def for one of its items (440): the call is refused on the worker by the carried compiled-run guard, with the hole carried or not'
		hole:   '[?element "r" [?to-array [?map (1, 2) [using \$f] [par 2]]]]'
		fbody:  '[?if [= \$x 1] [then [\$imp]] [else 0]]'
		mutant: false
	},
	// https://github.com/cx-home/cx-core-code/issues/467: the closure's own
	// native unit runs under a guard its run did not enter — k's, on the same
	// thread or adopted by a [par] worker — and its 'eff' site lifted that
	// guard: [\$imp] acted in the hole unmarked, and the bail at str:to-int ran
	// k again on the walker (count 5 for 4 on core d1e21dbfd, every run of a
	// build whose image holds the closure's unit). The closure does native
	// work (past the host-bound rule) and is called on the main thread first
	// (the training run signs it). Rule L: the site lifts no guard that is not
	// its run's; CX_NATIVE_LIFT_OWN=0 is the mutant arm.
	NheRow{
		name:  'par-fn-unit'
		what:  'a [par] map in the hole whose closure has a native unit of its own with an effect site (467): the site lifts no guard a worker adopted'
		hole:  '[?element "r" [?to-array [?map (1, 2) [using \$f] [par 2]]]]'
		fbody: '[?if [= [+ [* \$x \$x] 1] [+ \$x \$x]] [then [\$imp]] [else [- [* \$x 3] [* \$x 3]]]]'
		warm:  '[\$f 2] [\$f 2] [\$f 2] [\$f 2]'
		menv:  'CX_NATIVE_LIFT_OWN=0'
		reach: "the guard is not this run's"
	},
	NheRow{
		name:  'fn-unit'
		what:  'a serial map in the hole whose closure has a native unit of its own with an effect site (467): the site lifts no guard of the run that holds the hole'
		hole:  '[?element "r" [?to-array [?map (1, 2) [using \$f]]]]'
		fbody: '[?if [= [+ [* \$x \$x] 1] [+ \$x \$x]] [then [\$imp]] [else [- [* \$x 3] [* \$x 3]]]]'
		warm:  '[\$f 2] [\$f 2] [\$f 2] [\$f 2]'
		menv:  'CX_NATIVE_LIFT_OWN=0'
		reach: "the guard is not this run's"
	},
	// https://github.com/cx-home/cx-core-code/issues/467 row R5: the closure
	// inlines an impure def whose comprehension reads a CSV reader's rows (the
	// columnar engine's: an 'fcomp' site in the closure's own unit) and calls
	// the step \$g = [?fn (\$r) [\$imp]] a row; fcomp_eval lifted k's guard
	// and [\$imp] acted in the hole unmarked (count 5 for 4 on d1e21dbfd, 4 of 4
	// builds, serial and [par 2])
	NheRow{
		name:  'fn-fcomp'
		what:  'a serial map in the hole whose closure\'s native unit holds a comprehension over columnar data (an impure def inlined: its fcomp site), its step calling [\$imp] (467 R5): fcomp_eval lifts no guard of another run'
		hole:  '[?element "r" [?to-array [?map (1, 2) [using \$f]]]]'
		defs:  '[?lib \'cx-stdlib/csv\' as=csv]\n[?lib \'cx-stdlib/io\' as=io]\n[?def each2 impure (\$step \$m) [?let [= \$t [?loop [= \$i 1] [= \$a 0] [?if [> \$i \$m] [then [break \$a]] [else [continue [+ \$i 1] [+ [* \$a 3] [- [* \$i \$i] [+ \$i [* 2 \$i]]]]]]]]] [= \$c [\$count [?for [in \$r [\$csv:rows [\$io:open "d.csv" "r"]]] [yield [\$step \$r]]]]] [+ \$c [- \$t \$t]]]]'
		fbody: '[?if [= [+ [* \$x \$x] 1] [+ \$x \$x]] [then [\$each2 \$g [* \$x 2]]] [else [- [* \$x 3] [* \$x 3]]]]'
		warm:  '[\$f 2] [\$f 2] [\$f 2] [\$f 2]'
		menv:  'CX_NATIVE_LIFT_OWN=0'
		reach: "the guard is not this run's"
		flet:  '[= \$g [?fn (\$r) [\$imp]]]'
		csv:   true
	},
	// https://github.com/cx-home/cx-core-code/issues/467 row R5: the closure
	// inlines an impure def whose comprehension reads a CSV reader's rows (the
	// columnar engine's: an 'fcomp' site in the closure's own unit) and calls
	// the step \$g = [?fn (\$r) [\$imp]] a row; fcomp_eval lifted k's guard
	// and [\$imp] acted in the hole unmarked (count 5 for 4 on d1e21dbfd, 4 of 4
	// builds, serial and [par 2])
	NheRow{
		name:  'par-fn-fcomp'
		what:  'fn-fcomp under [par 2] (467 R5): the worker\'s adopted guard'
		hole:  '[?element "r" [?to-array [?map (1, 2) [using \$f] [par 2]]]]'
		defs:  '[?lib \'cx-stdlib/csv\' as=csv]\n[?lib \'cx-stdlib/io\' as=io]\n[?def each2 impure (\$step \$m) [?let [= \$t [?loop [= \$i 1] [= \$a 0] [?if [> \$i \$m] [then [break \$a]] [else [continue [+ \$i 1] [+ [* \$a 3] [- [* \$i \$i] [+ \$i [* 2 \$i]]]]]]]]] [= \$c [\$count [?for [in \$r [\$csv:rows [\$io:open "d.csv" "r"]]] [yield [\$step \$r]]]]] [+ \$c [- \$t \$t]]]]'
		fbody: '[?if [= [+ [* \$x \$x] 1] [+ \$x \$x]] [then [\$each2 \$g [* \$x 2]]] [else [- [* \$x 3] [* \$x 3]]]]'
		warm:  '[\$f 2] [\$f 2] [\$f 2] [\$f 2]'
		menv:  'CX_NATIVE_LIFT_OWN=0'
		reach: "the guard is not this run's"
		flet:  '[= \$g [?fn (\$r) [\$imp]]]'
		csv:   true
	},
	NheRow{
		name: 'call'
		what: 'an impure builtin call in the hole: [\$io-append-file "P" "h;"]'
		hole: '[?element "r" [\$io-append-file "P" "h;"]]'
	},
]

fn nhe_prog(row NheRow) string {
	tail := if row.tail { '[= \$b [\$env:write-line [?str \"b{\$n}\"]]]' } else { '' }
	return "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?def imp impure () [?test-counter name=k op=inc]]
${row.defs}
[?def k impure (\$s \$m \$f) [?let ${nhe_loop} ${row.pre} [= \$e ${row.hole}] [= \$n [+ [\$str:to-int \$s] [- \$t \$t]]] ${tail} \$n]]
[?let [= \$s [\$nth [?to-sequence [\$env:argv]] 2]] ${row.flet} [= \$f [?fn (\$x) ${row.fbody}]]
  [?do ${row.warm} [\$k '1' 5 \$f] [\$k '1' 6 \$f] [\$k '1' 7 \$f] [\$env:write-line [?str \"got {[?else [\$k \$s 8 \$f] 'E']}\"]]
       [\$env:write-line [?str \"count={[?test-counter name=k op=read]} file={[\$io-read-file 'P']}\"]] [\$env:exit 0]]]
"
}

fn nhe_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make build-vcx-kit)')
		return false
	}
	return true
}

fn nhe_last(out string, key string) string {
	for line in out.split_into_lines().reverse() {
		if line.starts_with(key) {
			return line
		}
	}
	return ''
}

fn test_a_built_programs_hole_acts_once() {
	if !nhe_cc() {
		return
	}
	cx := testenv.cx_bin()
	mut bad := []string{}
	for row in nhe_rows {
		nbad := bad.len
		dir := os.join_path(os.temp_dir(), 'cx-native-hole-effect-${row.name}-${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		os.write_file(os.join_path(dir, 'k.cx'), nhe_prog(row)) or { panic(err) }
		if row.csv {
			os.write_file(os.join_path(dir, 'd.csv'), 'a\n1\n') or { panic(err) }
		}
		pf := os.join_path(dir, 'P')
		cd := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)}'
		out := os.join_path(dir, 'k-native')
		// the training run reads P too
		os.write_file(pf, '') or { panic(err) }
		b :=
			os.execute('${cd} ${os.quoted_path(cx)} build --native --allow-all k.cx -o ${os.quoted_path(out)} -- 1 < /dev/null 2>&1')
		assert b.exit_code == 0, '${row.name}: the --native build exits ${b.exit_code}: ${b.output}'
		for arg in ['1', 'x'] {
			os.write_file(pf, '') or { panic(err) }
			w := os.execute('${cd} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all k.cx ${arg} 2>/dev/null')
			os.write_file(pf, '') or { panic(err) }
			ef := os.join_path(dir, 'trace-${arg}')
			n :=
				os.execute('${cd} ${row.nenv} CX_NATIVE_TRACE=1 ${os.quoted_path(out)} ${arg} 2> ${os.quoted_path(ef)}')
			tr := os.read_file(ef) or { '' }
			wc := nhe_last(w.output, 'count=')
			nc := nhe_last(n.output, 'count=')
			wg := nhe_last(w.output, 'got ')
			ng := nhe_last(n.output, 'got ')
			// the whole standard output, the counter and the file P
			// (https://github.com/cx-home/cx-core-code/issues/421: a def run
			// twice shows in its lines, not in got / count)
			if wc == '' || nc != wc || ng != wg || n.output != w.output {
				// the built program's whole trace and the build's output go
				// with the red (https://github.com/cx-home/cx-core-code/issues/467
				// done-when 3: the one red of TRAIN 547 left no trace)
				bad << '${row.name} (${row.what}) arg ${arg}: the built program reads `${n.output.replace('\n',
					' ')}`, the walker `${w.output.replace('\n', ' ')}`\n--- the built program\'s trace (${ef})\n${tr}--- the build\n${b.output}'
			}
			if row.reach != '' && !tr.contains(row.reach) {
				bad << '${row.name} arg ${arg}: no `${row.reach}` line in the trace — the row does not reach its target: ${tr#[..600]}'
			}
			// a row without the tail: k's unit is a record; with arg x its bail
			// at k's own str:to-int site (no guard) or at its 'cn' site (the
			// guard raised) is the proof
			reached := tr.contains('cx-native: unit k ') || (!row.tail && (arg == '1'
				|| tr.contains('( str:to-int)') || tr.contains('(cn )')))
			if !reached {
				bad << '${row.name} arg ${arg}: k never generated in native code — the row does not reach its target: ${tr#[..400]}'
			}
			if arg == 'x' && row.mutant && row.name != 'call' {
				// the mutant arm: with the hole guard off the hole acts in
				// native code and again on the walker's re-run — the row
				// must see the guard
				os.write_file(pf, '') or { panic(err) }
				m :=
					os.execute('${cd} ${row.nenv} ${row.menv} ${os.quoted_path(out)} ${arg} 2>/dev/null')
				if m.output == w.output {
					bad << '${row.name}: the mutant ${row.menv} reads the walker\'s output — the row does not see its part'
				}
			}
			if arg == 'x' && !tr.contains('cx-native: bail ') {
				bad << '${row.name} arg x: no native bail read — the row does not reach the re-run: ${tr#[..400]}'
			}
		}
		if bad.len > nbad {
			// a red row keeps its directory: the built program, k.cx, the traces
			bad << '${row.name}: its directory is kept: ${dir}'
		} else {
			os.rmdir_all(dir) or {}
		}
	}
	assert bad.len == 0, bad.join('\n')
}
