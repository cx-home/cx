"""Iterator wire-format round-trip tests for the Python binding.

Covers (Iterator wire format, tag 0x16, cap bit 37)
 (Iterator value kind, single-use, identity
equality). W3f scope: synthetic IteratorNode round-trip via ast_bin
encoder/decoder. True lazy-pull via a C ABI `cx_iterator_pull` export
lands in a follow-on spec change; this milestone covers wire transport +
binding-side Iterator type surface.

The W3c renderer (V core) materialises iterators at the host emit
boundary — i.e. `cxlib.eval_code` returns a rendered string, never an
IteratorNode directly. This test exercises the lower-level ast_bin
codec where Iterator values are observable as a transport between
CX-aware consumers (cxbin payloads, persisted caches).
"""
from cxlib import (
    IteratorNode, iter_kind_name,
    ITER_RANGE, ITER_MAP, ITER_FILTER, ITER_TAKE, ITER_REDUCE,
)
from cxlib.ast import ITER_NONE, ITER_CHAIN
from cxlib.ast import Document, Scalar, EvalDirective, Attr
from cxlib.binary import encode_ast, decode_ast


# ── construction + identity ────────────────────────────────────

def test_iterator_construction_defaults():
    it = IteratorNode(ITER_RANGE, [Scalar('int', 0), Scalar('int', 10), Scalar('int', 1)])
    assert it.source_kind == ITER_RANGE
    assert it.kind_name == 'iter_range'
    assert len(it.source_args) == 3
    assert it.single_use is False
    assert it.materialize() == [] # no memo populated


def test_iterator_identity_equality_oq4():
    """identity-only equality. Same shape ≠ same iterator."""
    a = IteratorNode(ITER_RANGE, [Scalar('int', 0), Scalar('int', 3)])
    b = IteratorNode(ITER_RANGE, [Scalar('int', 0), Scalar('int', 3)])
    assert a == a
    assert a != b
    assert hash(a) == hash(a)  # hashable + stable per instance


def test_iterator_single_use_rewalk_raises():
    """single-use iterator raises on second walk."""
    it = IteratorNode(ITER_RANGE, [], single_use=True,
                      memo=[Scalar('int', 1), Scalar('int', 2)])
    out = list(iter(it))
    assert len(out) == 2
    try:
        list(iter(it))
    except RuntimeError as e:
        assert 'single-use' in str(e)
        assert 'CXER0105' in str(e)
    else:
        raise AssertionError('expected RuntimeError on single-use re-walk')


def test_iterator_multi_use_rewalk_ok():
    """Default iterators (single_use=False) can be re-walked."""
    it = IteratorNode(ITER_RANGE, [], memo=[Scalar('int', 1), Scalar('int', 2)])
    out1 = list(iter(it))
    out2 = list(iter(it))
    assert out1 == out2
    assert len(out1) == 2


# ── ast_bin round-trip ─────────────────────────────────────────────

def _wrap_doc(node):
    """Wrap a single node in a minimal Document for ast_bin round-trip."""
    return Document(elements=[node])


def test_iterator_node_roundtrip_range():
    """Round-trip iter_range with three int source args."""
    src = IteratorNode(ITER_RANGE, [
        Scalar('int', 0), Scalar('int', 10), Scalar('int', 2),
    ])
    doc = _wrap_doc(src)
    decoded = decode_ast(encode_ast(doc)[4:])  # strip [u32 size] frame
    out = decoded.elements[0]
    assert isinstance(out, IteratorNode)
    assert out.source_kind == ITER_RANGE
    assert out.kind_name == 'iter_range'
    assert len(out.source_args) == 3
    assert all(isinstance(a, Scalar) for a in out.source_args)
    assert [a.value for a in out.source_args] == [0, 10, 2]
    # decoded iterator starts fresh; memo NOT preserved.
    assert out.materialize() == []
    # identity NOT preserved across the wire.
    assert out != src


def test_iterator_node_roundtrip_single_use_flag():
    """`single_use` byte must round-trip verbatim."""
    # iter_map's shape is [source_iter, lambda] (ast-bin.md §4.7)
    src = IteratorNode(ITER_MAP, [Scalar('int', 1), Scalar('int', 2)], single_use=True)
    decoded = decode_ast(encode_ast(_wrap_doc(src))[4:])
    out = decoded.elements[0]
    assert isinstance(out, IteratorNode)
    assert out.single_use is True
    assert out.source_kind == ITER_MAP


