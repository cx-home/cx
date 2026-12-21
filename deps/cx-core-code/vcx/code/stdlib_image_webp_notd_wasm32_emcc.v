module code

// stdlib_image_webp_notd_wasm32_emcc.v — WebP for cx-stdlib/image
// (spec/03-approved/stdlib/image.md §1; cx-home/cx-core-code#112; owner ruling
// WEBP-1 = (a), 2026-10-12T22:23:57Z): decode (lossy, lossless, alpha, the
// first frame of an animation) and encode (lossy at a quality, or lossless)
// through libwebp, vendored at third_party/libwebp (Google, BSD-3-Clause:
// third_party/libwebp/LICENSE and PATENTS beside the source; release 1.6.0,
// commit 4fa21912338357f89e4fd51cf2368325b59e9bd9, pinned in deps.cxd's
// [vendored] row). Vendored: src/{dec,demux,dsp,enc,utils,webp} and sharpyuv/
// as released, unmodified; src/mux, the examples, imageio and the build files
// are not taken. Each source file is one #flag object below: V compiles a
// listed .o from the .c beside it into its object cache (as it does stbi.o),
// so no build rule outside V is needed. libwebp is not in the wasm build
// (stdlib_image_d_wasm32_emcc.v refuses the module there).

#flag -I @DIR/../../third_party/libwebp
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_cpu.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_csp.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_dsp.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_gamma.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_neon.o
#flag @DIR/../../third_party/libwebp/sharpyuv/sharpyuv_sse2.o
#flag @DIR/../../third_party/libwebp/src/dec/alpha_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/buffer_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/frame_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/idec_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/io_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/quant_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/tree_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/vp8_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/vp8l_dec.o
#flag @DIR/../../third_party/libwebp/src/dec/webp_dec.o
#flag @DIR/../../third_party/libwebp/src/demux/anim_decode.o
#flag @DIR/../../third_party/libwebp/src/demux/demux.o
#flag @DIR/../../third_party/libwebp/src/dsp/alpha_processing.o
#flag @DIR/../../third_party/libwebp/src/dsp/alpha_processing_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/alpha_processing_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/alpha_processing_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/alpha_processing_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/cost.o
#flag @DIR/../../third_party/libwebp/src/dsp/cost_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/cost_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/cost_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/cost_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/cpu.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_clip_tables.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/dec_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/enc_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/filters.o
#flag @DIR/../../third_party/libwebp/src/dsp/filters_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/filters_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/filters_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/filters_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_avx2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_avx2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_enc_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/lossless_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/rescaler_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/ssim.o
#flag @DIR/../../third_party/libwebp/src/dsp/ssim_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling_msa.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/upsampling_sse41.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv_mips32.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv_mips_dsp_r2.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv_neon.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv_sse2.o
#flag @DIR/../../third_party/libwebp/src/dsp/yuv_sse41.o
#flag @DIR/../../third_party/libwebp/src/enc/alpha_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/analysis_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/backward_references_cost_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/backward_references_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/config_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/cost_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/filter_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/frame_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/histogram_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/iterator_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/near_lossless_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/picture_csp_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/picture_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/picture_psnr_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/picture_rescale_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/picture_tools_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/predictor_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/quant_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/syntax_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/token_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/tree_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/vp8l_enc.o
#flag @DIR/../../third_party/libwebp/src/enc/webp_enc.o
#flag @DIR/../../third_party/libwebp/src/utils/bit_reader_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/bit_writer_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/color_cache_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/filters_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/huffman_encode_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/huffman_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/palette.o
#flag @DIR/../../third_party/libwebp/src/utils/quant_levels_dec_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/quant_levels_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/random_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/rescaler_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/thread_utils.o
#flag @DIR/../../third_party/libwebp/src/utils/utils.o
#include "src/webp/decode.h"
#include "src/webp/encode.h"
#include "src/webp/demux.h"
#include "cx_webp.c"

@[typedef]
struct C.WebPBitstreamFeatures {
mut:
	width         int
	height        int
	has_alpha     int
	has_animation int
	format        int
}

@[typedef]
struct C.WebPData {
mut:
	bytes &u8
	size  usize
}

@[typedef]
struct C.WebPAnimDecoderOptions {
mut:
	color_mode  int
	use_threads int
}

@[typedef]
struct C.WebPAnimDecoder {}

