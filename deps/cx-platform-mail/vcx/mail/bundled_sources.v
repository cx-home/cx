module mail

import code

// cx-core-code#72 step 2 (cx-platform-mail#6, RULED: STREAM-1): this
// repository registers its own bundled stdlib sources under the resolver
// names the front door's deps.cxd row declares, so `code` answers
// them from here, before any embedded copy, and stops `$embed_file`-ing
// them by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
// cx-stdlib/sasl is NOT registered here: it is a Ring-1 module the cli profile
// (no -d cx_platform, which never compiles this module) answers too, so its
// source stays embedded in cx-core-code beside its V dispatch (stdlib_sasl.v).
fn mail_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/imap', $embed_file('../../stdlib/imap.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/smtp', $embed_file('../../stdlib/smtp.cx')) or {
			panic(err)
		}
	}
}
