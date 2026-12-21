module xsp

import code

// cx-core-code#72 step 2 (cx-platform-xsp#1, RULED: STREAM-1): this
// repository registers its own bundled stdlib sources under the resolver
// names the front door's deps.cxd row declares, so `code` answers
// them from here, before any embedded copy, and stops `$embed_file`-ing
// them by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
// cx-stdlib/xsp is NOT registered here: it is a Ring-1 module the cli profile
// answers too, so its source stays embedded in cx-core-code beside its V
// dispatch (stdlib_xsp.v).
fn init() {
	xsp_register_bundled_sources()
}

fn xsp_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/xsp-auth', $embed_file('../../stdlib/xsp-auth.cx')) or {
			panic(err)
		}
	}
}
