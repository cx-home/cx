# `cx-stdlib/image` — image derivatives from an uploaded byte string

```cx
[module-meta name=image ring=1 tier=A status=current]
```

**Status:** Current — created for cx-home/cx-core-code#112 (split from
cx-private#1909): "nothing turns an uploaded image into the sizes and formats
a social product serves". A Ring-1 module of cx-core-code, pure, under
STREAM-1; WebP through a vendored libwebp by the owner's ruling WEBP-1 = (a)
(2026-10-12).

Normative reference for the `cx-stdlib/image` sub-package.

---

## §1. Scope

`cx-stdlib/image` makes derivatives of an image: the avatar, the thumbnail,
the photo-post sizes. It decodes JPEG (baseline and progressive), PNG, GIF
(the first frame), BMP and WebP (lossy, lossless, with alpha, and the first
frame of an animation); turns the frame upright by its EXIF orientation;
crops; resizes with a stated filter; and encodes PNG, JPEG or WebP. It is pure
and takes no capability: its operand is the image's bytes, read first with
`[$io:read-file-bytes]` (which carries the `read` grant) or taken from a
multipart upload (`cx-stdlib/mime`). It does not draw, composite, convert
colour profiles, or encode animation. The pixels never become a CX value: one
`derive` is one native pass from bytes to bytes.

