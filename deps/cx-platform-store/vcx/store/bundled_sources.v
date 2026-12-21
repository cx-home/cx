module store

import code

// cx-core-code#72 step 2 (cx-platform-store#9, RULED: STREAM-1): this
// repository registers its own bundled stdlib sources under the resolver
// names the front door's deps.cxd row declares, so `code` answers
// them from here, before any embedded copy, and stops `$embed_file`-ing
// them by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
// cx-stdlib/ft is NOT registered here: it is a Ring-1 module the cli profile
// (no -d cx_platform, which never compiles this module) answers too, so its
// source stays embedded in cx-core-code (stdlib_ft.v, D84a).
fn store_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/store', $embed_file('../../stdlib/store.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/journal', $embed_file('../../stdlib/journal.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/live', $embed_file('../../stdlib/live.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/audit', $embed_file('../../stdlib/audit.cx')) or {
			panic(err)
		}
	}
}
