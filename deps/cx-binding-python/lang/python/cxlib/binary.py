"""
Binary wire protocol decoder for cx_to_ast_bin and cx_to_events_bin.

Buffer returned by C:
  [u32 LE: payload_size][payload bytes]

All integers little-endian.
Strings:  u32(byte_len) + raw UTF-8 bytes  (no null terminator)
OptStr:   u8(0|1) + str if 1
Attr:     str:name  str:value  str:inferred_type
"""
from __future__ import annotations
import decimal
import struct
import ctypes
from typing import Any, Optional
from . import cx as _cx
from .ast import (Atom, Attr, Document, Element, Text, Scalar, Comment, RawText,
                  EntityRef, Alias, PI, XMLDecl, CXDirective, BlockContent,
                  Interpolation, EvalDirective, HoleNode, IteratorNode,
                  SequenceNode, ArrayNode, MapNode, MapEntry,
                  ITER_RANGE, ITER_MAP, ITER_FILTER, ITER_TAKE, ITER_DROP,
                  ITER_CONCAT, ITER_CHAIN, ITER_ZIP, ITER_ENUMERATE,
                  ITER_CHUNKS, ITER_CYCLE, ITER_SCAN, ITER_FLATTEN,
                  ITER_PARTITION, ITER_GROUP_BY, iter_kind_name,
                  PathNode, PathStep, MatchNode, MatchArm, ModifyNode,
                  ModifyAction, ElementTable, TableColumn,
                  PATH_BINDING, MATCH_PREDICATE_ONLY, MATCH_SCRUTINEE_OF,
                  CASE_ARM, WHEN_ARM, ELSE_ARM, MODIFY_DELETE, MODIFY_RENAME,
                  MODIFY_SET_ATTR, MODIFY_DELETE_ATTR, MODIFY_REPLACE)
from .stream import StreamEvent, Attr as SAttr


# ── scalar coercion ───────────────────────────────────────────────────────────

def _coerce(type_str: str, value_str: str) -> Any:
    if type_str == 'int':
        return int(value_str)
    if type_str == 'bigint':
        # I1 (L48): host mapping — Python bigint = int (arbitrary precision).
        return int(value_str)
    if type_str == 'float':
        return float(value_str)
    if type_str == 'decimal':
        # I1 (L48): host mapping — Python decimal = decimal.Decimal.
        # The wire image is fixed-point base-10; Decimal preserves scale.
        return decimal.Decimal(value_str)
    if type_str == 'bool':
        return value_str == 'true'
    if type_str == 'null':
        return None
    if type_str == 'atom':
        # atoms decode into the typed `Atom` wrapper so that
        # Python-side equality is type-strict (`Atom('ok') != 'ok'`).
        return Atom(value_str)
    return value_str  # string / date / datetime / bytes


# ── buffer reader ─────────────────────────────────────────────────────────────

_UNP_I = struct.Struct('<I')
_UNP_H = struct.Struct('<H')


class _Buf:
    __slots__ = ('_d', '_p')

    def __init__(self, data: bytes):
        self._d = data
        self._p = 0

    def u8(self) -> int:
        p = self._p; self._p = p + 1; return self._d[p]

    def u16(self) -> int:
        p = self._p; self._p = p + 2; return _UNP_H.unpack_from(self._d, p)[0]

    def u32(self) -> int:
        p = self._p; self._p = p + 4; return _UNP_I.unpack_from(self._d, p)[0]

    def str_(self) -> str:
        p = self._p
        n = _UNP_I.unpack_from(self._d, p)[0]
        p += 4
        if p + n > len(self._d):
            # a slice past the end reads short — refused (ast-bin.md §2)
            raise ValueError(f'ast_bin: a string of {n} byte(s) exceeds the {len(self._d) - p} byte(s) left')
        self._p = p + n
        return self._d[p:p + n].decode('utf-8')

    def optstr(self) -> Optional[str]:
        p = self._p
        flag = self._d[p]
        self._p = p + 1
        if not flag:
            return None
        p = self._p
        n = _UNP_I.unpack_from(self._d, p)[0]
        p += 4
        if p + n > len(self._d):
            raise ValueError(f'ast_bin: a string of {n} byte(s) exceeds the {len(self._d) - p} byte(s) left')
        self._p = p + n
        return self._d[p:p + n].decode('utf-8')

    def count(self, wide: bool, what: str) -> int:
        """A count — u32 under a wide tag, u16 otherwise — refused when it is
        larger than the bytes left could hold: every node, attribute and map
        entry is at least one byte (ast-bin.md §2, cx-core-data#84)."""
        n = self.u32() if wide else self.u16()
        left = len(self._d) - self._p
        if n > left:
            raise ValueError(f'ast_bin: {what} {n} exceeds the {left} byte(s) left')
        return n

    def bytes_n(self, n: int) -> bytes:
        p = self._p
        self._p = p + n
        return self._d[p:p + n]


# ── AST decoder — builds Document/Element/Node objects directly ───────────────

# the highest ast_bin version this reader decodes (ast-bin.md §2, §7.2): 11 —
# the wide containers 0x19–0x1C and u32 document counts (cx-core-data#84)
MAX_AST_BIN_VERSION = 11

# the count past which a container takes its wide tag (0x19–0x1C, a u32
# count) and a document its version-11 envelope (ast-bin.md §2, §4.1)
WIDE_COUNT = 0xFFFF

# §4.7's IteratorNode source_kind byte table: wire byte -> the binding's kind
_ITER_WIRE = (ITER_RANGE, ITER_MAP, ITER_FILTER, ITER_TAKE, ITER_DROP,
              ITER_CONCAT, ITER_ZIP, ITER_ENUMERATE, ITER_CHUNKS, ITER_CYCLE,
              ITER_SCAN, ITER_FLATTEN, ITER_PARTITION, ITER_GROUP_BY)
_ITER_WIRE_OF = {k: w for w, k in enumerate(_ITER_WIRE)}


def _iter_arg_bounds(kind: int):
    """§4.7's per-kind source_args shape as (min, max); max None = at least min."""
    if kind in (ITER_RANGE, ITER_SCAN):
        return 3, 3
    if kind in (ITER_MAP, ITER_FILTER, ITER_TAKE, ITER_DROP, ITER_CHUNKS,
                ITER_PARTITION, ITER_GROUP_BY):
        return 2, 2
    if kind in (ITER_CONCAT, ITER_CHAIN, ITER_ZIP):
        return 1, None
    if kind in (ITER_ENUMERATE, ITER_CYCLE, ITER_FLATTEN):
        return 1, 1
    return 0, None


