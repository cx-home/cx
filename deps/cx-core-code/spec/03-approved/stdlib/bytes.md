# `cx-stdlib/bytes` — byte-level operations

```cx
[module-meta name=bytes ring=1 tier=A status=current
  [standard ref='RFC 4648' title='Base16/32/64']
  [standard ref='RFC 1952' title='gzip']
  [standard ref='RFC 8478' title='zstd']
  [standard ref='RFC 1951' title='DEFLATE']]
```

**Status:** Current

Normative reference for the `cx-stdlib/bytes` sub-package.

---

## §1. Scope

`cx-stdlib/bytes` operates on the CXDM `bytes` scalar kind. Capability groups:

- Inspection + slicing — length, indexing, slicing, search.
- Encoding — hex / base64 / base32.
- Compression — gzip / zstd / raw DEFLATE.
- Binary packing — fixed-width int / float pack and unpack.

Pure byte manipulation; no I/O. File and stream I/O lives in [`cx-stdlib/io`](io.md).

## §2. Representation

CXDM `bytes` is a sealed scalar: a length-prefixed byte buffer; length up to 2^32-1 bytes (4 GiB). All operations return new bytes values (immutable). Byte indices are 0-based. Slices use half-open ranges (`[start:end)`).

## §3. Public function surface

### §3.1. Inspection

```
[?def length              scope=public pure [returns int]  ($b::bytes) ...]
[?def at                  scope=public pure [returns int]  ($b::bytes $i::int) ...]
[?def octets            scope=public pure [returns [sequence int]] ($b::bytes) ...]
[?def is-empty            scope=public pure [returns bool] ($b::bytes) ...]
[?def equals              scope=public pure [returns bool] ($a::bytes $b::bytes) ...]
[?def constant-time-equals scope=public pure [returns bool] ($a::bytes $b::bytes) ...]
```

