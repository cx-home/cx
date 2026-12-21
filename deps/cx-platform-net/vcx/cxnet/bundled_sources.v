module cxnet

import code

// cx-core-code#72 step 2 (cx-platform-net#8, RULED: STREAM-1): this
// repository registers its own bundled stdlib sources under the resolver
// names the front door's deps.cxd row declares, so `code` answers
// them from here, before any embedded copy, and stops `$embed_file`-ing
// them by a front-door-relative path (step 3 deletes those rows). Called
// from this module's init(); a refusal is a build defect, loud at start-up.
fn init() {
	cxnet_register_bundled_sources()
}

fn cxnet_register_bundled_sources() {
	// the link kit's image (-d cx_no_embedded_sources, cx-private#2008) embeds
	// no module source: an executable carries its closure's modules in its
	// payload, and V's one embed index would keep every embedded file while
	// any one $embed_file is reached
	$if !cx_no_embedded_sources ? {
		code.register_bundled_embed('cx-platform/net', $embed_file('../../stdlib/net.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/http', $embed_file('../../stdlib/http.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/ftp', $embed_file('../../stdlib/ftp.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/sftp', $embed_file('../../stdlib/sftp.cx')) or {
			panic(err)
		}
		code.register_bundled_embed('cx-platform/s3', $embed_file('../../stdlib/s3.cx')) or {
			panic(err)
		}
	}
}
