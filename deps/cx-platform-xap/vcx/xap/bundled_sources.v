module xap

import code

// cx-core-code#72 step 2 (cx-platform-xap#16, RULED: STREAM-1): this
// repository registers its own bundled stdlib source under the resolver
// name the front door's deps.cxd row declares, so `code` answers
// it from here, before any embedded copy, and stops `$embed_file`-ing
// it by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
fn xap_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/xap', $embed_file('../../stdlib/xap.cx')) or {
			panic(err)
		}
	}
}