fn C.WebPGetFeatures(data &u8, size usize, features &C.WebPBitstreamFeatures) int
fn C.WebPDecodeRGBA(data &u8, size usize, w &int, h &int) &u8
fn C.WebPDecodeRGB(data &u8, size usize, w &int, h &int) &u8
fn C.WebPFree(ptr voidptr)
fn C.cx_webp_encode(pix &u8, w int, h int, channels int, lossless int, quality f32, output &&u8) usize
fn C.WebPAnimDecoderOptionsInit(opts &C.WebPAnimDecoderOptions) int
fn C.WebPAnimDecoderNew(data &C.WebPData, opts &C.WebPAnimDecoderOptions) &C.WebPAnimDecoder
fn C.WebPAnimDecoderGetNext(dec &C.WebPAnimDecoder, buf &&u8, timestamp &int) int
fn C.WebPAnimDecoderDelete(dec &C.WebPAnimDecoder)

// webp_mode_rgba is libwebp's MODE_RGBA (WEBP_CSP_MODE).
const webp_mode_rgba = 1

// webp_features: the header's canvas size, alpha and animation flags — read
// from the RIFF chunks only, nothing decoded (the pixel ceiling's reading).
fn webp_features(b []u8) ?(int, int, bool, bool) {
	mut f := C.WebPBitstreamFeatures{}
	if C.WebPGetFeatures(b.data, usize(b.len), &f) != 0 || f.width <= 0 || f.height <= 0 {
		return none
	}
	return f.width, f.height, f.has_alpha != 0, f.has_animation != 0
}

// webp_decode: the frame (the first frame of an animation, composed on its
// canvas), RGBA when the bitstream carries alpha (or is animated), else RGB.
// The caller has judged the ceiling on webp_features' canvas.
fn webp_decode(b []u8) !ImageFrame {
	w, h, alpha, anim := webp_features(b) or {
		return error('${image_err_malformed}|image: the webp header does not read')
	}
	if anim {
		data := C.WebPData{
			bytes: b.data
			size:  usize(b.len)
		}
		mut opts := C.WebPAnimDecoderOptions{}
		if C.WebPAnimDecoderOptionsInit(&opts) == 0 {
			return error('${image_err_malformed}|image: the webp animation decoder did not start')
		}
		opts.color_mode = webp_mode_rgba
		opts.use_threads = 0
		dec := C.WebPAnimDecoderNew(&data, &opts)
		if isnil(dec) {
			return error('${image_err_malformed}|image: the webp animation does not decode')
		}
		defer {
			C.WebPAnimDecoderDelete(dec)
		}
		mut buf := &u8(unsafe { nil })
		mut ts := 0
		if C.WebPAnimDecoderGetNext(dec, &buf, &ts) == 0 || isnil(buf) {
			return error('${image_err_malformed}|image: the webp animation\'s first frame does not decode')
		}
		// The canvas buffer belongs to the decoder: copied out before it goes.
		return ImageFrame{
			width:    w
			height:   h
			channels: 4
			pix:      unsafe { buf.vbytes(w * h * 4) }.clone()
		}
	}
	mut dw := 0
	mut dh := 0
	c := if alpha { 4 } else { 3 }
	p := if alpha {
		C.WebPDecodeRGBA(b.data, usize(b.len), &dw, &dh)
	} else {
		C.WebPDecodeRGB(b.data, usize(b.len), &dw, &dh)
	}
	if isnil(p) || dw != w || dh != h {
		if !isnil(p) {
			C.WebPFree(p)
		}
		return error('${image_err_malformed}|image: the webp data does not decode')
	}
	return ImageFrame{
		width:    w
		height:   h
		channels: c
		pix:      unsafe { p.vbytes(w * h * c) }
		owned:    p
		webp:     true
	}
}

// webp_encode: lossy at quality 1..100, or lossless (the quality is then not
// read: every octet comes back, the colour under a transparent pixel too —
// cx_webp.c's exact = 1); grey frames are widened to RGB / RGBA first (WebP has no grey mode).
fn webp_encode(fr ImageFrame, quality int, lossless bool) ![]u8 {
	c := if fr.channels == 2 || fr.channels == 4 { 4 } else { 3 }
	pix := if fr.channels == c { fr.pix } else { image_widen(fr, c) }
	if !lossless && (quality < 1 || quality > 100) {
		return error('${image_err_invalid}|image: quality=${quality} is outside 1..100')
	}
	mut out := &u8(unsafe { nil })
	n := C.cx_webp_encode(pix.data, fr.width, fr.height, c, if lossless { 1 } else { 0 },
		f32(quality), &out)
	if n == 0 || isnil(out) {
		return error('${image_err_invalid}|image: the WebP encoder failed')
	}
	res := unsafe { out.vbytes(int(n)) }.clone()
	C.WebPFree(out)
	return res
}