def _iter_shape_text(lo: int, hi) -> str:
    if hi is None:
        return f'at least {lo}'
    if lo == hi:
        return f'exactly {lo}'
    return f'{lo}..{hi}'


def _wide_ok(version: int) -> None:
    """A wide container tag (0x19–0x1C) is a v11 extension (astb-044)."""
    if version < 11:
        raise ValueError(f'ast_bin: a wide container tag in a v{version} envelope — wide containers are a v11 extension')

def _read_attr(b: _Buf, version: int):
    name = b.str_()
    value_str = b.str_()
    t = b.str_()
    # Pass data_type so the CX emitter formats int/float/bool/null correctly.
    dt = t if t != 'string' else None
    is_ref = bool(b.u8()) if version >= 2 else False
    a = Attr(name, _coerce(t, value_str), dt)
    a.is_ref = is_ref
    if version >= 5:
        # v5 attr body tail slot: node_flag is RESERVED and MUST be 0 — the
        # node-valued attribute encoding was removed (attributes are
        # scalar-only, D2); a buffer carrying 1 is refused (ast-bin.md §4.2,
        # astb-012).
        body_flag = b.u8()
        if body_flag != 0:
            raise ValueError(f'ast_bin: attr body_flag {body_flag} — node-valued attribute bodies were removed (scalar-only attributes, ast-bin.md §4.2)')
    return a


def _read_node(b: _Buf, version: int):
    tid = b.u8()
    if tid == 0x01 or tid == 0x19:
        # 0x19 = Element, wide: u32 attr_count and child_count (v11, cx-core-data#84)
        wide = tid == 0x19
        if wide:
            _wide_ok(version)
        name   = b.str_()
        anchor = b.optstr()
        dt     = b.optstr()
        merge  = b.optstr()
        eid      = b.optstr() if version >= 2 else None
        body_ref = b.optstr() if version >= 3 else None
        attrs  = [_read_attr(b, version) for _ in range(b.count(wide, "an element's attribute count"))]
        child_count = b.count(wide, "an element's child count")
        # the v9 table record (0x17) rides only in the first child slot,
        # counted in child_count, and is the element's table, not an item
        # (ast-bin.md §4.8)
        table = None
        if child_count and b._p < len(b._d) and b._d[b._p] == 0x17:
            if version < 9:
                raise ValueError(f'ast_bin: table record (0x17) in a v{version} envelope — the Element table payload is a v9 extension')
            b._p += 1
            table = _read_table_record(b, version)
            child_count -= 1
        items  = [_read_node(b, version) for _ in range(child_count)]
        e = Element(name, anchor, merge, dt, attrs, items)
        e.table = table
        e.id = eid
        e.body_ref = body_ref
        return e
    if tid == 0x02:
        return Text(b.str_())
    if tid == 0x03:
        t = b.str_(); return Scalar(t, _coerce(t, b.str_()))
    if tid == 0x04:
        return Comment(b.str_())
    if tid == 0x05:
        return RawText(b.str_())
    if tid == 0x06:
        return EntityRef(b.str_())
    if tid == 0x07:
        return Alias(b.str_())
    if tid == 0x08:
        target = b.str_(); data = b.optstr()
        return PI(target, data)
    if tid == 0x09:
        decl_version = b.str_(); encoding = b.optstr(); standalone = b.optstr()
        return XMLDecl(decl_version, encoding, standalone)
    if tid == 0x0A:
        attrs = [_read_attr(b, version) for _ in range(b.count(False, "a directive's attribute count"))]
        # (format version 4) — directive `&anchor` + nested children.
        if version >= 4:
            anchor = b.optstr()
            items = [_read_node(b, version) for _ in range(b.count(False, "a directive's child count"))]
            return CXDirective(attrs, anchor, items)
        return CXDirective(attrs)
    if tid == 0x0C:
        return BlockContent([_read_node(b, version) for _ in range(b.count(False, "a block's item count"))])
    if tid == 0x0D:
        # v3.5 [58] — `[?=EXPR]`.
        return Interpolation(b.str_())
    if tid == 0x0E:
        # v3.5 [59] — `[?Name attrs body]`.
        name = b.str_()
        attrs = [_read_attr(b, version) for _ in range(b.count(False, "an eval directive's attribute count"))]
        items = [_read_node(b, version) for _ in range(b.count(False, "an eval directive's item count"))]
        return EvalDirective(name, attrs, items)
    if tid == 0x0F or tid == 0x1A:
        # [56a] — SequenceNode `(a, b, c)`: u16:item_count nodes[]; 0x1A its
        # wide form, u32:item_count (v11)
        wide = tid == 0x1A
        if wide:
            _wide_ok(version)
        return SequenceNode([_read_node(b, version) for _ in range(b.count(wide, "a sequence's item count"))])
    if tid == 0x10 or tid == 0x1B:
        # [56b] — ArrayNode `[a, b, c]`: u16:item_count nodes[]; 0x1B its
        # wide form (v11)
        wide = tid == 0x1B
        if wide:
            _wide_ok(version)
        return ArrayNode([_read_node(b, version) for _ in range(b.count(wide, "an array's item count"))])
    if tid == 0x11 or tid == 0x1C:
        # [56c] — MapNode `{k: v, …}`: u16:entry_count entries[];
        # entry = str:key_type str:key_value node:value (ast_bin §4.3);
        # 0x1C its wide form (v11)
        wide = tid == 0x1C
        if wide:
            _wide_ok(version)
        entries = []
        for _ in range(b.count(wide, "a map's entry count")):
            kt = b.str_()
            # v10 (ast-bin.md §2, astb-013): a `+decl:<kind>` suffix marks a
            # declaration-only entry `{k: ::T}` — its value is ABSENT; the
            # inert null placeholder that follows is read and never surfaced.
            decl = None
            i = kt.find('+decl:')
            if i >= 0:
                decl = kt[i + 6:]
                kt = kt[:i]
            kv = _coerce(kt, b.str_())
            v = _read_node(b, version)
            entries.append(MapEntry(kt, kv, None if decl is not None else v, decl))
        return MapNode(entries)
    if tid == 0x16:
        # IteratorNode wire format.
        # Layout: u8:source_kind u8:single_use u16:source_args_count nodes[]
        # Runtime-derived `memo` / `exhausted` are NOT on the wire;
        # decoded iterator starts fresh (memo=[], exhausted=false) and
        # re-evaluates from source on first walk.
        # Decoders without cap-bit-37 support MUST reject; this binding
        # raises CXER0100 on an unknown source_kind ordinal per D7.
        # source_kind is §4.7's wire byte table 0x00..0x0D, mapped to the
        # binding's kind; 0x0E..0xFF are reserved and refused (astb-032).
        wire = b.u8()
        if wire >= len(_ITER_WIRE):
            raise ValueError(f'ast_bin: reserved IteratorNode source_kind 0x{wire:02x} (§4.7 defines 0x00..0x0D)')
        kind = _ITER_WIRE[wire]
        single = b.u8()
        if single > 1:
            raise ValueError(f'ast_bin: reserved IteratorNode single_use byte 0x{single:02x}')
        single_use = single == 1
        args_count = b.count(False, "an iterator's argument count")
        # the per-kind argument shape is fixed (§4.7): a count outside it is
        # refused (astb-044, cx-core-data#8)
        lo, hi = _iter_arg_bounds(kind)
        if args_count < lo or (hi is not None and args_count > hi):
            raise ValueError(f'ast_bin: IteratorNode {iter_kind_name(kind)} takes {_iter_shape_text(lo, hi)} source argument(s), got {args_count} (§4.7)')
        args = [_read_node(b, version) for _ in range(args_count)]
        return IteratorNode(kind, args, single_use=single_use)
    if tid == 0x13:
        return _read_path_node(b)      # PathNode (§4.4)
    if tid == 0x14:
        return _read_match_node(b)     # MatchNode (§4.5)
    if tid == 0x15:
        return _read_modify_node(b)    # ModifyNode (§4.6)
    if tid == 0x17:
        # the table record is not a node: anywhere but an element's first
        # child slot it is refused (§4.8, astb-015, astb-016)
        raise ValueError(f'ast_bin: table record (0x17) outside the first child slot of an Element at offset {b._p - 1}')
    if tid == 0x18:
        # I1 row 9 (L78) — authorable variable hole `$name`.
        # Additive tag: str:name, no version gate (mirrors vcx binary.v).
        return HoleNode(b.str_())
    if tid == 0xFF:
        # 0xFF = unknown/DTD skip — no payload.
        return Text('')
    # Any other tag has an unknown payload; skipping it silently would
    # desynchronize the reader. Fail loud instead.
    raise ValueError(f'ast_bin: unknown node tag 0x{tid:02x}')


