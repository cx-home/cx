# `cx-stdlib/zip` — zip archive codec

```cx
[module-meta name=zip ring=1 tier=A status=current
  [standard ref='APPNOTE 6.3.10' title='ZIP File Format Specification']
  [standard ref='RFC 1951' title='DEFLATE']]
```

**Status:** Current

Normative reference for the `cx-stdlib/zip` sub-package. (RULED: Z-1, Z-2 — ledger/rulings_2026_08_28_zip_module_1078.md, #1078.)

---

## §1. Scope

`cx-stdlib/zip` is an archive **codec**: it converts between the CXDM `bytes` scalar kind and the .zip container format (PKWARE APPNOTE). Capability groups:

- Packing — a sequence of entry maps → archive bytes.
- Unpacking — archive bytes → a sequence of entry maps.
- Listing — central-directory metadata without touching entry payloads.
- Single-entry extraction by name.

Pure archive manipulation; no I/O. File and stream I/O composes via [`cx-stdlib/io`](io.md) — the same codec/transport split [`cx-stdlib/bytes`](bytes.md) draws. Single-stream compression (gzip, zstd) stays in `cx-stdlib/bytes`; this module owns only the multi-entry container.

## §2. Entry model

Entries are maps (the [`csv`](csv.md) row precedent).

**Pack input** — each entry map carries:

| Key | Kind | Required | Meaning |
|---|---|---|---|
| `name` | string | yes | Entry path inside the archive, `/`-separated |
| `data` | bytes | yes | Entry payload (a string is accepted and taken as its UTF-8 bytes) |
| `mtime-unix` | int | no | Modification time, Unix seconds UTC; default = DOS epoch (see §4) |
| `method` | string | no | `'deflate'` (default) or `'store'` |
| `mode` | int | no | Unix mode word, stored in the external attributes with a unix version-made-by (RULED: Z-8.2). Stored **verbatim** — see below |

`mode` is the unix mode **word**, not just the permission bits: its low 12 bits are the permissions and the high 4 are the file type, so a regular executable file is `0o100755` = `33261`. `pack` stores the value verbatim and never synthesizes a file type; `unpack` / `entries` report exactly what is stored. This matters at the io boundary in both directions — Info-ZIP `zip` writes the full `st_mode`, so a foreign archive reads back as `33261` rather than `493`, and an entry packed as `493` is extracted by Info-ZIP `unzip` with mode `0755` but listed with an unknown file type. Pass the full word to be byte-identical to what Info-ZIP writes. Keeping the field verbatim is what lets an extractor tell a regular file from a directory or a symlink — the distinction a mask would destroy, and exactly the one zip-slip hygiene depends on.

**`unpack` output** — each entry map carries `name` (string), `data` (bytes), `mtime-unix` (int), and `mode` (int) when the entry carries unix mode bits (a unix version-made-by with a nonzero permission field; absent otherwise).

**`entries` output** — each entry map carries `name` (string), `size` (int, uncompressed), `compressed-size` (int), `method` (string, `'store'` / `'deflate'`), `crc32` (int, the stored CRC-32 value), `comment` (string, `''` when none — non-UTF-8 comment bytes decode lossily, U+FFFD), and `mode` (int) under the same presence rule as `unpack`. Payloads are not decompressed.

Pack name hygiene (RULED: Z-5): `pack` raises `CXER5203 E_ZIP_ENTRY_INVALID` on a name that is empty, absolute (leading `/`), contains a `..` segment, contains a backslash, or duplicates an earlier entry's name. `unpack` / `entries` report stored names as-is — the codec is pure, so no traversal can occur here, but **io-layer consumers writing entries to disk MUST treat stored names as untrusted** (zip-slip).

## §3. Public function surface

```
[?def pack    scope=public pure [returns bytes]          ($entries::[sequence map]) ...]
[?def unpack  scope=public pure [returns [sequence map]] ($archive::bytes) ...]
[?def entries scope=public pure [returns [sequence map]] ($archive::bytes) ...]
[?def extract scope=public pure [returns bytes]          ($archive::bytes $name::string) ...]
[?def comment scope=public pure [returns string]         ($archive::bytes) ...]
```

- `comment` — the archive-level (end-of-central-directory) comment, `''` when none; lossy-UTF-8 like member comments (RULED: Z-8.3). Comments are advisory metadata: they are read-only surface — `pack` never emits them (§4).

- `pack` — emits a complete archive: local file headers + payloads, central directory, end-of-central-directory record. Entry order in the archive is the input sequence order.
- `unpack` — decodes every entry via the central directory; verifies each payload's CRC-32 (`CXER5204` on mismatch).
- `entries` — central-directory listing only; `crc32` is reported as stored, unverified.
- `extract` — decodes exactly one entry (first central-directory match wins if a hostile archive repeats a name); raises `CXER5202 E_ZIP_ENTRY_NOT_FOUND` when no entry has the given name. CRC-verified like `unpack`.

There is no compression-level parameter (RULED: Z-7): per entry the emitter takes the smallest of store / fixed-Huffman / dynamic-Huffman deflate (RULED: Z-8.4) — a deterministic pure function of the payload, so a level knob would add surface without adding a capability.

```cx
[?lib 'cx-stdlib/zip']
[?let [= $archive [$zip:pack ({name: 'docs/a.txt', data: 'alpha'},
                              {name: 'docs/b.txt', data: 'beta'})]]
  [$zip:extract $archive "docs/b.txt"]]   # → the bytes of 'beta'
```

## §4. Determinism

`pack` is byte-stable (RULED: Z-3): equal input sequences produce byte-identical archives.

- Entry order is preserved as given — never re-sorted.
- Default timestamp is the DOS epoch, 1980-01-01T00:00:00. `mtime-unix` is stored in DOS date/time fields interpreted as UTC, floored at the DOS epoch (earlier values clamp to it) and truncated to the 2-second DOS resolution. `unpack` reports the stored (clamped/truncated) value back as `mtime-unix`.
- General-purpose flag: only bit 11 (UTF-8 names) is set, always. No encryption bit, no data descriptors — sizes and CRC-32 are written in the local header.
- Version needed is fixed at 20 (2.0) — 45 (4.5) only on an archive that emits an EOCD64 (§6). Version made-by is 20 for an entry without `mode` and unix/20 (`0x0314`) for an entry with `mode` (RULED: Z-8.2) — still a pure function of the input. No extra fields, no entry comments, no archive comment are ever emitted.

## §5. Read-side scope boundaries

**zip64 archives are read natively** (RULED: Z-8.1): the EOCD64 locator + record resolve the entry count, central-directory size/offset, and — through each entry's `0x0001` extra field, fields in APPNOTE order (size, compressed size, local-header offset, taken only for the sentinel-valued fields) — the per-entry geometry. A `0xFFFF`/`0xFFFFFFFF` sentinel with no covering zip64 structure is `CXER5200 E_ZIP_MALFORMED`. An entry whose uncompressed size exceeds the bytes-scalar 2^32-1 ceiling lists fine via `entries` but refuses `CXER5205` on decode (`unpack`/`extract`) — the value cannot be materialized.

Decoding refuses, loudly and typed, never silently wrong (RULED: Z-4) — all `CXER5201 E_ZIP_UNSUPPORTED`:

- Encryption — general-purpose flag bit 0 set on an entry being decoded. (ZipCrypto is cryptographically broken; supporting it is ruled out permanently, not deferred — Z-8.)
- Compression methods other than 0 (store) and 8 (deflate) on an entry being decoded (bzip2/lzma-in-zip: ruled out, #1088 owns any revisit).
- Multi-disk archives (disk numbers ≠ 0).

**A missing end-of-central-directory record is `CXER5200`, not `CXER5201`** (#1100). The EOCD comment-length field is a `u16`, so its maximum is 65535 — plus the 22-byte record, exactly the 65557-byte scan window. A conformant archive therefore ALWAYS carries its EOCD inside the window, which makes "EOCD beyond the window" a state a conformant file cannot produce: it is malformed, not a capability this codec declines. Calling it unsupported would tell a caller to ask for a feature when what they actually hold is a broken file.

The general rule this fixes, which every codec in this band inherits: **the malformed / unsupported split tracks whose fault it is.** Anything a conformant file cannot produce is `CXER5200`; `CXER5201` is reserved for inputs that are valid and that this codec declines to handle.

`entries` reports metadata for entries whose *method* is unsupported (the listing does not decode; an unsupported method is reported as its decimal method-id string), but archive-level refusals (zip64, multi-disk, missing EOCD) apply to all four verbs. Structural violations — bad signatures, truncated records, central-directory/local-header disagreement on sizes or offsets, payload overruns — raise `CXER5200 E_ZIP_MALFORMED`.

## §6. Pack-side ceilings

`pack` raises `CXER5205 E_ZIP_LENGTH_EXCEEDED` before allocating output when the total archive size would exceed the bytes-scalar 2^32-1 ceiling ([`bytes.md`](bytes.md) §2) — the one ceiling that is physics here, since the result IS a bytes value. Within that ceiling every per-entry size and offset fits zip32; **more than 65535 entries emits a zip64 end-of-central-directory record + locator** (version-needed 45; the zip32 EOCD count fields carry the `0xFFFF` sentinel) instead of refusing (RULED: Z-8.1).

## §7. Edge cases

- **Empty entry sequence** — `pack(())` is valid: an archive of zero entries (EOCD only, 22 bytes). `unpack` / `entries` of it return the empty sequence.
- **Empty payload** — a zero-length `data` packs as method `'store'` regardless of the requested method (deflate of nothing is pure overhead); round-trips to empty bytes.
- **Store wins when deflate loses** — if fixed-Huffman deflate does not shrink a payload, `pack` stores it uncompressed (`method` reads back `'store'`). Determinism is unaffected: the choice is a pure function of the payload.
- **Directory entries** — `pack` does not synthesize directory entries; a stored name ending in `/` with empty data is accepted on read and reported as an ordinary entry.
- **Non-UTF-8 stored names** — entries whose names are not valid UTF-8 (bit 11 unset, legacy encodings) raise `CXER5200` on all verbs; the codec does not guess code pages.

## §8. Error codes

Band `CXER5200–5299` is allocated to `cx-stdlib/zip` (RULED: Z-6).

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER5200` | `E_ZIP_MALFORMED` | Structural violation: bad signature, truncation, header disagreement, non-UTF-8 name, no findable end-of-central-directory record (#1100) |
| `CXER5201` | `E_ZIP_UNSUPPORTED` | Encryption, method ∉ {store, deflate}, multi-disk — inputs that are VALID and that this codec declines |
| `CXER5202` | `E_ZIP_ENTRY_NOT_FOUND` | `extract` with a name no entry carries |
| `CXER5203` | `E_ZIP_ENTRY_INVALID` | `pack` entry with missing/ill-kinded keys, bad name (§2), or duplicate name |
| `CXER5204` | `E_ZIP_CRC_MISMATCH` | `unpack` / `extract` payload failing its stored CRC-32 |
| `CXER5205` | `E_ZIP_LENGTH_EXCEEDED` | `pack` output would exceed the bytes ceiling; `unpack` / `extract` of an entry whose uncompressed size exceeds it |

## §9. Conformance fixtures

Under `conformance/stdlib/zip.cxd`:

- pack → unpack round-trip: names, payloads, count, order preserved.
- mode round-trip (`mode` in → same `mode` out, for both a bare permission value and a full mode word with file-type bits; absent stays absent, and the mode-absent archive is byte-identical to the pre-Z-8 golden pin).
- `comment` returns `''` on our own archives; a commented archive (byte surgery appends an EOCD comment) reports it from `comment` (archive) and the `comment` key (members read `''`).
- >65535-entry pack emits EOCD64 and round-trips (V unit lane — the .cxd lane stays small); zip64 sentinel-without-structure refuses `CXER5200`; a hand-built zip64 archive reads back (V unit lane).
- Dynamic-emitter ratio: on repetitive text the emitted deflate stream is strictly smaller than the fixed-Huffman block. The ORDER of the two emitters is pinned where both are visible — the V fork's `compress.deflate` suite, the emitter's own home — and this module's V unit lane pins the size the `zip` codec actually emits for a recorded payload, so a regression in either place is caught by a gate.
- pack determinism: two packs of equal input are byte-identical (hex-compare).
- Empty archive round-trip (22-byte EOCD); empty-payload entry round-trip.
- `entries` metadata without decode: name / size / compressed-size / method.
- `extract` by name; `CXER5202` on absent name.
- Name hygiene refusals: absolute, `..`, backslash, duplicate → `CXER5203`.
- Malformed input → `CXER5200`; truncated archive → `CXER5200`.
- Encrypted-entry fixture → `CXER5201`; a zip64 sentinel with no covering zip64 structure → `CXER5200` (RULED: Z-8.1 narrowed §5 — the sentinel is structural, not an unsupported capability).
- Corrupted payload byte → `CXER5204`.
- mtime-unix round-trip at DOS resolution; pre-1980 clamp.
- Deeper hostile-container variants (unsupported method id, non-UTF-8 name, header disagreement, golden byte-pin of a reference archive) live in the V unit lane (`vcx/code/stdlib_zip_test.v`); system-`unzip` interop is verified at landing, not gated (no deterministic system dependency in the suite).

## §10. Cross-references

- [`spec/03-approved/stdlib/bytes.md`](bytes.md) — the `bytes` scalar; single-stream gzip/zstd compression.
- [`spec/03-approved/stdlib/io.md`](io.md) — file I/O for reading/writing archives; zip-slip hygiene lives with the writer.
- [`spec/03-approved/stdlib/csv.md`](csv.md) — the map-sequence entry-model precedent.
- PKWARE APPNOTE 6.3.10 (.zip container), RFC 1951 (DEFLATE).
