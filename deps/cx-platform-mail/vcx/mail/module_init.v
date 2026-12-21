module mail

import code

// module_init.v — cx-platform-mail's own init() (RULED: D71a, RS-19, RS-18, D76c).
//
// V runs an imported module's init() first, so code's init() has made the
// builtin-dispatch registry live before this runs, and every init() runs
// before any evaluation. The order is the pre-D71a chain order — smtp, then
// imap — which stdlib_builtin_families() reads back; the registry is keyed by
// family, so the order changes no dispatch.
// sasl is not registered here: it is Ring 1 and pure, so its dispatch is the
// core's (cx-private vcx/code/stdlib_sasl.v, RULED: D76c), and the two halves
// below reach it through `import code`.
//
// The wire halves' registrars (stdlib_{smtp,imap}_wire_register.v and
// iter_walks_mail_register.v) are NOT called here: xap's composer calls them
// in its two-phase order (RS-18), because the Ring-2 chains' relative order
// spans products.
fn init() {
	mail_register_bundled_sources()
	// cx-private#2008: the families belong to the mail pack. In the link kit
	// (-d cx_kit) they register with mail's first composer line
	// (smtp_wire_ring2_register), so an executable whose program calls no
	// mail native links no mail code.
	$if !cx_kit ? {
		code.ring2_pack_begin('mail')
		mail_families_register()
		code.ring2_pack_end()
	}
}

// mail_families_register installs the smtp and imap families (RULED: D71a).
pub fn mail_families_register() {
	smtp_stdlib_register()
	imap_stdlib_register()
}
