module code

// jit_impure_compile_test.v — https://github.com/cx-home/cx-core-code/issues/371
// (native on, the default, ran the connector http walk slower than
// CX_NATIVE=0). cx-private#2047 compiles an impure def (a command, or a def
// with [effects]) so the native backend can generate it, but only a built
// executable (native_aot) or the training run of `cx build --native`
// (native_train) runs it natively: under `cx run` run_compiled_impure answers
// none at every call and the walker runs the body. The compiled tree is made
// and kept for nothing — on the walk-only row (dev build, pacer pinned at
// 32 MB) the connector's impure defs compiled read 0.24 G instructions of the
// 1.7 G native-on gap (21.30 G -> 21.06 G with no impure compile; CX_NATIVE=0
// 20.95 G). A run that is neither compiles no impure def; its answers are the
// walker's, as with the native tier off. (A plain impure def's tree for
// the compiled run under `cx run`, https://github.com/cx-home/cx-core-code/issues/413
// DESIGN-413, is not a native compile: g_impure_compiles counts those only.)

const jit_impure_prog = "[?lib 'cx-stdlib/time' as=time]
[?def stamp impure (\$i) [+ \$i [?if [> [\$time:monotonic-now] 0] [then 0] [else 1]]]]
[?def stamp2 impure (\$i) [\$stamp [+ \$i 1]]]
[\$sum [?for [in \$i [\$range 1 50]] [yield [\$stamp2 \$i]]]]"

fn test_a_run_that_is_no_native_build_compiles_no_impure_def() {
	caps_set_all()
	effects_trace_disable()
	// the row's mode: the native tier on, neither a built executable nor a
	// training run
	assert !native_off && !native_aot && !native_train
	g_impure_compiles = 0
	got := eval_code('', jit_impure_prog, 'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '1325', got
	assert g_impure_compiles == 0, '${g_impure_compiles} impure defs were given a compiled tree in a run that runs none of them natively'
}

fn test_a_pure_def_still_compiles() {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', '[?def sq (\$x) [* \$x \$x]]\n[\$sum [?for [in \$i [\$range 1 10]] [yield [\$sq \$i]]]]',
		'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '385', got
}
