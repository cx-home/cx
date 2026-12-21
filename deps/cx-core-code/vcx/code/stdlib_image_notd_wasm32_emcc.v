module code

import cx
import math
import stbi

// stdlib_image_notd_wasm32_emcc.v — native primitives backing the cx-stdlib/image module
// (spec/03-approved/stdlib/image.md; cx-home/cx-core-code#112, split from
// cx-private#1909; RULED: STREAM-1). Image derivatives from an uploaded byte
// string, pure, no I/O: info reads a header, derive decodes, applies the
// EXIF orientation, crops and resizes, and encodes — all in one native pass,
// so the pixels never become a CX value (a 50 MP RGBA frame is 200 MB of
// octets; as a bytes image it would be twice that). psnr compares two
// encoded images, the conformance corpus's golden measure.
//
// Codecs: V's stbi (stb_image, stb_image_write, stb_image_resize2) decodes
// JPEG (baseline and progressive), PNG, GIF (the first frame) and BMP, and
// encodes PNG and JPEG (baseline); libwebp (vendored, WEBP-1 = (a):
// stdlib_image_webp_notd_wasm32_emcc.v) decodes and encodes WebP (image.md §1).
//
// Memory (image.md §4): the header is read first and a frame over the pixel
// ceiling (max-pixels, default 64 MP, never above 268,435,456 = 16384²) is
// refused before a byte is decoded — the decompression-bomb guard. Peak memory
// of a derive is the input, one decoded frame (w·h·channels), at most one
// transformed frame, and the output.

const image_err_malformed = 'cx-err:CXER7400'
const image_err_unsupported = 'cx-err:CXER7401'
const image_err_too_large = 'cx-err:CXER7402'
const image_err_invalid = 'cx-err:CXER7403'

const image_default_max_pixels = i64(64_000_000)
const image_ceiling_pixels = i64(268_435_456)
const image_default_quality = 85

fn C.stbi_info_from_memory(buffer &u8, len i32, x &int, y &int, comp &int) i32
fn C.stbi_write_png_to_func(func voidptr, context voidptr, w i32, h i32, comp i32, data voidptr, stride_in_bytes i32) i32
fn C.stbir_resize(input &u8, iw int, ih int, istride int, output &u8, ow int, oh int, ostride int, layout int, datatype int, edge int, filter int) voidptr
fn C.stbi_write_jpg_to_func(func voidptr, context voidptr, x i32, y i32, comp i32, data voidptr, quality i32) i32

// ImageFrame is a decoded frame the native pass owns: row-major, `channels`
// octets per pixel (1 grey, 2 grey+alpha, 3 RGB, 4 RGBA).
struct ImageFrame {
mut:
	width    int
	height   int
	channels int
	pix      []u8
	owned    &u8 = unsafe { nil } // the codec buffer pix reads, when it reads one
	webp     bool // owned came from libwebp (WebPFree), else from stb
}

struct ImageSink {
mut:
	buf []u8
}

fn image_sink_write(ctx voidptr, data voidptr, size int) {
	mut s := unsafe { &ImageSink(ctx) }
	if size > 0 {
		unsafe { s.buf.push_many(data, size) }
	}
}

// image_format names the container by its magic bytes; '' when unknown.
fn image_format(b []u8) string {
	if b.len >= 8 && b[0] == 0x89 && b[1] == `P` && b[2] == `N` && b[3] == `G` {
		return 'png'
	}
	if b.len >= 3 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff {
		return 'jpeg'
	}
	if b.len >= 6 && b[0] == `G` && b[1] == `I` && b[2] == `F` && b[3] == `8` {
		return 'gif'
	}
	if b.len >= 2 && b[0] == `B` && b[1] == `M` {
		return 'bmp'
	}
	if b.len >= 12 && b[0] == `R` && b[1] == `I` && b[2] == `F` && b[3] == `F` && b[8] == `W`
		&& b[9] == `E` && b[10] == `B` && b[11] == `P` {
		return 'webp'
	}
	return ''
}

