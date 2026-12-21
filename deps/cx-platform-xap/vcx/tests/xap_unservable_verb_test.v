module main

import os
import testenv

// `:unservable-verb` — a route may only OFFER a verb something can serve
// (#1162, RULED: AD-10 letter a).
//
// Behaviour travels with a feature as `<feature>.cx` exporting `apply`, and
// DISPATCH IS BY FEATURE NAME (market §1.2). So a qualified verb is servable
// exactly when a module of that feature name sits beside the specs.
//
// AT THE SURFACE, NOT AT INSTANTIATE. §4.3's refinement contract admits ADD
// of new verbs as one of its four operations, so an instance may still
// DECLARE one — refusing there would delete a normative capability rather
// than close the reported gap. What may not happen is a surface OFFERING a
// verb nothing can serve, because that is the point where the declaration
// becomes a route a caller can actually reach.

fn usv_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cx-1162-${name}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.write_file(os.join_path(d, 'base.feature.cxd'), "[feature name=base version='1' [summary 'Base.']
 [nouns [noun name=thing [field name=id type=text]]]
 [verbs [verb name=create effect=act [intent [do :create [id]]] [writes thing]]]
 [requirements [requirement kind=functional as=user traces=create [want 'x'] [so 'y']]]]
") or { panic(err) }
	os.write_file(os.join_path(d, 'demo.xap.cxd'), '[xap name=demo version=\'1\' [features [feature name=base]]]\n') or {
		panic(err)
	}
	return d
}

fn usv_surface(dir string, body string) {
	os.write_file(os.join_path(dir, 'demo.surface.cxd'), '[surface name=demo xap=demo\n  ${body}]\n') or {
		panic(err)
	}
}

fn usv_run(dir string) (int, string) {
	r := os.execute('${testenv.cx_bin()} xap check-surface ${dir}')
	return r.exit_code, r.output.trim_space()
}

// The reported defect: an instance ADDS a verb, the surface offers it, and
// the refinement contract has no slot for code — so nothing can serve it.
// Before this, it composed, admitted at the PEP, and failed first as an
// `apply` that could not dispatch, at runtime, in the adopter's deployment.
fn test_offered_verb_with_no_module_is_refused() {
	d := usv_dir('unservable')
	defer { os.rmdir_all(d) or {} }
	usv_surface(d, "[route path=/things [offer verb='base/create']]")
	rc, out := usv_run(d)
	assert rc == 1, 'an unservable offer must exit 1, got ${rc}: ${out}'
	assert out.contains('ok=false'), out
	assert out.contains(':unservable-verb'), out
	assert out.contains('base/create'), 'the refusal must name the verb: ${out}'
}

// The other half of the report, which the same rule catches for free: an
// instance RENAMED `derived` is served by nothing when the only module
// present is `base.cx`, because dispatch is by feature NAME.
fn test_renamed_instance_with_only_the_base_module_is_refused() {
	d := usv_dir('renamed')
	defer { os.rmdir_all(d) or {} }
	os.write_file(os.join_path(d, 'base.cx'), '[?def apply scope=public (\$verb \$intent \$store) \$verb]\n') or {
		panic(err)
	}
	usv_surface(d, "[route path=/things [offer verb='base/create'] [offer verb='derived/archive']]")
	rc, out := usv_run(d)
	assert rc == 1, out
	assert out.contains('derived/archive'), 'the renamed instance is served by nothing: ${out}'
	assert !out.contains('base/create'), 'base IS servable and must not be reported: ${out}'
}

// The negative half. With the module present the offer is servable and the
// check stays silent — without this, a rule that refused EVERY offer would
// look correct in both tests above.
fn test_offered_verb_with_its_module_present_is_clean() {
	d := usv_dir('servable')
	defer { os.rmdir_all(d) or {} }
	os.write_file(os.join_path(d, 'base.cx'), '[?def apply scope=public (\$verb \$intent \$store) \$verb]\n') or {
		panic(err)
	}
	usv_surface(d, "[route path=/things [offer verb='base/create']]")
	rc, out := usv_run(d)
	assert rc == 0, 'a servable offer must exit 0: ${out}'
	assert out.contains('ok=true'), out
	assert !out.contains(':unservable-verb'), out
}

// §4.3 admits ADD of new verbs; the refusal belongs at the surface, not at
// instantiation. A surface that offers nothing is silent no matter what an
// instance declares — pinned so the check cannot drift back to the layer it
// was first (wrongly) built at.
fn test_a_surface_that_offers_nothing_is_silent() {
	d := usv_dir('nooffers')
	defer { os.rmdir_all(d) or {} }
	usv_surface(d, '[route path=/things]')
	rc, out := usv_run(d)
	assert rc == 0, 'no offers means nothing to serve: ${out}'
	assert out.contains('ok=true'), out
}
