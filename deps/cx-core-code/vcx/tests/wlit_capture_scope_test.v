module main

import os
import testenv

// wlit_capture_scope_test.v — https://github.com/cx-home/cx-platform-flow/issues/45 (cx-platform-flow's corpus case
// flow-185: a [?fn] bound in a [?let] answers an element literal with an attribute, and a child of that literal calls a
// sibling [?fn] of the same [?let] — `[= $scan [?fn ($n) … [scan skeleton=$n [$count-in $doc …]]]]`).
//
// The literal is a .wlit node of the [?fn]'s compiled tree. Since cx-private#2101 (3efd91337), exec_wlit evaluates a
// literal whose def's scope is not the env's root in that def's own scope (wlit_eval_scoped): a root frame on the
// defining scope and its closure table. A lambda's captures were not bound there, and the sibling [?fn] is a capture
// of the lambda, not a binding of its defining scope, so the call answered
//
//   [err code=cx-err:CXER0136 message='E_NO_CALLABLE: no callable "g"']
//
// on the compiled tree, where the walker (CX_COMPILED_DEFS=0) answers the row. Red on every cx from core e5e66659
// (11-28) to d3f5784bb; last right on core 80b50db. Now wlit_eval_scoped binds the lambda's captures first, as the
// walker's call env does (build_param_call_env_record).
//
// The bar: the compiled tree and the JIT answer the walker's answer for each program.

// the issue's minimal shape
const wcs_min = '[?let [= \$g [?fn (\$d) 1]] [= \$s [?fn (\$n) [scan a=\$n [\$g \$n]]]] [probe [\$s "x"]]]
'

// flow-185's shape: a nested [?let] in the [?fn], the literal's attribute and its call's argument read let names,
// the [?fn] called from a comprehension
const wcs_nested = '[?let [= \$count-in [?fn (\$doc \$text) [row n=[\$count \$doc//step] t=\$text]]]
[= \$scan [?fn (\$n) [?let
   [= \$sk [flow [step] [step]]]
   [scan skeleton=\$n [\$count-in \$sk [\$concat "s-" \$n]]]]]]
  [probe [?splice [?to-sequence [?for [in \$n ("a", "b")] [yield [\$scan \$n]]]]]
         [control [\$count-in [flow [step]] "c"]]]]
'

// a captured value (not a callable) read by a call inside the literal, beside a captured [?fn]
const wcs_value = '[?let [= \$pre "p-"] [= \$tag [?fn (\$x) [\$concat \$pre \$x]]]
[= \$mk [?fn (\$n) [item id=\$n [label [\$tag \$n]] [raw [\$concat \$pre "raw"]]]]]
  [out [\$mk "1"] [\$mk "2"]]]
'

// design-flow45a's probe twolevel (STREAMS/state/measure/pflow45/design-probe/)
const wcs_twolevel = '[?let [= \$g [?fn (\$d) 1]] [= \$mid [?fn (\$n) [m a=\$n [\$g \$n]]]] [= \$s [?fn (\$n) [scan a=\$n [\$mid \$n]]]] [probe [\$s "x"]]]
'

// design-flow45a's probe attrcall (STREAMS/state/measure/pflow45/design-probe/)
const wcs_attrcall = '[?let [= \$g [?fn (\$d) 1]] [= \$s [?fn (\$n) [scan a=[\$g \$n] "t"]]] [probe [\$s "x"]]]
'

// design-flow45a's probe factory (STREAMS/state/measure/pflow45/design-probe/)
const wcs_factory = '[?let [= \$g [?fn (\$d) 1]] [= \$mk [?fn (\$p) [?fn (\$n) [item a=\$n b=\$p [\$g \$n]]]]] [= \$s [\$mk "q"]] [probe [\$s "x"]]]
'

// design-flow45a's probe passed (STREAMS/state/measure/pflow45/design-probe/)
const wcs_passed = '[?let [= \$g [?fn (\$d) 1]] [= \$s [?fn (\$n) [scan a=\$n [\$g \$n]]]] [= \$ap [?fn (\$f \$v) [\$f \$v]]] [probe [\$ap \$s "x"] [?splice [?to-sequence [?for [in \$v ("a", "b")] [yield [\$s \$v]]]]]]]
'