def decode_ast(raw: bytes):
    b = _Buf(raw)
    try:
        version = b.u8()
        # 1..11 decode (§7.1); a higher version byte is refused (§7.2, astb-007)
        if version < 1 or version > MAX_AST_BIN_VERSION:
            raise ValueError(f'ast_bin: unsupported version {version}')
        # v11 (cx-core-data#84): the two document counts are u32
        wide = version >= 11
        prolog   = [_read_node(b, version) for _ in range(b.count(wide, 'the prolog count'))]
        elements = [_read_node(b, version) for _ in range(b.count(wide, 'the element count'))]
    except (IndexError, struct.error):
        raise ValueError('ast_bin: unexpected end of input') from None
    # bytes after the last node: a count disagrees with the bytes that follow
    # — refused, never read short (ast-bin.md §2, astb-045)
    if b._p != len(raw):
        raise ValueError(f'ast_bin: {len(raw) - b._p} byte(s) after the last node of the document — a count disagrees with the bytes that follow (ast-bin.md §2)')
    return Document(prolog=prolog, elements=elements)


# ── Events decoder — builds StreamEvent objects directly ──────────────────────

_EVT = {
    0x01: 'StartDoc', 0x02: 'EndDoc', 0x03: 'StartElement',
    0x04: 'EndElement', 0x05: 'Text', 0x06: 'Scalar',
    0x07: 'Comment', 0x08: 'PI', 0x09: 'EntityRef',
    0x0A: 'RawText', 0x0B: 'Alias',
    0x0C: 'StartTable', 0x0D: 'RowGroup', 0x0E: 'EndTable',
}


def _decode_one_event(b: _Buf) -> StreamEvent:
    """Decode a single event starting at the tid byte. Used by both
    decode_events (whole-buffer) and the handle-based Stream (per-call)."""
    tid = b.u8()
    t = _EVT.get(tid, 'Unknown')
    e = StreamEvent(type=t)
    if tid == 0x03:
        e.name   = b.str_()
        e.anchor = b.optstr()
        e.data_type = b.optstr()
        _ = b.optstr()  # merge
        n_attrs = b.u16()
        e.attrs = []
        for _ in range(n_attrs):
            name = b.str_()
            val_str = b.str_()
            typ = b.str_()
            _is_ref = b.u8() # v3.4: is_ref flag
            # v3.5: BracketBody attr body tail. Event-stream
            # attrs share the ast_bin attr layout; skip body items at the
            # event layer (program semantics live above streaming).
            body_flag = b.u8()
            if body_flag == 1:
                body_count = b.u16()
                for _ in range(body_count):
                    _read_node(b, 5)
            e.attrs.append(SAttr(name, _coerce(typ, val_str), typ))
    elif tid == 0x04:
        e.name = b.str_()
    elif tid in (0x05, 0x07, 0x0A):
        e.value = b.str_()
    elif tid == 0x06:
        dt = b.str_(); e.data_type = dt; e.value = _coerce(dt, b.str_())
    elif tid == 0x08:
        e.target = b.str_(); e.data = b.optstr()
    elif tid in (0x09, 0x0B):
        e.value = b.str_()
    elif tid == 0x0C:
        e.name = b.str_()
        n = b.u32()
        e.col_spec = bytes(b.bytes_n(n))
    elif tid == 0x0D:
        e.row_count = b.u32()
        n = b.u32()
        e.payload = bytes(b.bytes_n(n))
    elif tid == 0x0E:
        e.name = b.str_()
    return e


def decode_events(raw: bytes) -> list:
    b = _Buf(raw)
    n = b.u32()
    return [_decode_one_event(b) for _ in range(n)]


def decode_one_event_framed(framed: bytes) -> StreamEvent:
    """Decode a single event from a framed [u32 LE size][payload] buffer
    (the shape returned by cx_events_next)."""
    size = _UNP_I.unpack_from(framed, 0)[0]
    return _decode_one_event(_Buf(framed[4:4 + size]))


# ── C ABI bridge ──────────────────────────────────────────────────────────────
# Binary functions have restype=c_void_p (set in cx.py), so they return an
# integer address rather than auto-converting to bytes like c_char_p would.