- `at(b, i)` — byte value 0–255. Raises `CXER2300 E_BYTES_INDEX_OUT_OF_RANGE` on out-of-bounds.
- `octets(b)` — every byte value, 0–255, as a sequence of ints in order (Python's `list(b)`): `[$bytes:octets [$bytes:from-string-utf8 'abc']]` is `(97, 98, 99)`, the empty value `()` (GAPS-1; case bytes-octets-and-star-count-gaps, bytes-doc-octets-gaps, gap-252).
- `constant-time-equals` — timing-attack-resistant equality. Different-length inputs return `false` via a fast path; the constant-time guarantee holds only over equal-length inputs (matches Python `hmac.compare_digest`).

### §3.2. Slicing and search

```
[?def slice         scope=public pure [returns bytes]            ($b::bytes $start::int $end::int) ...]
[?def head          scope=public pure [returns bytes]            ($b::bytes $n::int) ...]
[?def tail          scope=public pure [returns bytes]            ($b::bytes $n::int) ...]
[?def concat        scope=public pure [returns bytes]            ($parts::[sequence bytes]) ...]
[?def repeat        scope=public pure [returns bytes]            ($b::bytes $n::int) ...]
[?def find          scope=public pure [returns int]              ($haystack::bytes $needle::bytes) ...]
[?def contains      scope=public pure [returns bool]             ($haystack::bytes $needle::bytes) ...]
[?def starts-with   scope=public pure [returns bool]             ($b::bytes $prefix::bytes) ...]
[?def ends-with     scope=public pure [returns bool]             ($b::bytes $suffix::bytes) ...]
[?def split         scope=public pure [returns [sequence bytes]] ($b::bytes $sep::bytes) ...]
```

`find` returns -1 if not found. `concat` / `repeat` whose result would exceed 2^32-1 bytes raise `CXER2307 E_BYTES_LENGTH_EXCEEDED` before allocation.

### §3.3. Hex encoding

```
[?def to-hex        scope=public pure [returns string] ($b::bytes) ...]
[?def to-hex-upper  scope=public pure [returns string] ($b::bytes) ...]
[?def from-hex      scope=public pure [returns bytes]  ($s::string) ...]
```

`to-hex` is lowercase; `from-hex` accepts both cases and raises `CXER2301 E_BYTES_INVALID_HEX` on non-hex. An odd number of hex digits is not a byte string: `from-hex` refuses it with `CXER2301`, naming the count, rather than reading it as if a zero nibble preceded it (cx-private#1818 §8; cases: bytes-081-from-hex-odd-refused, bytes-082-from-hex-odd-edges).

### §3.4. Base64 encoding

```
[?def to-base64       scope=public pure [returns string] ($b::bytes) ...]
[?def to-base64-url   scope=public pure [returns string] ($b::bytes) ...]
[?def from-base64     scope=public pure [returns bytes]  ($s::string) ...]
[?def from-base64-url scope=public pure [returns bytes]  ($s::string) ...]
```

- `to-base64` — RFC 4648 §4 standard alphabet, padded.
- `to-base64-url` — RFC 4648 §5 URL-safe alphabet, unpadded.
- Both decoders auto-detect padded or unpadded input. Malformed input raises `CXER2302 E_BYTES_INVALID_BASE64`.

### §3.5. Base32 encoding

```
[?def to-base32   scope=public pure [returns string] ($b::bytes) ...]
[?def from-base32 scope=public pure [returns bytes]  ($s::string) ...]
```

RFC 4648 base32 (uppercase, padded).

### §3.5.1. Base58 encoding

```
[?def to-base58   scope=public pure [returns string] ($b::bytes) ...]
[?def from-base58 scope=public pure [returns bytes]  ($s::string) ...]
```

base58btc — the **Bitcoin alphabet** (`123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz`), the multibase `z`-prefixed encoding. Leading zero bytes encode as leading `1`s (round-trip preserved). `from-base58` returns `CXER2302` on a character outside the alphabet. This is the payload encoding for `did:key` (did.md) §2.1).

### §3.6. Compression

```
[?def gzip-compress            scope=public pure [returns bytes] ($input::bytes) ...]
[?def gzip-decompress          scope=public pure [returns bytes] ($input::bytes) ...]
[?def zstd-compress            scope=public pure [returns bytes] ($input::bytes) ...]
[?def zstd-decompress          scope=public pure [returns bytes] ($input::bytes) ...]
[?def zstd-compress-with-level scope=public pure [returns bytes] ($input::bytes $level::int) ...]
```

gzip — RFC 1952; default zlib level 6. zstd — RFC 8478; default level 3; `zstd-compress-with-level` accepts 1–22.

#### §3.6.1. Raw DEFLATE (RULED: 1402-b)

```
[?def deflate-raw scope=public pure [returns bytes] ($input::bytes) ...]
[?def inflate-raw scope=public pure [returns bytes] ($input::bytes $opts::map {}) ...]
```

RFC 1951 with **no zlib header, no gzip frame and no checksum**. It is here because the SAML HTTP-Redirect binding is defined over exactly this encoding ([saml.md](saml.md) §3.2) and because the inflater already exists in the runtime: hand-rolling a second one in CX was refused with the decision. `gzip-decompress` cannot read a `deflate-raw` stream and `inflate-raw` cannot read a gzip frame — a valid raw DEFLATE stream never begins with the gzip magic, so the two refuse each other's output rather than mis-reading it.

**`inflate-raw` is BOUNDED.** `opts.max-bytes` (a positive integer, **1 MiB** by default) caps the INFLATED length; a stream that inflates past it raises `CXER2307 E_BYTES_LENGTH_EXCEEDED` naming the bound. The bound is the **caller's**, never the sender's, because a compression ratio is not a size the sender gets to choose and the door this defends — an SSO endpoint — is unauthenticated by construction. The default has to be a real number rather than "unbounded": the caller who forgets to set one is exactly the caller the bound is for.

A stream that is not raw DEFLATE, or **trailing bytes after the stream**, raise `CXER2304 E_BYTES_DECOMPRESS_FAILED`. Malformed and over-the-bound are deliberately different codes: they are different sentences to an operator. An `opts.max-bytes` that is not a positive integer is an operand fault, as any other mistyped argument in this module is.

### §3.6.2. bzip2 — decompress only (RULED: 1088-a)

```
[?def bzip2-decompress scope=public pure [returns bytes] ($input::bytes $opts::map {}) ...]
```

**There is no `bzip2-compress`, and that is a decision rather than an
omission.** The runtime vendors a pure-V bzip2 whose emitter and reader agree
with each other, but this verb's value is reading what OTHER systems wrote, and
a compressor whose output has only ever been read back by its own decoder is a
claim this module has not earned. `bzip2-compress` arrives when a round trip
against the reference tool is measured, not before. No C library is linked and
no pin moves: the shipped binary carries its codecs.

**`bzip2-decompress` is BOUNDED**, exactly as `inflate-raw` is and for a
sharper reason — bzip2 is the format decompression bombs are written in.
`opts.max-bytes` (a positive integer, **16 MiB** by default) caps the
DECOMPRESSED length, and a stream past it raises `CXER2307
E_BYTES_LENGTH_EXCEEDED` naming **which** bound is in force, the default or the
caller's, so the knob is learned from the refusal. The default is 16 MiB rather
than `inflate-raw`'s 1 MiB because that bound defends an unauthenticated SSO
redirect, where a megabyte is already absurd, while this verb reads ordinary
archives.

The options key set of `inflate-raw` (§3.6.1) and `bzip2-decompress` (this section) is closed — `max-bytes` — and a key outside it is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `bytes-077`; RULED: GAPS-1).

