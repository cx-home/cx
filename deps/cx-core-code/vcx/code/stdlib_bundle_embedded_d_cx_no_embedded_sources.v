module code

// stdlib_bundle_embedded_d_cx_no_embedded_sources.v — the link kit's image
// (`make cli-kit`, -d cx_no_embedded_sources; cx-private#2008) embeds no
// module source. An executable `cx build` makes from it carries its program's
// import closure in its payload (cmd/build_verb.v), each bundled module under
// bundled_payload_key, and this lookup answers from there: a module outside
// the closure has no source here, and none is needed, since the closure is
// computed from the same [?lib] forms the loader resolves. A product built
// into the image registers no source of its own here either (its
// bundled_sources.v is compiled out under the same define), so the payload's
// bundled names are the image's bundled names.

fn embedded_stdlib_source(name string) ?string {
	return g_bundled_modules[bundled_payload_key(name)] or { return none }
}

// payload_bundled_names answers the resolver names of the bundled modules the
// payload carries, in key order.
fn payload_bundled_names() []string {
	mut names := g_bundled_modules.keys().filter(it.starts_with('bundled:')).map(it.all_after('bundled:'))
	names.sort()
	return names
}