def _call_bin(fn, cx_str: str) -> bytes:
    err = ctypes.c_char_p(None)
    addr = fn(cx_str.encode(), ctypes.byref(err))  # int address or None
    if addr is None:
        raise RuntimeError(err.value.decode() if err.value else 'unknown error')
    size = struct.unpack_from('<I', ctypes.string_at(addr, 4))[0]
    payload = bytes(ctypes.string_at(addr + 4, size))
    _cx._lib.cx_free(ctypes.cast(addr, ctypes.c_char_p))
    return payload


def ast_bin(cx_str: str) -> bytes:
    return _call_bin(_cx._lib.cx_to_ast_bin, cx_str)


def ast_bin_with_include_root(cx_str: str, include_root: str) -> bytes:
    """Same as ast_bin but with opt-in ?include resolution per
    include.md (retired) §1-§8 (GG3 / GG4). The include_root is
    passed verbatim to the C ABI; an absolute directory is normalised
    in libcx via realpath()-equivalent before being used as the
    resolver root."""
    err = ctypes.c_char_p(None)
    addr = _cx._lib.cx_to_ast_bin_with_include_root(
        cx_str.encode(),
        include_root.encode() if include_root else b'',
        ctypes.byref(err),
    )
    if addr is None:
        raise RuntimeError(err.value.decode() if err.value else 'unknown error')
    size = struct.unpack_from('<I', ctypes.string_at(addr, 4))[0]
    payload = bytes(ctypes.string_at(addr + 4, size))
    _cx._lib.cx_free(ctypes.cast(addr, ctypes.c_char_p))
    return payload


def events_bin(cx_str: str) -> bytes:
    return _call_bin(_cx._lib.cx_to_events_bin, cx_str)


def call_bin_in_text_out(fn_name: str, ast_bin_bytes: bytes) -> str:
    """Call an ast_bin → text C function (cx_ast_bin_to_*) with FRAMED
    binary AST input and return the text result. Used by CB-1 thunks.
    """
    fn = getattr(_cx._lib, fn_name)
    err = ctypes.c_char_p(None)
    out = fn(ast_bin_bytes, ctypes.byref(err))
    if out is None:
        raise RuntimeError(err.value.decode() if err.value else 'unknown error')
    return out.decode()


def call_bin_in(fn_name: str, src: str) -> bytes:
    """Call a text → ast_bin C function (cx_<fmt>_to_ast_bin) and
    return the payload bytes (frame stripped). Used by CB-2 thunks.
    """
    fn = getattr(_cx._lib, fn_name)
    return _call_bin(fn, src)


# ── Binary AST encoder (Phase 5 / CB-1) ──────────────────────────────────────
# Inverse of decode_ast. Produces a FRAMED [u32 LE size][payload] buffer that
# matches V's emit_ast_bin output. Used by Document.to_ast_bin() to feed
# cx_ast_bin_to_<format> directly without round-tripping through CX text.

_PCK_I = struct.Struct('<I')
_PCK_H = struct.Struct('<H')


def _scalar_value_str(dt: str, v: Any) -> str:
    """Serialize a Scalar/Attr value to its canonical CX string form
    matching V's scalar_value_str. Bool first since bool is a subclass
    of int in Python."""
    if dt == 'null' or v is None:
        return 'null'
    if dt == 'bool' or isinstance(v, bool):
        return 'true' if v else 'false'
    if dt == 'atom':
        # atom encodes as just the name (no `:` prefix); the
        # wire form for the `atom` data_type tags the value as symbolic.
        return v.name if isinstance(v, Atom) else str(v)
    if isinstance(v, Atom):
        # Defensive: caller may have passed Atom with a non-atom dt.
        return v.name
    if dt == 'decimal' or isinstance(v, decimal.Decimal):
        # Fixed-point base-10 image only — str(Decimal('1E+2')) would
        # emit exponent notation, which is not a legal decimal image.
        d = v if isinstance(v, decimal.Decimal) else decimal.Decimal(str(v))
        return format(d, 'f')
    if dt == 'string':
        return v if isinstance(v, str) else str(v)
    return str(v)


def _enc_str(out: bytearray, s: str) -> None:
    enc = s.encode('utf-8')
    out += _PCK_I.pack(len(enc))
    out += enc


def _enc_optstr(out: bytearray, s: Optional[str]) -> None:
    if s is None:
        out.append(0)
    else:
        out.append(1)
        _enc_str(out, s)


def _cnt16(out: bytearray, n: int, site: str) -> None:
    """A 16-bit count at a site with no wide form (ast-bin.md §2, §4.1): past
    65,535 it is refused by name, never written wrapped (§7.3: there is no
    silent-loss path)."""
    if n > WIDE_COUNT:
        raise ValueError(f'ast_bin: {site} of {n} exceeds the 65,535 a 16-bit count holds (ast-bin.md §4.1)')
    out += _PCK_H.pack(n)


def _cnt(out: bytearray, n: int, wide: bool) -> None:
    out += _PCK_I.pack(n) if wide else _PCK_H.pack(n)


def _enc_attr(out: bytearray, a: Attr) -> None:
    _enc_str(out, a.name)
    inferred = a.data_type if a.data_type else 'string'
    _enc_str(out, _scalar_value_str(inferred, a.value))
    _enc_str(out, inferred)
    # v3.4: is_ref flag — format version 2.
    out.append(1 if getattr(a, 'is_ref', False) else 0)
    # v3.5: BracketBody attribute body tail — format version 5.
    body = getattr(a, 'body', None)
    if body is None:
        out.append(0)
    else:
        out.append(1)
        _cnt16(out, len(body), "an attribute body's node count")
        for n in body:
            _enc_node(out, n)