// image_exif_orientation reads a JPEG's EXIF Orientation (tag 0x0112 of IFD0
// in the APP1 "Exif" segment), 1..8; 1 when absent or unreadable. Other
// containers carry none the module reads (image.md §3.2).
fn image_exif_orientation(b []u8) int {
	f := image_format(b)
	if f == 'png' {
		return image_png_exif_orientation(b)
	}
	if f == 'webp' {
		return image_webp_exif_orientation(b)
	}
	if f != 'jpeg' {
		return 1
	}
	mut i := 2
	for i + 4 <= b.len {
		if b[i] != 0xff {
			return 1
		}
		marker := b[i + 1]
		if marker == 0xd8 || (marker >= 0xd0 && marker <= 0xd7) || marker == 0x01 {
			i += 2
			continue
		}
		if marker == 0xda || marker == 0xd9 {
			return 1
		}
		seg_len := (int(b[i + 2]) << 8) | int(b[i + 3])
		if seg_len < 2 || i + 2 + seg_len > b.len {
			return 1
		}
		if marker == 0xe1 && seg_len >= 16 {
			s := i + 4
			if b[s] == `E` && b[s + 1] == `x` && b[s + 2] == `i` && b[s + 3] == `f` && b[s + 4] == 0
				&& b[s + 5] == 0 {
				return image_tiff_orientation(b[s + 6..i + 2 + seg_len])
			}
		}
		i += 2 + seg_len
	}
	return 1
}

// image_png_exif_orientation: a PNG's eXIf chunk (a TIFF header, PNG 1.5),
// read before the first IDAT as the extension requires; 1 when none.
fn image_png_exif_orientation(b []u8) int {
	mut i := 8
	for i + 12 <= b.len {
		n := int((u32(b[i]) << 24) | (u32(b[i + 1]) << 16) | (u32(b[i + 2]) << 8) | u32(b[i + 3]))
		if n < 0 || i + 12 + n > b.len {
			return 1
		}
		t := b[i + 4..i + 8].bytestr()
		if t == 'eXIf' {
			return image_tiff_orientation(b[i + 8..i + 8 + n])
		}
		if t == 'IDAT' || t == 'IEND' {
			return 1
		}
		i += 12 + n
	}
	return 1
}

// image_webp_exif_orientation: a WebP's EXIF chunk (an extended-format file's
// TIFF header, with or without the JPEG-style "Exif\0\0" prefix some writers
// leave); 1 when none.
fn image_webp_exif_orientation(b []u8) int {
	mut i := 12
	for i + 8 <= b.len {
		n := int(u32(b[i + 4]) | (u32(b[i + 5]) << 8) | (u32(b[i + 6]) << 16) | (u32(b[i + 7]) << 24))
		if n < 0 || i + 8 + n > b.len {
			return 1
		}
		if b[i] == `E` && b[i + 1] == `X` && b[i + 2] == `I` && b[i + 3] == `F` {
			mut t := b[i + 8..i + 8 + n]
			if t.len >= 6 && t[0] == `E` && t[1] == `x` && t[2] == `i` && t[3] == `f` && t[4] == 0
				&& t[5] == 0 {
				t = t[6..]
			}
			return image_tiff_orientation(t)
		}
		i += 8 + n + (n & 1)
	}
	return 1
}

fn image_tiff_orientation(t []u8) int {
	if t.len < 8 {
		return 1
	}
	le := t[0] == `I` && t[1] == `I`
	if !le && !(t[0] == `M` && t[1] == `M`) {
		return 1
	}
	u16_at := fn [t, le] (o int) int {
		if o + 2 > t.len {
			return -1
		}
		return if le { int(t[o]) | (int(t[o + 1]) << 8) } else { (int(t[o]) << 8) | int(t[o + 1]) }
	}
	u32_at := fn [t, le] (o int) i64 {
		if o + 4 > t.len {
			return -1
		}
		return if le {
			i64(t[o]) | (i64(t[o + 1]) << 8) | (i64(t[o + 2]) << 16) | (i64(t[o + 3]) << 24)
		} else {
			(i64(t[o]) << 24) | (i64(t[o + 1]) << 16) | (i64(t[o + 2]) << 8) | i64(t[o + 3])
		}
	}
	if u16_at(2) != 42 {
		return 1
	}
	ifd := u32_at(4)
	if ifd < 8 || ifd + 2 > t.len {
		return 1
	}
	n := u16_at(int(ifd))
	for k in 0 .. n {
		e := int(ifd) + 2 + k * 12
		if e + 12 > t.len {
			return 1
		}
		if u16_at(e) == 0x0112 {
			v := u16_at(e + 8)
			return if v >= 1 && v <= 8 { v } else { 1 }
		}
	}
	return 1
}

