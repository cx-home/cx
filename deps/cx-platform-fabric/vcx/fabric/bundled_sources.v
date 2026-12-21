module fabric

import code

// cx-core-code#72 step 2 (cx-platform-fabric#3, RULED: STREAM-1): this
// repository registers its own bundled stdlib source under the resolver
// name the front door's deps.cxd row declares, so `code` answers
// it from here, before any embedded copy, and stops `$embed_file`-ing
// it by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
fn fabric_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/fabric', $embed_file('../../stdlib/fabric.cx')) or {
			panic(err)
		}
	}
}

// init — fabric's own init(), in a file every profile compiles: the bundled
// source registers everywhere (the wasm bundle has no -d cx_platform), and
// the CLI verb registers under the platform profile only; no composer orders
// this (RS-18/D33b), and D73a gives a product's verb table entries no other
// hook.
fn init() {
	fabric_register_bundled_sources()
	// In the link kit (-d cx_kit) the composer's kit fill registers it (xap
	// ring2_kit_cli_extras): an executable `cx build` links runs its program,
	// never a verb, and links none of the fabric server (cx-private#2008).
	$if cx_platform ? {
		$if !cx_kit ? {
			fabric_cli_verbs_register()
		}
	}
}