def _enc_node(out: bytearray, n: Any) -> None:
    if isinstance(n, Element):
        # more than 65,535 attributes or children: the wide tag 0x19 with u32
        # counts (v11, cx-core-data#84)
        table = getattr(n, 'table', None)
        children = len(n.items) + (1 if table is not None else 0)  # the table record rides first (§4.8)
        wide = len(n.attrs) > WIDE_COUNT or children > WIDE_COUNT
        out.append(0x19 if wide else 0x01)
        _enc_str(out, n.name)
        _enc_optstr(out, n.anchor)
        _enc_optstr(out, n.data_type)
        _enc_optstr(out, n.merge)
        # v3.4: syntactic ID declaration — format version 2.
        _enc_optstr(out, getattr(n, 'id', None))
        # v3.4: body-position reference — format version 3.
        _enc_optstr(out, getattr(n, 'body_ref', None))
        _cnt(out, len(n.attrs), wide)
        for a in n.attrs:
            _enc_attr(out, a)
        _cnt(out, children, wide)
        if table is not None:
            _enc_table_record(out, table)
        for c in n.items:
            _enc_node(out, c)
    elif isinstance(n, Text):
        out.append(0x02); _enc_str(out, n.value)
    elif isinstance(n, Scalar):
        out.append(0x03)
        _enc_str(out, n.data_type)
        _enc_str(out, _scalar_value_str(n.data_type, n.value))
    elif isinstance(n, Comment):
        out.append(0x04); _enc_str(out, n.value)
    elif isinstance(n, RawText):
        out.append(0x05); _enc_str(out, n.value)
    elif isinstance(n, EntityRef):
        out.append(0x06); _enc_str(out, n.name)
    elif isinstance(n, Alias):
        out.append(0x07); _enc_str(out, n.name)
    elif isinstance(n, PI):
        out.append(0x08)
        _enc_str(out, n.target)
        _enc_optstr(out, n.data)
    elif isinstance(n, XMLDecl):
        out.append(0x09)
        _enc_str(out, n.version)
        _enc_optstr(out, n.encoding)
        _enc_optstr(out, n.standalone)
    elif isinstance(n, CXDirective):
        out.append(0x0A)
        _cnt16(out, len(n.attrs), "a directive's attribute count")
        for a in n.attrs:
            _enc_attr(out, a)
        # (format version 4) — directive `&anchor` + nested children.
        _enc_optstr(out, n.anchor)
        _cnt16(out, len(n.items), "a directive's child count")
        for it in n.items:
            _enc_node(out, it)
    elif isinstance(n, BlockContent):
        out.append(0x0C)
        _cnt16(out, len(n.items), "a block's item count")
        for it in n.items:
            _enc_node(out, it)
    elif isinstance(n, Interpolation):
        # v3.5 [58] — `[?=EXPR]`.
        out.append(0x0D)
        _enc_str(out, n.expr)
    elif isinstance(n, EvalDirective):
        # v3.5 [59] — `[?Name attrs body]`.
        out.append(0x0E)
        _enc_str(out, n.name)
        _cnt16(out, len(n.attrs), "an eval directive's attribute count")
        for a in n.attrs:
            _enc_attr(out, a)
        _cnt16(out, len(n.items), "an eval directive's item count")
        for it in n.items:
            _enc_node(out, it)
    elif isinstance(n, IteratorNode):
        # Iterator wire format (tag 0x16, cap bit 37).
        # Layout: u8:source_kind u8:single_use u16:source_args_count nodes[]
        # Runtime-derived `memo` / `exhausted` are NEVER serialised
        # decoders restore a fresh iterator that
        # re-evaluates from source on first pull.
        out.append(0x16)
        # §4.7's wire byte; a kind with no row in the table (iter_none,
        # iter_chain, iter_reduce) has no wire image: the reserved byte
        # 0xFF, which every decoder refuses
        out.append(_ITER_WIRE_OF.get(int(n.source_kind), 0xFF))
        out.append(1 if n.single_use else 0)
        _cnt16(out, len(n.source_args), "an iterator's argument count")
        for arg in n.source_args:
            _enc_node(out, arg)
    elif isinstance(n, (SequenceNode, ArrayNode)):
        # v6 [56a] / [56b]; more than 65,535 items: the wide tag 0x1A / 0x1B (v11)
        wide = len(n.items) > WIDE_COUNT
        seq = isinstance(n, SequenceNode)
        out.append((0x1A if seq else 0x1B) if wide else (0x0F if seq else 0x10))
        _cnt(out, len(n.items), wide)
        for it in n.items:
            _enc_node(out, it)
    elif isinstance(n, MapNode):
        # v6 [56c] (§4.3); more than 65,535 entries: the wide tag 0x1C (v11)
        wide = len(n.entries) > WIDE_COUNT
        out.append(0x1C if wide else 0x11)
        _cnt(out, len(n.entries), wide)
        for e in n.entries:
            decl = getattr(e, 'decl', None)
            if decl is not None:
                # v10: a declaration-only entry — `+decl:<kind>` on the key
                # type, the value the inert null placeholder
                _enc_str(out, f'{e.key_type}+decl:{decl}')
                _enc_str(out, _scalar_value_str(e.key_type, e.key_value))
                out.append(0x03)
                _enc_str(out, 'null')
                _enc_str(out, 'null')
                continue
            _enc_str(out, e.key_type)
            _enc_str(out, _scalar_value_str(e.key_type, e.key_value))
            _enc_node(out, e.value)
    elif isinstance(n, PathNode):
        _enc_path_node(out, n)
    elif isinstance(n, MatchNode):
        _enc_match_node(out, n)
    elif isinstance(n, ModifyNode):
        _enc_modify_node(out, n)
    elif isinstance(n, HoleNode):
        # I1 row 9 (L78) — additive tag 0x18: str:name.
        out.append(0x18)
        _enc_str(out, n.name)
    else:
        # DTD / unknown node — emit 0xFF skip marker. Bindings don't
        # round-trip these; the C ABI's ast_bin_to_<format> ignores them.
        out.append(0xFF)


def _scan(nodes) -> dict:
    """The extensions the nodes (or anything below them) need: a wide
    container, a declaration-only map entry, a table record, a path / match
    / modify."""
    f = {'wide': False, 'decl': False, 'table': False, 'v8': False}
    stack = list(nodes)
    while stack:
        n = stack.pop()
        if isinstance(n, Element):
            children = len(n.items)
            table = getattr(n, 'table', None)
            if table is not None:
                f['table'] = True
                children += 1
                for row in table.rows:
                    stack.extend(row)
            if len(n.attrs) > WIDE_COUNT or children > WIDE_COUNT:
                f['wide'] = True
            stack.extend(n.items)
        elif isinstance(n, (SequenceNode, ArrayNode)):
            if len(n.items) > WIDE_COUNT:
                f['wide'] = True
            stack.extend(n.items)
        elif isinstance(n, MapNode):
            if len(n.entries) > WIDE_COUNT:
                f['wide'] = True
            for e in n.entries:
                if getattr(e, 'decl', None) is not None:
                    f['decl'] = True
                elif e.value is not None:
                    stack.append(e.value)
        elif isinstance(n, (CXDirective, BlockContent, EvalDirective)):
            stack.extend(getattr(n, 'items', None) or [])
        elif isinstance(n, IteratorNode):
            stack.extend(n.source_args)
        elif isinstance(n, (PathNode, MatchNode, ModifyNode)):
            f['v8'] = True
    return f