// image_header: the format, the stored width/height/channels, after the
// magic and the pixel ceiling are checked — nothing is decoded.
fn image_header(b []u8, max_pixels i64) !(string, int, int, int) {
	f := image_format(b)
	if f == '' {
		return error('${image_err_unsupported}|image: the bytes are not JPEG, PNG, GIF, BMP or WebP')
	}
	if f == 'webp' {
		ww, wh, alpha, _ := webp_features(b) or {
			return error('${image_err_malformed}|image: the webp header does not read')
		}
		if i64(ww) * i64(wh) > max_pixels {
			return error('${image_err_too_large}|image: ${ww}x${wh} is ${i64(ww) * i64(wh)} pixels, over the ceiling of ${max_pixels}')
		}
		wc := if alpha { 4 } else { 3 }
		return f, ww, wh, wc
	}
	w, h := image_dims(b, f) or {
		return error('${image_err_malformed}|image: the ${f} header does not read')
	}
	if i64(w) * i64(h) > max_pixels {
		return error('${image_err_too_large}|image: ${w}x${h} is ${i64(w) * i64(h)} pixels, over the ceiling of ${max_pixels}')
	}
	// stb's own header reader, for the channel count (and as a second reading
	// of the header: a container it cannot open is malformed). Its sides are
	// not used: it answers a top-down BMP's height negative, and refuses a
	// header whose frame it would not allocate.
	mut sw := 0
	mut sh := 0
	mut c := 0
	if C.stbi_info_from_memory(b.data, i32(b.len), &sw, &sh, &c) == 0 || c < 1 || c > 4 {
		return error('${image_err_malformed}|image: the ${f} header does not read')
	}
	return f, w, h, c
}

// image_dims reads the stored width and height from the container's own
// header, the one place the pixel ceiling is judged (image.md §4): PNG's IHDR,
// GIF's logical screen, BMP's DIB header (a top-down BMP's negative height
// taken as its magnitude), JPEG's first SOFn frame header.
fn image_dims(b []u8, f string) ?(int, int) {
	img_be16 := fn [b] (o int) int {
		return (int(b[o]) << 8) | int(b[o + 1])
	}
	img_le16 := fn [b] (o int) int {
		return int(b[o]) | (int(b[o + 1]) << 8)
	}
	img_le32 := fn [b] (o int) i64 {
		return i64(u32(b[o]) | (u32(b[o + 1]) << 8) | (u32(b[o + 2]) << 16) | (u32(b[o + 3]) << 24))
	}
	match f {
		'png' {
			if b.len < 24 || b[12] != `I` || b[13] != `H` || b[14] != `D` || b[15] != `R` {
				return none
			}
			w := (i64(b[16]) << 24) | (i64(b[17]) << 16) | (i64(b[18]) << 8) | i64(b[19])
			h := (i64(b[20]) << 24) | (i64(b[21]) << 16) | (i64(b[22]) << 8) | i64(b[23])
			if w <= 0 || h <= 0 || w > 0x7fffffff || h > 0x7fffffff {
				return none
			}
			return int(w), int(h)
		}
		'gif' {
			if b.len < 10 {
				return none
			}
			w := img_le16(6)
			h := img_le16(8)
			if w <= 0 || h <= 0 {
				return none
			}
			return w, h
		}
		'bmp' {
			if b.len < 26 {
				return none
			}
			hsz := img_le32(14)
			if hsz == 12 {
				w := img_le16(18)
				h := img_le16(20)
				if w <= 0 || h <= 0 {
					return none
				}
				return w, h
			}
			w := i64(i32(u32(img_le32(18))))
			mut h := i64(i32(u32(img_le32(22))))
			if h < 0 {
				h = -h
			}
			if w <= 0 || h <= 0 {
				return none
			}
			return int(w), int(h)
		}
		'jpeg' {
			mut i := 2
			for i + 9 < b.len {
				if b[i] != 0xff {
					return none
				}
				m := b[i + 1]
				if m == 0xff {
					i++
					continue
				}
				if m == 0xd8 || m == 0x01 || (m >= 0xd0 && m <= 0xd7) {
					i += 2
					continue
				}
				if m == 0xd9 || m == 0xda {
					return none
				}
				seg := img_be16(i + 2)
				if m >= 0xc0 && m <= 0xcf && m != 0xc4 && m != 0xc8 && m != 0xcc {
					h := img_be16(i + 5)
					w := img_be16(i + 7)
					if w <= 0 || h <= 0 {
						return none
					}
					return w, h
				}
				if seg < 2 {
					return none
				}
				i += 2 + seg
			}
			return none
		}
		else {
			return none
		}
	}
}

