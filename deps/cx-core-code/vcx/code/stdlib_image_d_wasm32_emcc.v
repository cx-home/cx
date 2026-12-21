module code

import cx

// stdlib_image_d_wasm32_emcc.v — cx-stdlib/image in the wasm build
// (spec/03-approved/stdlib/image.md §6; cx-home/cx-core-code#112): the codecs
// (stb_image's object and the vendored libwebp) are native C the emcc link
// does not carry, so every image- primitive refuses CXER7401 by name there.
fn image_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if name in ['image-info', 'image-derive', 'image-psnr'] {
		return mk_err('cx-err:CXER7401', 'image: the image codecs are not in the wasm build')
	}
	return none
}