def encode_ast(doc: Document) -> bytes:
    """Encode a Document to a FRAMED [u32 LE size][payload] binary AST
    buffer suitable for direct hand-off to cx_ast_bin_to_<format>."""
    out = bytearray()
    # the lowest version byte that carries the document (ast-bin.md §2): 11
    # when a container holds more than 65,535 children or the document more
    # than 65,535 prolog / top-level nodes (cx-core-data#84; u32 document
    # counts), 10 a declaration-only map entry, 9 a table record, 8 a path /
    # match / modify, else 6 — the common envelope (collection literals)
    f = _scan(list(doc.prolog) + list(doc.elements))
    v11 = f['wide'] or len(doc.prolog) > WIDE_COUNT or len(doc.elements) > WIDE_COUNT
    out.append(11 if v11 else 10 if f['decl'] else 9 if f['table'] else 8 if f['v8'] else 6)
    _cnt(out, len(doc.prolog), v11)
    for n in doc.prolog:
        _enc_node(out, n)
    _cnt(out, len(doc.elements), v11)
    for n in doc.elements:
        _enc_node(out, n)
    framed = bytearray()
    framed += _PCK_I.pack(len(out))
    framed += out
    return bytes(framed)


# ── ast_bin §4.4–§4.6, §4.8: path, match, modify, the table record ──────────
# (cx-binding-python#3)

_PATH_FORM_NAMES = ('descendant', 'absolute', 'relative', 'binding')
_ARM_NAMES = ('case_arm', 'when_arm', 'else_arm')
_ACTION_NAMES = ('set', 'delete', 'using', 'rename', 'set-attr', 'delete-attr',
                 'append', 'prepend', 'insert-before', 'insert-after', 'replace')
_ACTION_HAS_NAME = {MODIFY_RENAME, MODIFY_SET_ATTR, MODIFY_DELETE_ATTR}
_ACTION_NO_VALUE = {MODIFY_DELETE, MODIFY_RENAME, MODIFY_DELETE_ATTR}
_CELL_TYPES = {'int', 'float', 'bool', 'null', 'string'}


def _read_path_preds(b: _Buf, n: int) -> list:
    preds = [b.str_() for _ in range(n)]
    for p in preds:
        res, msg = predicate_parse(p)
        if res == PRED_RETIRED:
            raise ValueError(f'ast_bin: PathNode predicate {p}: {msg}')
    return preds


def _read_path_node(b: _Buf) -> PathNode:
    form = b.u8()
    if form > PATH_BINDING:
        raise ValueError(f'ast_bin: invalid PathNode form byte 0x{form:02x} (expected 0x00..0x03)')
    binding = b.optstr()
    # form / binding consistency (astb-020, astb-021)
    if form == PATH_BINDING and binding is None:
        raise ValueError('ast_bin: PathNode form=binding requires binding present')
    if form != PATH_BINDING and binding is not None:
        raise ValueError(f'ast_bin: PathNode form={_PATH_FORM_NAMES[form]} forbids binding (saw present=1)')
    steps = []
    for _ in range(b.count(False, "a PathNode's step count")):
        axis = b.u8()
        if axis > 0x0B:
            raise ValueError(f'ast_bin: invalid PathStep axis byte 0x{axis:02x} (expected 0x00..0x0B)')
        kind = b.u8()
        if kind > 0x07:
            raise ValueError(f'ast_bin: invalid PathStep node_test_kind byte 0x{kind:02x} (expected 0x00..0x07)')
        name = b.str_()
        if kind == 0x01 or kind >= 0x04:
            name = ''  # a kind test carries no name (§4.4)
        sb = b.optstr()
        preds = _read_path_preds(b, b.count(False, "a PathStep's predicate count"))
        steps.append(PathStep(axis, kind, name, sb, preds))
    preds = _read_path_preds(b, b.count(False, "a PathNode's predicate count"))
    return PathNode(form, binding, steps, preds)


def _read_match_node(b: _Buf) -> MatchNode:
    mode = b.u8()
    if mode > MATCH_SCRUTINEE_OF:
        raise ValueError(f'ast_bin: invalid MatchNode mode byte 0x{mode:02x} (expected 0x00 scrutinee, 0x01 predicate-only, or 0x02 scrutinee+[of])')
    of_type = None
    if mode == MATCH_SCRUTINEE_OF:
        # the [of] slot is written only under mode 0x02 (§4.5)
        of_type = b.optstr()
        if of_type is None:
            raise ValueError('ast_bin: MatchNode mode=scrutinee+[of] requires the [of] type present')
    scrutinee = b.optstr()
    if mode != MATCH_PREDICATE_ONLY and scrutinee is None:
        raise ValueError('ast_bin: MatchNode mode=scrutinee requires scrutinee present')
    if mode == MATCH_PREDICATE_ONLY and scrutinee is not None:
        raise ValueError('ast_bin: MatchNode mode=predicate-only forbids scrutinee (saw present=1)')
    n = b.count(False, "a MatchNode's arm count")
    arms = []
    for i in range(n):
        kind = b.u8()
        if kind > ELSE_ARM:
            raise ValueError(f'ast_bin: invalid MatchArm arm_kind byte 0x{kind:02x} (expected 0x00..0x02)')
        pattern = b.optstr()
        guard = b.optstr()
        if kind == CASE_ARM and pattern is None:
            raise ValueError('ast_bin: MatchArm arm_kind=case_arm requires pattern present')
        if kind != CASE_ARM and pattern is not None:
            raise ValueError(f'ast_bin: MatchArm arm_kind={_ARM_NAMES[kind]} forbids pattern (saw present=1)')
        if kind == WHEN_ARM and guard is None:
            raise ValueError('ast_bin: MatchArm arm_kind=when_arm requires guard present (the :when predicate body)')
        if kind == ELSE_ARM and guard is not None:
            raise ValueError('ast_bin: MatchArm arm_kind=else_arm forbids guard (saw present=1)')
        body = b.str_()
        if kind == ELSE_ARM and i != n - 1:
            raise ValueError(f'ast_bin: MatchNode :else arm must be last (saw else_arm at index {i} of {n})')
        if mode == MATCH_PREDICATE_ONLY and kind == CASE_ARM:
            raise ValueError(f'ast_bin: MatchNode mode=predicate-only forbids :case arms (saw case_arm at index {i})')
        arms.append(MatchArm(kind, pattern, guard, body))
    return MatchNode(mode, of_type, scrutinee, arms)