fn image_decode(b []u8, max_pixels i64) !ImageFrame {
	f, _, _, _ := image_header(b, max_pixels)!
	if f == 'webp' {
		fr := webp_decode(b)!
		o := image_exif_orientation(b)
		if o <= 1 {
			return fr
		}
		up := image_orient(fr, o)
		image_release(fr)
		return up
	}
	img := stbi.load_from_memory(b.data, b.len, desired_channels: 0) or {
		return error('${image_err_malformed}|image: the ${f} data does not decode')
	}
	n := img.width * img.height * img.nr_channels
	// The frame reads stb's buffer in place (no second copy of the largest
	// allocation); image_release frees it once nothing reads it.
	fr := ImageFrame{
		width:    img.width
		height:   img.height
		channels: img.nr_channels
		pix:      unsafe { img.data.vbytes(n) }
		owned:    img.data
	}
	o := image_exif_orientation(b)
	if o <= 1 {
		return fr
	}
	up := image_orient(fr, o)
	image_release(fr)
	return up
}

// image_release frees the stb buffer a decoded frame reads, once.
fn image_release(fr ImageFrame) {
	if !isnil(fr.owned) {
		if fr.webp {
			C.WebPFree(fr.owned)
		} else {
			C.stbi_image_free(fr.owned)
		}
	}
}

// image_orient applies an EXIF orientation (1..8) so the frame reads upright.
fn image_orient(fr ImageFrame, o int) ImageFrame {
	if o <= 1 || o > 8 {
		return fr
	}
	w := fr.width
	h := fr.height
	c := fr.channels
	swap := o >= 5
	ow := if swap { h } else { w }
	oh := if swap { w } else { h }
	mut out := []u8{len: fr.pix.len}
	for y in 0 .. oh {
		for x in 0 .. ow {
			mut sx := 0
			mut sy := 0
			match o {
				2 { sx, sy = w - 1 - x, y }
				3 { sx, sy = w - 1 - x, h - 1 - y }
				4 { sx, sy = x, h - 1 - y }
				5 { sx, sy = y, x }
				6 { sx, sy = y, h - 1 - x }
				7 { sx, sy = w - 1 - y, h - 1 - x }
				else { sx, sy = w - 1 - y, x }
			}
			so := (sy * w + sx) * c
			do := (y * ow + x) * c
			for k in 0 .. c {
				out[do + k] = fr.pix[so + k]
			}
		}
	}
	return ImageFrame{
		width:    ow
		height:   oh
		channels: c
		pix:      out
	}
}

