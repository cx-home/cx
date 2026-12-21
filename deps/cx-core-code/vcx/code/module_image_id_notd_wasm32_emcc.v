module code

// module_image_id_notd_wasm32_emcc.c.v — the content identity of the image
// whose bytes hold a bundled module's text (cx_image_id.c,
// https://github.com/cx-home/cx-core-code/issues/456): what
// module_bundled_digest keys a kept digest by, so that a digest is read back
// only by a binary of the very bytes it was taken in.

#include "@DIR/cx_image_id.c"

fn C.cx_image_id(p voidptr, out &u8, cap int) int

// module_image_id answers the hex identity of the image holding P, or '' when
// that image carries none.
fn module_image_id(p voidptr) string {
	mut buf := [64]u8{}
	n := C.cx_image_id(p, &buf[0], 64)
	if n <= 0 || n > 64 {
		return ''
	}
	return unsafe { buf[..n] }.hex()
}