**What the bound is NOT**, stated rather than implied: the decoder answers a
whole buffer, so the check happens after the allocation. It refuses the RESULT;
it does not cap the work. Capping the work needs a streaming decoder and is a
different deliverable.

The reader validates the `BZh` magic, the `1`–`9` block-size marker, every
block CRC, the stream CRC and the absence of trailing non-zero bits. A
truncated, corrupted or wrong-format stream therefore raises `CXER2304
E_BYTES_DECOMPRESS_FAILED` rather than answering a prefix of the data — which
is the failure a CRC exists to prevent.

### §3.7. Binary packing

```
[?def pack   scope=public pure [returns bytes]            ($format::string $values::[sequence any]) ...]
[?def unpack scope=public pure [returns [sequence any]]   ($format::string $b::bytes) ...]
```

The format string is struct-inspired but CX-owned (not Python-`struct`-compatible).

Byte-order prefixes (first char): `<` little-endian (default), `>` big-endian, `!` network (= big-endian), `=` native, `@` native byte order only — CX never inserts native struct-alignment padding.

Format chars:

| Char | Type | Bytes |
|---|---|---|
| `b` / `B` | signed / unsigned byte | 1 |
| `h` / `H` | signed / unsigned int16 | 2 |
| `i` / `I` | signed / unsigned int32 | 4 |
| `q` / `Q` | signed / unsigned int64 | 8 |
| `f` / `d` | float32 / float64 | 4 / 8 |
| `?` | 1-byte bool | 1 |
| `Ns` | fixed-length N-byte string | N |
| `x` | padding | 1 |

`Q` is the unsigned 64-bit field over its whole range, 0 … 2^64 − 1: `pack` takes an int ≥ 0 or a bigint up to 2^64 − 1 and refuses `CXER2306` a negative, wider or non-integer value rather than wrap it; `unpack` answers a value past 2^63 − 1 as the bigint it is and one below it as an int (`[$bytes:unpack ">Q" [$bytes:from-hex "FFFFFFFFFFFFFFFF"]]` is `(18446744073709551615::bigint)`), so a byte swap is a pack in one order and an unpack in the other at every width, as Python's struct `Q` (GAPS-1; case bytes-unsigned-64-field-gaps, bytes-unsigned-64-swap-and-range-gaps, gap-251).