fn image_crop(fr ImageFrame, x int, y int, w int, h int) !ImageFrame {
	if x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > fr.width || y + h > fr.height {
		return error('${image_err_invalid}|image: crop ${x},${y} ${w}x${h} is outside the ${fr.width}x${fr.height} frame')
	}
	c := fr.channels
	mut out := []u8{len: w * h * c}
	for row in 0 .. h {
		so := ((y + row) * fr.width + x) * c
		unsafe { vmemcpy(&out[row * w * c], &fr.pix[so], w * c) }
	}
	return ImageFrame{
		width:    w
		height:   h
		channels: c
		pix:      out
	}
}

// image_filters: a resize op's filter= values and stb_image_resize2's
// stbir_filter numbers (image.md §3.3). default is stb's own choice per axis:
// Mitchell-Netravali (B = C = 1/3) when the side shrinks, Catmull-Rom when it
// grows.
const image_filters = {
	'default':      0
	'box':          1
	'triangle':     2
	'b-spline':     3
	'catmull-rom':  4
	'mitchell':     5
	'point':        6
}

fn image_resize(fr ImageFrame, w int, h int, filter int, max_pixels i64) !ImageFrame {
	if w <= 0 || h <= 0 {
		return error('${image_err_invalid}|image: resize to ${w}x${h}')
	}
	if i64(w) * i64(h) > max_pixels {
		return error('${image_err_too_large}|image: resize to ${w}x${h} is over the ceiling of ${max_pixels} pixels')
	}
	if w == fr.width && h == fr.height {
		return fr
	}
	mut out := []u8{len: w * h * fr.channels}
	// layout = the channel count (STBIR_1CHANNEL 1, 2CHANNEL 2, RGB 3, RGBA 4:
	// alpha not premultiplied, so colour is weighted by it), STBIR_TYPE_UINT8,
	// STBIR_EDGE_CLAMP.
	if isnil(C.stbir_resize(fr.pix.data, fr.width, fr.height, 0, out.data, w, h, 0, fr.channels,
		0, 0, filter)) {
		return error('${image_err_invalid}|image: resize to ${w}x${h} failed')
	}
	return ImageFrame{
		width:    w
		height:   h
		channels: fr.channels
		pix:      out
	}
}

// image_fit: a resize op's target box read with its fit (image.md §3.3).
// fill: exactly width x height; contain: the largest size inside the box
// keeping the aspect; cover: the smallest size covering the box keeping the
// aspect, then centre-cropped to it. A missing side keeps the aspect.
fn image_fit(fr ImageFrame, bw int, bh int, fit string, filter int, max_pixels i64) !ImageFrame {
	if bw <= 0 && bh <= 0 {
		return error('${image_err_invalid}|image: resize names neither width nor height')
	}
	sw := f64(fr.width)
	sh := f64(fr.height)
	if bw <= 0 || bh <= 0 {
		w := if bw > 0 { bw } else { int(math.max(1.0, math.round(sw * f64(bh) / sh))) }
		h := if bh > 0 { bh } else { int(math.max(1.0, math.round(sh * f64(bw) / sw))) }
		return image_resize(fr, w, h, filter, max_pixels)
	}
	match fit {
		'fill' {
			return image_resize(fr, bw, bh, filter, max_pixels)
		}
		'contain' {
			s := math.min(f64(bw) / sw, f64(bh) / sh)
			w := int(math.max(1.0, math.round(sw * s)))
			h := int(math.max(1.0, math.round(sh * s)))
			return image_resize(fr, w, h, filter, max_pixels)
		}
		'cover' {
			s := math.max(f64(bw) / sw, f64(bh) / sh)
			w := int(math.max(f64(bw), math.round(sw * s)))
			h := int(math.max(f64(bh), math.round(sh * s)))
			r := image_resize(fr, w, h, filter, max_pixels)!
			return image_crop(r, (w - bw) / 2, (h - bh) / 2, bw, bh)
		}
		else {
			return error('${image_err_invalid}|image: fit=${fit} is not fill, contain or cover')
		}
	}
}