Codecs: stb_image / stb_image_write / stb_image_resize2 (V's `stbi`) for
JPEG, PNG, GIF, BMP and every resize; libwebp 1.6.0 (Google, BSD-3-Clause;
`third_party/libwebp/` with its `LICENSE` and `PATENTS`, pinned by the
`[vendored]` row of this repository's `deps.cxd`) for WebP. The wasm build
carries neither and refuses every verb `CXER7401`.

## §2. Orientation and metadata

A frame is turned upright by its EXIF `Orientation` (tag `0x0112` of IFD0,
values 1–8) before any operation: a JPEG's APP1 `Exif` segment, a PNG's `eXIf`
chunk (read before the first `IDAT`), a WebP's `EXIF` chunk (with or without
a leading `Exif\0\0`). An orientation of 5–8 swaps the sides. A container with
none, or an orientation outside 1–8, is 1. Every derivative is written with no
metadata block at all — no EXIF, no XMP, no ICC profile, no text chunk — so a
derivative never carries the uploader's camera, location or timestamps, and
its orientation is 1.

## §3. Verbs

| Verb | Answers |
|---|---|
| `[$image:info IMG]` | `[image format= width= height= channels= orientation=]` from the header alone: the container (`png`, `jpeg`, `gif`, `bmp`, `webp`), the size it reads upright, the stored channel count (1 grey, 2 grey + alpha, 3 RGB, 4 RGBA) and the EXIF orientation. Nothing is decoded. |
| `[$image:derive IMG SPEC]` | the encoded bytes of the derivative SPEC describes (§3.1) |
| `[$image:psnr A B]` | the peak signal-to-noise ratio of B against A in dB, a `decimal` with two places: both decoded upright, compared over every channel octet at a common channel count (4 when either has alpha, else 3; grey replicated, alpha opaque); `100.00` for identical frames, the cap |

`IMG`, `A`, `B` are `bytes` (a string is read as its UTF-8 bytes).

### §3.1 The derive spec

```
[derive format=png|jpeg|webp quality=1..100 lossless=true|false max-pixels=N
  [crop x= y= width= height=]
  [resize width= height= fit=contain|cover|fill filter=default|box|triangle|b-spline|catmull-rom|mitchell|point]
  …]
```

The image is decoded and turned upright (§2), then each child operation is
applied in document order, then the frame is encoded.

- `format` — `png` (the default), `jpeg` or `webp`. JPEG has no alpha: an
  alpha channel is flattened onto white first. WebP has no grey mode: a grey
  frame is widened to RGB (RGBA with alpha) first.
- `quality` — JPEG and lossy WebP, 1–100, default 85.
- `lossless` — WebP only, default `false`. `true` encodes losslessly and
  exactly: every octet comes back, the colour under a fully transparent pixel
  too (libwebp's `exact`); `quality` is then not read.
- `max-pixels` — the pixel ceiling for this derive (§4), 1 to 268,435,456,
  default 64,000,000.
- `[crop x= y= width= height=]` — the window at (x, y), default (0, 0) and the
  rest of the frame; a window not wholly inside the frame refuses.
- `[resize width= height= fit= filter=]` — with one side, the other keeps the
  aspect. With both, `fit` decides: `contain` (the default) the largest size
  inside the box keeping the aspect; `cover` the smallest size covering the
  box keeping the aspect, centre-cropped to the box; `fill` exactly the box.
  `filter` is the resampling kernel: `default` is Mitchell–Netravali
  (B = C = 1/3) on a side that shrinks and Catmull–Rom on a side that grows;
  `box`, `triangle` (bilinear), `b-spline` (cubic B-spline), `catmull-rom`,
  `mitchell` and `point` (nearest sample) name one kernel for both sides.
  Colour is resampled weighted by alpha (alpha not premultiplied), edges
  clamped.

```cx
[?lib 'cx-stdlib/image']
[?lib 'cx-stdlib/io']
[?let [= $upload [$io:read-file-bytes 'photo.jpg']]
  ([$image:derive $upload [derive format=webp quality=80 [resize width=1080]]],
   [$image:derive $upload [derive format=jpeg [resize width=128 height=128 fit=cover]]])]
```

## §4. Memory

The header is read first, and a frame whose stored width × height is over the
ceiling is refused before a byte of it is decoded — the decompression-bomb
guard: a 74-byte PNG claiming 100000 × 100000 costs nothing. `info` judges the
hard ceiling, 268,435,456 pixels (16384²); `derive` its `max-pixels`, and the
output of each `resize` against the same ceiling. Peak memory of a derive is
the input, one decoded frame (w · h · channels octets; PNG's inflate holds a
second, filtered copy while it decodes), at most one transformed frame, and
the output. Measured on a 50.3 MP (8192 × 6144) RGB input resized to 1024
wide (cx-home/cx-core-code#112): JPEG → JPEG 249 MB peak RSS in 0.83 s, PNG →
WebP 399 MB in 0.42 s, against a 151 MB decoded frame.

## §5. Purity

Every verb is `pure`: the same bytes and spec answer the same bytes, and no
verb reads a file, the clock or the network. The encoders are deterministic.

## §6. Errors

This module's band is **`CXER7400–CXER7409`** (governance.md §9.6), a
ten-block beside `cx-stdlib/pdf`'s `CXER7200–7209`.

| Condition | Error |
|---|---|
| A supported container that does not decode: a header that does not read, truncated or corrupt data, an animation whose first frame does not decode | `CXER7400` `E_IMAGE_MALFORMED` |
| Bytes that are no supported container (not JPEG, PNG, GIF, BMP or WebP), and every verb in the wasm build | `CXER7401` `E_IMAGE_UNSUPPORTED` |
| A frame or a resize output over the pixel ceiling (§4) | `CXER7402` `E_IMAGE_TOO_LARGE` |
| A spec or operand the module cannot read: a spec that is not `[derive …]`, an unknown operation, `fit`, `filter`, `format` or `lossless` value, a quality outside 1–100, a non-integer side, a crop outside the frame, a resize naming no side, `psnr` of two sizes | `CXER7403` `E_IMAGE_INVALID` |

7404–7409 are reserved.

## §7. Conformance

`conformance/stdlib/image.cxd`: the fn-doc examples verbatim, decode of each
format against generated goldens (PSNR 100.00 for exact codecs, a bound for
lossy ones), EXIF orientation 3 / 6 / 8 (JPEG) and 6 (PNG `eXIf`, WebP
`EXIF`), metadata stripping, crop, every fit and filter, WebP lossy, exact
lossless and the first frame of an animation, and a refusal for every row of
§6.

## §8. Storing and serving derivatives

A derivative is stored by its content and served from a URL that names it,
so a CDN (or any HTTP cache) in front may keep it for a year without asking
again. Nothing beyond this module, `cx-platform/store` and an HTTP service is
needed:

1. `[$image:derive UPLOAD SPEC]` makes the bytes (§3.1); the encoders are
   deterministic, so one upload and one spec are always the same bytes.
2. `[$store:put-blob STORE BYTES]` stores them under the hash of their raw
   octets (store.md §6.1, the opaque-document pair): the key is
   `sha2-256:<hex>`, the same on every node, and a changed derivative is a
   new key, never an overwrite.
3. The service answers `GET /media/<hex>.<ext>` (`webp`, `jpg`, `png`) with
   `[$store:get-blob STORE KEY]`'s bytes, byte-exact, and the headers
   `Content-Type` (the format's media type), `ETag: "<hex>"` and
   `Cache-Control: public, max-age=31536000, immutable`. Since the URL is the
   content, nothing behind it can change: `immutable` is literally true. A
   request carrying `If-None-Match: "<hex>"` is `304` with no body; a hash the
   store does not hold, or the wrong extension for it, is `404`.

The front door's scenario `examples/platform/together/image-store-http/`
(cx-home/cx, graded by `verify-examples`) runs this end to end on loopback:
an inline PNG upload, a WebP avatar and a cover-cropped JPEG thumbnail
stored by `put-blob`, each URL served with the three headers, the ETag equal
to the SHA-256 of the bytes on the wire, `304` on revalidation, `404` on an
unknown hash.