A **repeat-to-end count** — `*` after one numeric format char, as Perl's and Ruby's unpack take it — is `unpack`'s: the field repeats over every byte the fixed fields leave, so `[$bytes:unpack 'B*' $b]` answers every octet and `'>BH*'` a byte then big-endian int16s to the end. Bytes left that are not a whole number of its fields refuse `CXER2306`; a `*` beside a count, on `s` or `x`, or twice in one format refuses `CXER2305`, and `pack` refuses a `*` (it writes the values it is given). An `unpack` refusal names `bytes/unpack`, a `pack` refusal `bytes/pack` (GAPS-1; case bytes-unpack-repeat-to-end-gaps, bytes-octets-and-star-count-gaps, gap-252).

Out-of-scope chars (`p`, `P`, `e`, native-`@`-alignment) raise `CXER2305 E_BYTES_PACK_FORMAT_INVALID`.

**A value outside its field is refused, never wrapped.** An integer field of width w bits holds −2^(w−1) … 2^(w−1)−1 when signed and 0 … 2^w−1 when unsigned — `q` every int, `Q` through 2^64−1 (a bigint past int64 included). `pack` refuses any other value with `CXER2306`, naming the field (its 1-based position among the value fields, its char, signedness, width and range) and the value, as Python's `struct.pack` raises; it never reduces the value modulo the width. A float packs into an integer field only when its value is an integer inside that range: a fraction, an infinity or a NaN is refused, never truncated or saturated (cx-private#1818 §7; cases: bytes-078-pack-range-refused, bytes-079-pack-range-every-field, bytes-080-pack-range-edges-accepted).

`$values` is any sequence: a literal, an array, a comprehension's sequence
and a lazy iterator alike, as every other sequence-taking verb reads it
*(RULED: GAPS-2, cx-private#1821 §9; `bytes-pack-takes-comprehension-gap285`,
`bytes-pack-takes-a-lazy-sequence-gap285b`)*. A value a field does not take
is refused `CXER2306` naming what the field takes and what it got — an exact
number by kind and value, with the bridge: "`f` takes a float or an int, got
the decimal 4.1 — [cast … :float] is the bridge" *(RULED: GAPS-2,
cx-private#1821 §12; `bytes-pack-float-field-refusal-gap288`,
`bytes-pack-float-field-takes-int-gap288b`)*.

```cx
[$bytes:pack "<IIs" [1234 5678 "hello"]]   # → 13 bytes
[$bytes:unpack "<II" $bytes]               # → [1234 5678]
```

`unpack` answers a plain sequence — the same value a `(…)` literal builds, as its `[returns [sequence any]]` says — so `$count`, `=`, a sequence pattern and `strings:format` read it as the sequence it prints as; `split`'s `[sequence bytes]` is the same plain sequence (cx-private#1818 §10; cases: bytes-085-unpack-is-a-sequence, bytes-086-unpack-sequence-readers).

### §3.8. String conversion

```
[?def from-string-utf8      scope=public pure [returns bytes]  ($s::string) ...]
[?def to-string-utf8        scope=public pure [returns string] ($b::bytes) ...]
[?def to-string-utf8-lossy  scope=public pure [returns string] ($b::bytes) ...]
[?def from-string-latin1    scope=public pure [returns bytes]  ($s::string) ...]
[?def to-string-latin1      scope=public pure [returns string] ($b::bytes) ...]
```

`to-string-utf8` is strict and raises `CXER2303 E_BYTES_INVALID_UTF8` on invalid UTF-8. `to-string-utf8-lossy` replaces each maximal invalid run with U+FFFD and never raises. Latin-1 variants preserve every byte for byte-clean round-trips. Latin-1 encodes U+0000 … U+00FF and nothing else: `from-string-latin1` refuses a character past U+00FF with `CXER2303`, naming the character, its code point and its 1-based position, rather than encoding its code point's low byte (cx-private#1818 §9; cases: bytes-083-latin1-refuses-beyond-ff, bytes-084-latin1-edges).

## §4. Edge cases