// image_flatten drops an alpha channel onto white (JPEG has no alpha).
fn image_flatten(fr ImageFrame) ImageFrame {
	if fr.channels != 2 && fr.channels != 4 {
		return fr
	}
	cc := fr.channels - 1
	n := fr.width * fr.height
	mut out := []u8{len: n * cc}
	for i in 0 .. n {
		a := int(fr.pix[i * fr.channels + cc])
		for k in 0 .. cc {
			v := int(fr.pix[i * fr.channels + k])
			out[i * cc + k] = u8((v * a + 255 * (255 - a) + 127) / 255)
		}
	}
	return ImageFrame{
		width:    fr.width
		height:   fr.height
		channels: cc
		pix:      out
	}
}

fn image_encode(fr ImageFrame, format string, quality int, lossless bool) ![]u8 {
	mut sink := &ImageSink{}
	match format {
		'png' {
			if C.stbi_write_png_to_func(voidptr(image_sink_write), voidptr(sink), fr.width,
				fr.height, fr.channels, fr.pix.data, fr.width * fr.channels) == 0 {
				return error('${image_err_invalid}|image: the PNG encoder failed')
			}
		}
		'jpeg' {
			if quality < 1 || quality > 100 {
				return error('${image_err_invalid}|image: quality=${quality} is outside 1..100')
			}
			flat := image_flatten(fr)
			if C.stbi_write_jpg_to_func(voidptr(image_sink_write), voidptr(sink), flat.width,
				flat.height, flat.channels, flat.pix.data, quality) == 0 {
				return error('${image_err_invalid}|image: the JPEG encoder failed')
			}
		}
		'webp' {
			return webp_encode(fr, quality, lossless)
		}
		else {
			return error('${image_err_invalid}|image: format=${format} is not png, jpeg or webp')
		}
	}
	return sink.buf
}

fn image_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return mk_err(image_err_malformed, 'image: ${msg}')
}

fn image_attr_str(el cx.Element, name string, d string) string {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return d
}

fn image_attr_int(el cx.Element, name string, d i64) !i64 {
	for a in el.attrs {
		if a.name == name {
			s := cx.scalar_value_str_public(a.value).trim_space()
			if s == '' || !s.bytes().all(it.is_digit() || it == `-`) {
				return error('${image_err_invalid}|image: ${el.name} ${name}=${s} is not an integer')
			}
			return s.i64()
		}
	}
	return d
}

fn image_max_pixels(spec cx.Element) !i64 {
	m := image_attr_int(spec, 'max-pixels', image_default_max_pixels)!
	if m <= 0 || m > image_ceiling_pixels {
		return error('${image_err_invalid}|image: max-pixels=${m} is outside 1..${image_ceiling_pixels}')
	}
	return m
}

// image_derive: decode → orient → the spec's ops in document order → encode.
fn image_derive(b []u8, spec cx.Element) ![]u8 {
	if spec.name != 'derive' {
		return error('${image_err_invalid}|image: the spec is [${spec.name}], not [derive …]')
	}
	max_pixels := image_max_pixels(spec)!
	mut fr := image_decode(b, max_pixels)!
	decoded := fr
	defer {
		image_release(decoded)
	}
	for it in spec.items {
		if !it.is_element() {
			continue
		}
		op := *it.element()
		match op.name {
			'crop' {
				x := image_attr_int(op, 'x', 0)!
				y := image_attr_int(op, 'y', 0)!
				w := image_attr_int(op, 'width', -1)!
				h := image_attr_int(op, 'height', -1)!
				fr = image_crop(fr, int(x), int(y), int(w), int(h))!
			}
			'resize' {
				w := image_attr_int(op, 'width', 0)!
				h := image_attr_int(op, 'height', 0)!
				fname := image_attr_str(op, 'filter', 'default')
				filter := image_filters[fname] or {
					return error('${image_err_invalid}|image: filter=${fname} is not one of ${image_filters.keys().join(', ')}')
				}
				fr = image_fit(fr, int(w), int(h), image_attr_str(op, 'fit', 'contain'),
					filter, max_pixels)!
			}
			else {
				return error('${image_err_invalid}|image: [${op.name}] is not an operation (crop, resize)')
			}
		}
	}
	format := image_attr_str(spec, 'format', 'png')
	q := image_attr_int(spec, 'quality', image_default_quality)!
	ll := image_attr_str(spec, 'lossless', 'false')
	lossless := match ll {
		'true' { true }
		'false' { false }
		else { return error('${image_err_invalid}|image: lossless=${ll} is not true or false') }
	}
	out := image_encode(fr, format, int(q), lossless)!
	return out
}

