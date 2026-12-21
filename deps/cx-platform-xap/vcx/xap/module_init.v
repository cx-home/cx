module xap

import cxnet

// module_init.v — xap's init(), the one that switches the Ring-2 packs on
// (#651/#516 I3, seam G; RULED: RS-24, D31a). V runs every imported module's
// init() before main / the libcx constructor, and an importer's only after
// the init() of every module it imports — so by the time this runs, code's
// init() has made the Ring-1 registry live (code/ring_registry.v) and the
// residue's init() (vcx/platform/platform_init.v) has seeded its globals.
// Importing `xap` — the cx CLI's cmd module, libcx's build root, any
// full-engine binding or test — is therefore what composes the platform: an
// artifact that does NOT import xap gets a Ring-0/1 evaluator whose ring-2
// verb names fall through to the not-in-subset refusal — the §4 profile
// behavior, by construction.
//
// Order matters the way it did in the residue's init() before the split:
// every global is seeded once, before any thread, then the pack dispatchers
// register into the Ring-1 registry.
fn init() {
	xap_register_bundled_sources()
	// The listener/dispatch/SSE globals live in cxnet's
	// services_listener_notd_wasm32_emcc.v — their init crosses into the
	// per-variant fn so the wasm build (which excludes that file and its
	// globals) compiles (#329; the wasm variant is a no-op). xap pins net.
	cxnet.services_listener_init_globals()
	// The application host's own SSE/render/push/pump globals
	// (stdlib_xap_serve_notd_wasm32_emcc.v).
	xap_serve_init_globals()
	// Wire every Ring-2 pack dispatcher into the Ring-1 registry
	// (ring2_register.v, the composer).
	ring2_register_all()
}
