// cx_webp.c — the one libwebp call cx-stdlib/image makes through the advanced
// encoding API (cx-home/cx-core-code#112; included by
// stdlib_image_webp_notd_wasm32_emcc.v after libwebp's headers). The simple
// API's WebPEncodeLossless* leaves exact = 0, so the encoder may rewrite the
// colour under a fully transparent pixel; a derive that asks for lossless gets
// every octet back (exact = 1). Lossy keeps the simple API's defaults.
#include <stdlib.h>
#include <string.h>

static size_t cx_webp_encode(const uint8_t* pix, int w, int h, int channels,
                             int lossless, float quality, uint8_t** out) {
  WebPConfig config;
  WebPPicture pic;
  WebPMemoryWriter wrt;
  int ok;
  *out = NULL;
  if (!WebPConfigInit(&config) || !WebPPictureInit(&pic)) return 0;
  if (lossless) {
    config.lossless = 1;
    config.exact = 1;
  } else {
    config.quality = quality;
  }
  if (!WebPValidateConfig(&config)) return 0;
  pic.use_argb = lossless ? 1 : 0;
  pic.width = w;
  pic.height = h;
  ok = channels == 4 ? WebPPictureImportRGBA(&pic, pix, w * 4)
                     : WebPPictureImportRGB(&pic, pix, w * 3);
  if (!ok) {
    WebPPictureFree(&pic);
    return 0;
  }
  WebPMemoryWriterInit(&wrt);
  pic.writer = WebPMemoryWrite;
  pic.custom_ptr = &wrt;
  ok = WebPEncode(&config, &pic);
  WebPPictureFree(&pic);
  if (!ok) {
    WebPMemoryWriterClear(&wrt);
    return 0;
  }
  *out = wrt.mem;
  return wrt.size;
}