def _read_modify_node(b: _Buf) -> ModifyNode:
    doc = b.optstr()
    focus = b.optstr()
    actions = []
    for i in range(b.count(False, "a ModifyNode's action count")):
        kind = b.u8()
        if kind > MODIFY_REPLACE:
            raise ValueError(f'ast_bin: invalid ModifyAction action_kind byte 0x{kind:02x} at index {i} (expected 0x00..0x0A)')
        name = b.optstr()
        value = b.optstr()
        kn = _ACTION_NAMES[kind]
        has_name, has_value = kind in _ACTION_HAS_NAME, kind not in _ACTION_NO_VALUE
        if has_name and name is None:
            raise ValueError(f'ast_bin: ModifyAction action_kind={kn} requires name present (at action index {i})')
        if not has_name and name is not None:
            raise ValueError(f'ast_bin: ModifyAction action_kind={kn} forbids name (saw present=1 at action index {i})')
        if has_value and value is None:
            raise ValueError(f'ast_bin: ModifyAction action_kind={kn} requires value present (at action index {i})')
        if not has_value and value is not None:
            raise ValueError(f'ast_bin: ModifyAction action_kind={kn} forbids value (saw present=1 at action index {i})')
        actions.append(ModifyAction(kind, name, value))
    return ModifyNode(doc, focus, actions)


def _read_table_record(b: _Buf, version: int) -> ElementTable:
    """The table record body after its 0x17 tag (§4.8)."""
    col_count = b.count(False, "a table record's column count")
    cols = [TableColumn(b.str_(), b.str_()) for _ in range(col_count)]
    rows = []
    for r in range(b.count(True, "a table record's row count")):
        cell_count = b.u16()
        if cell_count != col_count:
            raise ValueError(f'ast_bin: table row {r} carries {cell_count} cells; header declares {col_count} columns')
        row = []
        for c in range(cell_count):
            n = _read_node(b, version)
            # a cell is a scalar of the five base kinds or a collection,
            # refused loudly otherwise (astb-017, astb-018)
            if isinstance(n, Scalar):
                if n.data_type not in _CELL_TYPES:
                    raise ValueError(f'ast_bin: table row {r} cell {c}: a Scalar cell of data_type {n.data_type} (cells are int, float, bool, null or string; §4.8)')
            elif not isinstance(n, (SequenceNode, ArrayNode, MapNode)):
                raise ValueError(f'ast_bin: table row {r} cell {c}: a {type(n).__name__} is not a table cell (§4.8)')
            row.append(n)
        rows.append(row)
    return ElementTable(cols, rows)


def _enc_path_node(out: bytearray, n: PathNode) -> None:
    out.append(0x13)
    out.append(n.form)
    _enc_optstr(out, n.binding)
    _cnt16(out, len(n.steps), "a PathNode's step count")
    for s in n.steps:
        out.append(s.axis)
        out.append(s.node_test_kind)
        _enc_str(out, s.node_test_name)
        _enc_optstr(out, s.binding)
        _cnt16(out, len(s.predicates), "a PathStep's predicate count")
        for p in s.predicates:
            _enc_str(out, p)
    _cnt16(out, len(n.predicates), "a PathNode's predicate count")
    for p in n.predicates:
        _enc_str(out, p)


def _enc_match_node(out: bytearray, n: MatchNode) -> None:
    out.append(0x14)
    out.append(n.mode)
    if n.mode == MATCH_SCRUTINEE_OF:
        _enc_optstr(out, n.of_type)
    _enc_optstr(out, n.scrutinee)
    _cnt16(out, len(n.arms), "a MatchNode's arm count")
    for a in n.arms:
        out.append(a.kind)
        _enc_optstr(out, a.pattern)
        _enc_optstr(out, a.guard)
        _enc_str(out, a.body)


def _enc_modify_node(out: bytearray, n: ModifyNode) -> None:
    out.append(0x15)
    _enc_optstr(out, n.doc)
    _enc_optstr(out, n.focus)
    _cnt16(out, len(n.actions), "a ModifyNode's action count")
    for a in n.actions:
        out.append(a.kind)
        _enc_optstr(out, a.name)
        _enc_optstr(out, a.value)


def _enc_table_record(out: bytearray, t: ElementTable) -> None:
    out.append(0x17)
    _cnt16(out, len(t.cols), "a table record's column count")
    for c in t.cols:
        _enc_str(out, c.name)
        _enc_str(out, c.type_name)
    out += _PCK_I.pack(len(t.rows))
    for row in t.rows:
        _cnt16(out, len(row), "a table record row's cell count")
        for cell in row:
            _enc_node(out, cell)


# ── predicate bodies (§4.4) ──────────────────────────────────────────────────
# A predicate body is read as the path parser reads it (cx-core-data
# vcx/cx/predicate_expr.v predicate_expr_parse): an atomic template, a body
# carried as written, or the RETIRED infix / paren-call surface (grammar
# [132]–[134]) it refuses (astb-041).

PRED_OK, PRED_ERR, PRED_RETIRED = 0, 1, 2


def _name_start(b: str) -> bool:
    return ('a' <= b <= 'z') or ('A' <= b <= 'Z') or b == '_'


def _name_cont(b: str) -> bool:
    return _name_start(b) or ('0' <= b <= '9') or b == '-'


