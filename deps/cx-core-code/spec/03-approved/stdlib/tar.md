# `cx-stdlib/tar` — tar archive codec

```cx
[module-meta name=tar ring=1 tier=A status=current
  [standard ref='POSIX.1-2017 pax' title='pax Interchange Format']
  [standard ref='POSIX.1-1988 ustar' title='ustar Archive Format']]
```

**Status:** Current

Normative reference for the `cx-stdlib/tar` sub-package. (RULED: T-1…T-9 — ledger/rulings_2026_08_29_tar_module_1084.md, #1084.)

---

## §1. Scope

`cx-stdlib/tar` converts between the CXDM `bytes` scalar and the tar container. Pure archive manipulation; no I/O — file and stream I/O composes via [`cx-stdlib/io`](io.md), the same codec/transport split [`zip`](zip.md) and [`bytes`](bytes.md) draw.

**There are no `tar.gz` verbs** (RULED: T-2). `tar.gz` is `[$bytes:gzip-compress]` over `[$tar:pack]`, and `[$tar:unpack]` over `[$bytes:gzip-decompress]` on the way back. A convenience wrapper would add surface without adding capability.

```cx
[?lib 'cx-stdlib/tar']
[?lib 'cx-stdlib/bytes']
[$bytes:gzip-compress [$tar:pack ({name: 'a.txt', data: 'alpha'})]]
```

## §2. Entry model

Entries are maps (the [`csv`](csv.md) row precedent, as in `zip`). tar records an entry's KIND in its typeflag, so this model states it outright rather than encoding it in the name:

| Key | Kind | Required | Meaning |
|---|---|---|---|
| `name` | string | yes | Entry path, `/`-separated |
| `data` | bytes | for `:file` | Payload (a string is taken as its UTF-8 bytes) |
| `mtime-unix` | int | no | Modification time, Unix seconds UTC; default 0 |
| `mode` | int | no | The unix mode **word**, stored verbatim |
| `type` | atom | no | `:file` (default), `:directory`, `:symlink`, `:hardlink` |
| `link-target` | string | for links | Required for `:symlink` / `:hardlink`, absent otherwise |

`mode` carries [`zip`](zip.md) §2's ruling forward unchanged: it is the mode **word**, not "permission bits", stored **verbatim**. `pack` synthesizes neither the typeflag from the mode nor the mode from the typeflag — two statements of the same fact, and inventing one from the other is how they drift apart.

`unpack` output carries the same keys; `mode`, `type` and `link-target` are present only when the entry actually carries them (an absent value contributes no key — #584).

`entries` output carries `name`, `size`, `mtime-unix`, `type`, and `mode` / `link-target` under the same presence rule. **Payloads are not materialized**: tar has no central directory, so listing walks the 512-byte headers and skips each payload by its declared size — one pass, nothing decoded.

Pack name hygiene (RULED: T-8): `pack` raises `CXER5503` on a name that is empty, absolute, contains a `..` segment, contains a backslash, or duplicates an earlier entry. `unpack` / `entries` report stored names as-is — the codec is pure, so no traversal can occur here, but **io-layer consumers writing entries to disk MUST treat stored names as untrusted**.

## §3. Public function surface

```
[?def pack    scope=public pure [returns bytes]          ($entries::[sequence map]) ...]
[?def unpack  scope=public pure [returns [sequence map]] ($archive::bytes) ...]
[?def entries scope=public pure [returns [sequence map]] ($archive::bytes) ...]
[?def extract scope=public pure [returns bytes]          ($archive::bytes $name::string) ...]
```

`extract` decodes exactly one entry by name (first match wins on a hostile repeat) and raises `CXER5502` when no entry carries the name.

## §4. What `pack` emits, and determinism

`pack` is byte-stable: equal input sequences produce byte-identical archives.

- **ustar by default; pax extended headers only for a field ustar cannot represent** (RULED: T-3) — a name beyond the 100/155-byte split, or a size beyond 8 GiB. Maximally portable in the common case, correct in the uncommon one, and still a pure function of the input.
- When a pax header IS emitted, its records appear in a **fixed order** with fixed content. That is what keeps determinism true in the pax case, and it is normative, not an implementation detail.
- Entry order is preserved, never re-sorted.
- Defaults make an unspecified field a constant rather than an environment read: `mtime-unix` 0, uid/gid 0, uname/gname empty, `mode` absent means 0.
- **End-of-archive is exactly two 512-byte zero blocks**, with no padding to a 10240-byte record boundary (RULED: T-6). GNU tar pads by default; the format does not require it, every reader accepts its absence, and a smaller deterministic artifact is worth more than matching one implementation's default.
- The header checksum is written as the unsigned sum, which is what every modern tar writes.

## §5. What `unpack` accepts, and what it refuses

Accepted (RULED: T-4): **ustar**, **pax** extended headers, and **GNU long-name / long-link** (`L` / `K`) entries. GNU long names were the default for years, so an archive carrying them is ordinary, not exotic.

**The refusal split follows one rule** (inherited from `zip` §8 and ledger/rulings_2026_08_29_release_portability_1089_1100_1101_1102.md): **malformed vs unsupported tracks whose fault it is.**

- `CXER5501 E_TAR_UNSUPPORTED` — the input is a **valid** tar record this codec declines: sparse entries (GNU `S`, pax `GNU.sparse.*`), multi-volume archives, and character-device / block-device / FIFO entries.
- `CXER5500 E_TAR_MALFORMED` — the input is **broken**: a header checksum that does not verify, a size field that is not valid octal, a payload that runs past the end of the buffer, a truncated final block, a pax record with no length prefix.

Anything a conformant archive cannot produce is malformed. Anything a conformant archive can produce and this codec declines is unsupported. A refusal that cannot be classified by that test is a bug in the classification, not a new category.

**The header checksum is verified, not trusted** (RULED: T-7) — it is the only integrity check tar has, and it is the analogue of the CRC-32 `zip` verifies. **Both the signed and unsigned historical interpretations are accepted**: implementations genuinely differ on whether the header bytes are summed as signed chars, and archives of both kinds exist.

## §6. Error codes

Band `CXER5500–5599` is allocated to `cx-stdlib/tar` (RULED: T-9), registered in [`governance.md`](../process/governance.md) §9.6.

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER5500` | `E_TAR_MALFORMED` | Broken input: bad checksum, non-octal numeric field, payload overrun, truncation, malformed pax record |
| `CXER5501` | `E_TAR_UNSUPPORTED` | Valid input this codec declines: sparse, multi-volume, device/FIFO entries |
| `CXER5502` | `E_TAR_ENTRY_NOT_FOUND` | `extract` with a name no entry carries |
| `CXER5503` | `E_TAR_ENTRY_INVALID` | `pack` entry with missing/ill-kinded keys, bad name (§2), duplicate name, or a link type with no `link-target` |
| `CXER5504` | `E_TAR_LENGTH_EXCEEDED` | `pack` output would exceed the bytes-scalar 2^32-1 ceiling; or decoding an entry whose size exceeds it |

## §7. Conformance fixtures

Under `conformance/stdlib/tar.cxd`. The hostile-container cases are written **before** the decoder, the way `zip`'s were.

- pack → unpack round-trip: names, payloads, order, count.
- pack determinism: two packs of equal input are byte-identical.
- Empty archive: `pack(())` is two zero blocks (1024 bytes); round-trips to the empty sequence.
- `mode` round-trip for a bare permission value AND a full mode word; absent stays absent.
- `type` round-trip for `:file`, `:directory`, `:symlink` (with `link-target`), `:hardlink`; a link type with no `link-target` raises `CXER5503`.
- A name over 100 bytes forces a pax header and round-trips; the same input packed twice is byte-identical, which is what pins the fixed record order.
- `entries` lists without materializing payloads; `size` is the declared size.
- `extract` by name; `CXER5502` on an absent name.
- Name hygiene: absolute, `..`, backslash, duplicate → `CXER5503`.
- **Refusal classification, one case per side of the rule**: a device entry → `CXER5501` (valid, declined); a corrupted header checksum → `CXER5500` (broken). A sparse entry → `CXER5501`.
- Both checksum interpretations accepted: an archive whose header sums correctly only as signed chars still reads.
- GNU long-name and pax long-name archives both read (hand-built in the V unit lane).
- `tar.gz` composition: `[$bytes:gzip-decompress]` then `unpack` round-trips.

Deeper hostile-container variants and the byte-level golden pin live in the V unit lane; system-`tar` interop is verified at landing, not gated — no deterministic system dependency in the suite, the posture `zip` takes with `unzip`.

## §8. Cross-references

- [`spec/03-approved/stdlib/zip.md`](zip.md) — the sibling container codec and the template this follows.
- [`spec/03-approved/stdlib/bytes.md`](bytes.md) — the `bytes` scalar; gzip for `tar.gz`.
- [`spec/03-approved/stdlib/io.md`](io.md) — file I/O; zip-slip hygiene lives with the writer.
