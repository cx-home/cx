module code

import cx

// cx_stdlib_module_key_test.v — https://github.com/cx-home/cx-core-code/issues/306:
// a check that asks "is this alias cx-stdlib/cx's?" reads the module's
// resolver key (Module.name), never its TEXT (Module.source, the synthesized
// codec surface). Each test loads `[?lib 'cx-stdlib/cx' as=…]` and asks one of
// the checks: FreeNameWalk.call_head (capture_all), compiled_lambda_capture
// (bind_snapshot), cx_prefix_is_stdlib, compiled_member_ok. lambda_closure
// reads the same cx_stdlib_alias as FreeNameWalk and compiled_lambda_capture,
// and the native gen_call_d arm the same rule as compiled_member_ok
// (cx_stdlib_module and cx_member_frame_free).

fn csk_env(alias string) MatchEnv {
	prog := cx.parse_program("[?lib 'cx-stdlib/cx' as=${alias}]\n:ok") or { panic(err) }
	mut env := new_env()
	eval(prog.body, mut env) or { panic(err) }
	return env
}

fn test_the_alias_module_is_named_by_its_key_and_its_text_is_not_the_key() {
	mut env := csk_env('k')
	mut st := unsafe { env.state }
	m := st.module_alias_get('k') or { panic('no alias k') }
	assert m.name == 'cx-stdlib/cx'
	assert m.source != 'cx-stdlib/cx', 'Module.source is the module text'
}

// site fn_capture.v FreeNameWalk.call_head
fn test_free_name_walk_captures_all_for_an_aliased_cx_stdlib_member() {
	env := csk_env('k')
	mut w := FreeNameWalk{
		state: env.state
	}
	w.call_head('k:select')
	assert w.capture_all, 'a [?fn] naming k:select (cx-stdlib/cx) captures the whole frame'
}

// site compiled_def.v compiled_lambda_capture
fn test_compiled_lambda_capture_snapshots_the_frame_for_an_aliased_cx_stdlib_member() {
	mut env := csk_env('k')
	env.bind_set('csk_other', cx.mk_int(7))
	cd := &CompiledDef{
		refs: ['k:select']
	}
	got := compiled_lambda_capture(cd, []string{}, env)
	assert 'csk_other' in got, 'a k:select reference takes the whole frame (bind_snapshot): ${got.keys()}'
}

// site compiled_def.v cx_prefix_is_stdlib
fn test_cx_prefix_is_stdlib_when_the_cx_alias_is_cx_stdlib_cx() {
	env := csk_env('cx')
	assert cx_prefix_is_stdlib(env.state), "[?lib 'cx-stdlib/cx' as=cx] keeps the cx: fast path"
}

// site compiled_def.v compiled_member_ok (and native gen_call_d, the same rule)
fn test_compiled_member_ok_refuses_a_frame_reading_cx_stdlib_member() {
	env := csk_env('k')
	assert !compiled_member_ok('k:select', env), 'k:select reads its caller frame'
	assert compiled_member_ok('k:parse', env), 'k:parse reads no frame'
}