fn image_info(b []u8) !cx.Node {
	// info judges the hard ceiling only (no frame over it is ever decoded);
	// its refusal names the header's size.
	f, w, h, c := image_header(b, image_ceiling_pixels)!
	o := image_exif_orientation(b)
	ow := if o >= 5 { h } else { w }
	oh := if o >= 5 { w } else { h }
	return cx.mk_element(cx.Element{
		name:  'image'
		attrs: [bus_attr('format', f), bus_attr_int('width', ow), bus_attr_int('height', oh),
			bus_attr_int('channels', c), bus_attr_int('orientation', o)]
	})
}

// image_psnr: the peak signal-to-noise ratio of b against a, in dB over every
// channel octet of both decoded upright at a common channel count (4 when
// either has alpha, else 3); identical frames answer 100.0, the cap.
fn image_psnr(a []u8, b []u8) !f64 {
	fa := image_decode(a, image_ceiling_pixels)!
	defer {
		image_release(fa)
	}
	fb := image_decode(b, image_ceiling_pixels)!
	defer {
		image_release(fb)
	}
	if fa.width != fb.width || fa.height != fb.height {
		return error('${image_err_invalid}|image: psnr of ${fa.width}x${fa.height} against ${fb.width}x${fb.height}')
	}
	c := if fa.channels == 2 || fa.channels == 4 || fb.channels == 2 || fb.channels == 4 {
		4
	} else {
		3
	}
	pa := image_widen(fa, c)
	pb := image_widen(fb, c)
	mut se := f64(0)
	for i in 0 .. pa.len {
		d := f64(int(pa[i]) - int(pb[i]))
		se += d * d
	}
	mse := se / f64(pa.len)
	if mse == 0 {
		return 100.0
	}
	return math.min(100.0, 10.0 * math.log10(255.0 * 255.0 / mse))
}

// image_widen: the frame's octets at c channels (grey replicated, opaque alpha).
fn image_widen(fr ImageFrame, c int) []u8 {
	n := fr.width * fr.height
	mut out := []u8{len: n * c}
	for i in 0 .. n {
		s := i * fr.channels
		mut rgba := [u8(0), 0, 0, 255]
		match fr.channels {
			1 {
				rgba = [fr.pix[s], fr.pix[s], fr.pix[s], u8(255)]
			}
			2 {
				rgba = [fr.pix[s], fr.pix[s], fr.pix[s], fr.pix[s + 1]]
			}
			3 {
				rgba = [fr.pix[s], fr.pix[s + 1], fr.pix[s + 2], u8(255)]
			}
			else {
				rgba = [fr.pix[s], fr.pix[s + 1], fr.pix[s + 2], fr.pix[s + 3]]
			}
		}
		for k in 0 .. c {
			out[i * c + k] = rgba[k]
		}
	}
	return out
}

fn image_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'image-info' {
			if args.len != 1 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			return image_info(b) or { image_err_node(err) }
		}
		'image-derive' {
			if args.len != 2 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			spec := element_for_node_accessor(args[1]) or {
				return mk_err(image_err_invalid, 'image: derive takes a [derive …] element as its second operand')
			}
			out := image_derive(b, spec) or { return image_err_node(err) }
			return bytes_node(out)
		}
		'image-psnr' {
			if args.len != 2 {
				return none
			}
			a := arg_bytes(args[0]) or { return none }
			b := arg_bytes(args[1]) or { return none }
			v := image_psnr(a, b) or { return image_err_node(err) }
			return cx.mk_scalar_node(cx.ScalarNode{
				data_type: .decimal_type
				value:     cx.sv_string('${math.round(v * 100.0) / 100.0:.2f}')
			})
		}
		else {
			return none
		}
	}
}