def test_iterator_node_roundtrip_nested_eval_directive_closure():
    """combinator slot-1 closure is an EvalDirective and
    round-trips through ast_bin via the existing tag 0x0E. Synthetic
    iter_map with [src_iter, closure] source_args."""
    # iter_range's shape is [start, stop, step] (ast-bin.md §4.7)
    inner_iter = IteratorNode(ITER_RANGE, [Scalar('int', 0), Scalar('int', 3), Scalar('int', 1)])
    closure = EvalDirective(
        name='fn',
        attrs=[Attr('x', 'x', None)],
        items=[Scalar('int', 42)],
    )
    src = IteratorNode(ITER_MAP, [inner_iter, closure])
    decoded = decode_ast(encode_ast(_wrap_doc(src))[4:])
    out = decoded.elements[0]
    assert isinstance(out, IteratorNode)
    assert out.source_kind == ITER_MAP
    assert len(out.source_args) == 2
    # Nested iterator round-trip (recursive encoding).
    nested = out.source_args[0]
    assert isinstance(nested, IteratorNode)
    assert nested.source_kind == ITER_RANGE
    # Closure round-trip via tag 0x0E.
    assert isinstance(out.source_args[1], EvalDirective)
    assert out.source_args[1].name == 'fn'


def test_iterator_node_roundtrip_all_w3a_w3c_kinds():
    """ast-bin.md §4.7: every kind in the source_kind byte table
    (0x00..0x0D) round-trips at its wire byte with its argument shape; a kind
    with no row (iter_none, iter_chain, iter_reduce) has no wire image — the
    encoder writes the reserved byte 0xFF and the decoder refuses it."""
    from cxlib.binary import _ITER_WIRE, _iter_arg_bounds
    for wire, kind in enumerate(_ITER_WIRE):
        lo, _ = _iter_arg_bounds(kind)
        src = IteratorNode(kind, [Scalar('int', i) for i in range(lo)])
        b = encode_ast(_wrap_doc(src))[4:]
        assert b[6] == wire, f'{iter_kind_name(kind)}: wire byte {b[6]:#x}, want {wire:#x}'
        out = decode_ast(b).elements[0]
        assert isinstance(out, IteratorNode), f'kind {kind} ({iter_kind_name(kind)})'
        assert out.source_kind == kind and len(out.source_args) == lo, f'kind {kind} mismatch'
    for kind in (ITER_NONE, ITER_CHAIN, ITER_REDUCE):
        b = encode_ast(_wrap_doc(IteratorNode(kind, [Scalar('int', 1)])))[4:]
        assert b[6] == 0xFF, f'{iter_kind_name(kind)}: wire byte {b[6]:#x}, want the reserved 0xff'
        try:
            decode_ast(b)
        except ValueError:
            pass
        else:
            raise AssertionError(f'{iter_kind_name(kind)}: decoded a reserved source_kind')


def test_iterator_decode_rejects_an_argument_count_outside_its_shape():
    """astb-044: iter_take (0x03) with zero arguments is refused at decode."""
    try:
        decode_ast(bytes([0x06, 0, 0, 1, 0, 0x16, 0x03, 0x00, 0, 0]))
    except ValueError as e:
        assert 'IteratorNode iter_take takes exactly 2 source argument(s), got 0' in str(e), str(e)
    else:
        raise AssertionError('expected the iter_take shape refusal')


# ── error path ─────────────────────────────────────────────

def test_iterator_decode_rejects_unknown_kind_ordinal():
    """decoder rejects a reserved source_kind byte (ast-bin.md §4.7 defines
    0x00..0x0D; astb-032). Hand-craft a buffer with kind=0xFF."""
    import struct
    # ast_bin v5 envelope: version + 0 prolog + 1 elements
    buf = bytearray()
    buf.append(0x05)               # version
    buf += struct.pack('<H', 0)    # prolog count
    buf += struct.pack('<H', 1)    # elements count
    buf.append(0x16)               # Iterator tag
    buf.append(0xFF)               # bogus source_kind ordinal
    buf.append(0)                  # single_use
    buf += struct.pack('<H', 0)    # source_args_count
    try:
        decode_ast(bytes(buf))
    except ValueError as e:
        assert 'reserved IteratorNode source_kind 0xff' in str(e), str(e)
    else:
        raise AssertionError('expected ValueError on unknown ordinal')


if __name__ == '__main__':
    import sys
    funcs = [v for k, v in list(globals().items()) if k.startswith('test_')]
    failed = 0
    for fn in funcs:
        try:
            fn()
            print(f'  ok  {fn.__name__}')
        except Exception as e:
            failed += 1
            print(f'  FAIL {fn.__name__}: {type(e).__name__}: {e}')
    if failed:
        print(f'\n{failed} / {len(funcs)} tests failed')
        sys.exit(1)
    print(f'\nall {len(funcs)} tests passed')