// design-flow45a's probe r_escape: the [?fn] is called outside the [?let] that bound its sibling — only a capture of
// the sibling reaches it (red on every build since 11-27, before cx-private#2101 too)
const wcs_escape = '[?let [= \$mk [?fn (\$p) [?let [= \$g [?fn (\$d) 1]] [?fn (\$n) [scan a=\$n [\$g \$n]]]]]] [= \$s [\$mk "q"]] [probe [\$s "x"]]]
'

fn wcs_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-wlit-capture-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'min.cx'), wcs_min) or { panic(err) }
	os.write_file(os.join_path(dir, 'nested.cx'), wcs_nested) or { panic(err) }
	os.write_file(os.join_path(dir, 'value.cx'), wcs_value) or { panic(err) }
	os.write_file(os.join_path(dir, 'twolevel.cx'), wcs_twolevel) or { panic(err) }
	os.write_file(os.join_path(dir, 'attrcall.cx'), wcs_attrcall) or { panic(err) }
	os.write_file(os.join_path(dir, 'factory.cx'), wcs_factory) or { panic(err) }
	os.write_file(os.join_path(dir, 'passed.cx'), wcs_passed) or { panic(err) }
	os.write_file(os.join_path(dir, 'escape.cx'), wcs_escape) or { panic(err) }
	return dir
}

// wcs_cx: the program NAME run by cx under ENVS, its output
fn wcs_cx(dir string, envs string, name string) string {
	cx := testenv.cx_bin()
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${envs} ${os.quoted_path(cx)} ${name}.cx')
	assert r.exit_code == 0, '${name} (${envs}): exits ${r.exit_code}: ${r.output}'
	return r.output
}

fn wcs_tiers(name string, want []string) {
	dir := wcs_dir(name)
	defer {
		os.rmdir_all(dir) or {}
	}
	w := wcs_cx(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', name)
	for s in want {
		assert w.contains(s), 'walker: ${w}'
	}
	c := wcs_cx(dir, 'CX_NATIVE=0', name)
	assert c == w, '${name}: the compiled tree answers ${c}, the walker ${w}'
	j := wcs_cx(dir, 'CX_NATIVE=sync', name)
	assert j == w, '${name}: the JIT answers ${j}, the walker ${w}'
}

fn test_a_lambdas_literal_calls_a_let_bound_lambda() {
	wcs_tiers('min', ['[probe [scan a=x 1]]'])
}

fn test_flow_185s_shape_a_nested_let_and_a_comprehension() {
	wcs_tiers('nested', ['[scan skeleton=a [row n=2 t=s-a]]', '[scan skeleton=b [row n=2 t=s-b]]',
		'[control [row n=1 t=c]]'])
}

fn test_a_captured_value_read_by_a_call_in_the_literal() {
	wcs_tiers('value', ['[item id=\'1\' [label p-1] [raw p-raw]]', '[item id=\'2\' [label p-2] [raw p-raw]]'])
}

// a lambda's literal calls a lambda whose own literal calls a third (two levels of captures)
fn test_a_captured_lambda_whose_literal_calls_another_captured_lambda() {
	wcs_tiers('twolevel', ['[probe [scan a=x [m a=x 1]]]'])
}

// the call sits in the literal's attribute, not a child
fn test_a_call_in_the_literals_attribute() {
	wcs_tiers('attrcall', ['[probe [scan a=1 t]]'])
}

// a lambda a factory lambda made: its captures are the factory's parameter and the factory's capture
fn test_a_lambda_made_by_a_factory_lambda() {
	wcs_tiers('factory', ['[probe [item a=x b=q 1]]'])
}

// the lambda passed as a value and called through another lambda, and from a comprehension
fn test_a_lambda_passed_to_another_lambda() {
	wcs_tiers('passed', ['[probe [scan a=x 1] [scan a=a 1] [scan a=b 1]]'])
}

// the lambda escapes the [?let] that bound the [?fn] its literal calls
fn test_a_lambda_called_outside_the_let_that_bound_its_callee() {
	wcs_tiers('escape', ['[probe [scan a=x 1]]'])
}