- **Slice bounds** — `slice` clamps to the buffer length; negative indices count from end.
- **Empty inputs** — All functions accept empty `bytes`. `find(empty-haystack, needle)` returns -1 unless `needle` is also empty (then 0).
- **gzip empty** — `gzip-compress(empty)` produces a valid empty-payload gzip frame (~20 bytes); `gzip-decompress(empty)` raises `CXER2304 E_BYTES_DECOMPRESS_FAILED`.
- **Raw DEFLATE framing** — `gzip-decompress` of a `deflate-raw` stream raises `CXER2304`: the first byte of a valid DEFLATE block can never be the gzip magic `0x1f`, so the refusal is structural rather than heuristic.
- **Length-ceiling guard** — `repeat` / `concat` exceeding 2^32-1 bytes raise `CXER2307` before allocating.

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER2300` | `E_BYTES_INDEX_OUT_OF_RANGE` | `at` with out-of-bounds index |
| `CXER2301` | `E_BYTES_INVALID_HEX` | `from-hex` on non-hex input or an odd number of hex digits |
| `CXER2302` | `E_BYTES_INVALID_BASE64` | `from-base64*` on malformed input |
| `CXER2303` | `E_BYTES_INVALID_UTF8` | `to-string-utf8` on invalid UTF-8; `from-string-latin1` on a character past U+00FF (§3.8) — the module's text-encoding refusal |
| `CXER2304` | `E_BYTES_DECOMPRESS_FAILED` | gzip/zstd decompress on malformed input; `inflate-raw` on a stream that is not raw DEFLATE, or with trailing bytes after it |
| `CXER2305` | `E_BYTES_PACK_FORMAT_INVALID` | `pack` / `unpack` with unsupported format char |
| `CXER2306` | `E_BYTES_PACK_LENGTH_MISMATCH` | `pack` / `unpack` value count mismatch; `pack` of a value its field cannot take — outside the field's range (§3.7) or of the wrong kind |
| `CXER2307` | `E_BYTES_LENGTH_EXCEEDED` | `repeat` / `concat` result would exceed 2^32-1; `inflate-raw` output past `opts.max-bytes` (§3.6.1) |

## §6. Conformance fixtures

Under `conformance/stdlib/bytes.cxd`:

- Hex / base64 (standard + URL, padded + unpadded) / base32 round-trips.
- Base64 padding tolerance on both decoders; URL output contains no `+` / `/` / `=`.
- gzip and zstd round-trips at 0 / 100 / 100000 bytes; zstd level 22 ≤ level 1 for compressible input.
- Raw DEFLATE: round-trip; a stream produced by an independent implementation read back; the 1 MiB default bound and a raised one; a malformed stream; a raw stream `gzip-decompress` refuses.
- Slice clamping; find at start/middle/end/absent; split on standard separators.
- UTF-8 round-trip; strict raises `CXER2303`; lossy substitutes U+FFFD.
- Pack/unpack across enumerated format chars; out-of-scope chars raise `CXER2305`; a value one past either edge of every integer field raises `CXER2306`, and the edges pack.
- Length-ceiling guard raises `CXER2307` without allocating.
- Constant-time equals: timing-resistant; different-length returns `false`.

## §7. Cross-references

- [`spec/03-approved/stdlib/hash.md`](hash.md) — hash-specific encoding shortcuts atop bytes encoding.
- [`cx-platform-store:spec/03-approved/platform/store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) — compression suffixes (`.gz`, `.zst`).
- [`spec/03-approved/stdlib/io.md`](io.md) — file I/O reads/writes bytes.
- [`spec/03-approved/stdlib/saml.md`](saml.md) §3.2 — the HTTP-Redirect binding, the caller `deflate-raw` / `inflate-raw` exist for.
- RFC 4648 (base16/base32/base64), RFC 1952 (gzip), RFC 8478 (zstd), RFC 1951 (DEFLATE).
- `ledger/rulings_2026_09_11_saml_binding_1402b_scim_1406b.md` — 1402-b item 2, the raw DEFLATE pair and its bound.