class _PredCursor:
    __slots__ = ('s', 'p')

    def __init__(self, s: str):
        self.s, self.p = s, 0

    def at_end(self) -> bool:
        return self.p >= len(self.s)

    def peek(self, off: int = 0) -> str:
        i = self.p + off
        return self.s[i] if i < len(self.s) else '\0'

    def adv(self) -> None:
        if self.p < len(self.s):
            self.p += 1

    def ws(self) -> None:
        while not self.at_end() and self.peek() in ' \t\n\r':
            self.adv()

    def name(self) -> str:
        st = self.p
        if self.at_end() or not _name_start(self.peek()):
            return ''
        self.adv()
        while not self.at_end() and _name_cont(self.peek()):
            self.adv()
        return self.s[st:self.p]

    def int_(self):
        st = self.p
        while not self.at_end() and '0' <= self.peek() <= '9':
            self.adv()
        return int(self.s[st:self.p]) if self.p > st else None

    def op(self):
        if self.at_end():
            return None
        b = self.peek()
        if b == '=':
            self.adv()
            return '='
        if b == '!':
            if self.peek(1) == '=':
                self.adv(); self.adv()
                return '!='
            return None
        if b in '<>':
            self.adv()
            if not self.at_end() and self.peek() == '=':
                self.adv()
                return b + '='
            return b
        return None

    def rhs(self) -> bool:
        self.ws()
        if self.at_end():
            return False
        b = self.peek()
        if b in '"\'':
            self.adv()
            while not self.at_end() and self.peek() != b:
                if self.peek() == '\\':
                    self.adv()
                    if not self.at_end():
                        self.adv()
                    continue
                self.adv()
            if self.at_end():
                return False
            self.adv()
            return True
        if ('0' <= b <= '9') or b in '-+':
            if b in '-+':
                self.adv()
            digit = False
            while not self.at_end() and '0' <= self.peek() <= '9':
                self.adv(); digit = True
            if not self.at_end() and self.peek() == '.':
                self.adv()
                while not self.at_end() and '0' <= self.peek() <= '9':
                    self.adv(); digit = True
            return digit
        if _name_start(b):
            return self.name() != ''
        return False

    def bracket_body(self):
        if self.peek() != '[':
            return None
        st, depth = self.p + 1, 0
        while not self.at_end():
            b = self.peek()
            if b in '"\'':
                self.adv()
                while not self.at_end() and self.peek() != b:
                    if self.peek() == '\\':
                        self.adv()
                    self.adv()
                self.adv()
                continue
            if b == '[':
                depth += 1
            elif b == ']':
                depth -= 1
                if depth == 0:
                    body = self.s[st:self.p]
                    self.adv()
                    return body
            self.adv()
        return None


def _leads_word(src: str, word: str) -> bool:
    t = src.strip(' \t\n\r')
    return t.startswith(word) and len(t) > len(word) and t[len(word)] in ' \t\n['


def _leads_with_word_operator(src: str) -> bool:
    t = src.strip(' \t\n\r')
    for w in ('and', 'or', 'not', 'cast', 'union', 'intersect', 'except'):
        if t == w:
            return False
        if _leads_word(t, w):
            return True
    return False


def _has_bool_keyword(src: str) -> bool:
    i, n = 0, len(src)
    while i < n:
        b = src[i]
        if b in '"\'':
            i += 1
            while i < n and src[i] != b:
                if src[i] == '\\' and i + 1 < n:
                    i += 2
                    continue
                i += 1
            i += 1
            continue
        if _name_start(b) and (i == 0 or not _name_cont(src[i - 1])):
            end = i + 1
            while end < n and _name_cont(src[end]):
                end += 1
            if src[i:end] in ('and', 'or'):
                return True
            i = end
            continue
        i += 1
    return False


def predicate_parse(src: str):
    """(PRED_OK | PRED_ERR | PRED_RETIRED, message) for a predicate body."""
    if not src:
        return PRED_ERR, ''
    c = _PredCursor(src)
    c.ws()
    if not _leads_with_word_operator(src) and _has_bool_keyword(src):
        return PRED_RETIRED, 'infix `and`/`or` in a CXPath predicate is retired — write the prefix form `[and P Q]` (code.md §5.5.2)'
    if not c.at_end() and c.peek() in '=!<>':
        return _pred_prefix_compare(c)
    if _leads_word(src, 'and') or _leads_word(src, 'or') or _leads_word(src, 'not'):
        return _pred_connective(c)
    if not c.at_end() and c.peek() == '$' and c.peek(1) == '_':
        c.adv(); c.adv()
        if not c.at_end() and c.peek() == '@':
            return _pred_attr(c)
        suffix = c.name()
        c.ws()
        if not c.at_end() or suffix not in ('position', 'last', ''):
            return PRED_ERR, ''
        return PRED_OK, ''
    if not c.at_end() and c.peek() == '@':
        return _pred_attr(c)
    if not c.at_end() and '0' <= c.peek() <= '9':
        n = c.int_()
        c.ws()
        return (PRED_OK, '') if c.at_end() and n >= 1 else (PRED_ERR, '')
    if not c.at_end() and _name_start(c.peek()):
        name = c.name()
        c.ws()
        if not c.at_end() and c.peek() == '(':
            hint = ('write `[= $_position $_last]`' if name == 'last'
                    else 'use the head-dispatch builtin with the context binding, e.g. `[> [$count $_/*] 1]`')
            return PRED_RETIRED, f'paren-call `{name}(…)` in a CXPath predicate is retired — {hint} (code.md §6.3)'
        return PRED_ERR, ''
    return PRED_ERR, ''


def _pred_attr(c: _PredCursor):
    c.adv()  # @
    name = c.name()
    if not name:
        return PRED_ERR, ''
    c.ws()
    if c.at_end():
        return PRED_OK, ''
    op = c.op()
    if op is not None:
        return PRED_RETIRED, f'infix attribute comparison `[@{name}{op}…]` is retired — write the prefix operator form `[{op} $_@{name} …]` (code.md §5.5.2)'
    return PRED_ERR, ''


def _pred_prefix_compare(c: _PredCursor):
    op = c.op()
    if op is None:
        return PRED_ERR, ''
    c.ws()
    if c.at_end() or c.peek() != '$' or c.peek(1) != '_':
        return PRED_ERR, ''
    c.adv(); c.adv()
    if not c.at_end() and c.peek() == '@':
        c.adv()
        if not c.name():
            return PRED_ERR, ''
        c.ws()
        if not c.rhs():
            return PRED_ERR, ''
        c.ws()
        return (PRED_OK, '') if c.at_end() else (PRED_ERR, '')
    if c.name() == 'position' and op == '=':
        c.ws()
        n = c.int_()
        if n is None:
            return PRED_ERR, ''
        c.ws()
        return (PRED_OK, '') if c.at_end() and n >= 1 else (PRED_ERR, '')
    return PRED_ERR, ''


def _pred_connective(c: _PredCursor):
    word = c.name()
    children = 0
    while True:
        c.ws()
        if c.at_end():
            break
        if c.peek() != '[':
            return PRED_ERR, ''
        sub = c.bracket_body()
        if sub is None:
            return PRED_ERR, ''
        # a child that is not an atomic template ends the parse there, as the
        # path parser's does; a retired child refuses the whole body
        res, msg = predicate_parse(sub)
        if res != PRED_OK:
            return res, msg
        children += 1
    if (word == 'not' and children != 1) or (word != 'not' and children < 2):
        return PRED_ERR, ''
    return PRED_OK, ''
