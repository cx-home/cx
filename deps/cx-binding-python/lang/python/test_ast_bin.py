"""The ast_bin reader against cx-core-data's conformance/ast_bin.cxd and
spec/03-approved/core/ast-bin.md §2, §4.1, §4.2, §4.3, §4.7, §7
(cx-binding-python#2, opened by cx-core-data#84).

The corpus is read from the pinned cx-core-data checkout (deps/cx-core-data,
RULED: RS-7, RS-12); a missing corpus is a failure, never a skip. Every case
is a byte case for this reader:

- out-ast-bin-hex (golden): libcx writes those bytes for in-cx, the payload
  decodes, and this binding's encoder writes the same bytes back;
- assert-ast-bin-roundtrip with no golden: the bytes libcx writes for the
  case's in-cx decode, and this encoder writes them back unchanged;
- in-code over a $bytes:from-hex buffer: an out-err case is refused (with
  the core's message when the case names one); an out-text case decodes,
  re-encodes to the same bytes when the case asserts that, and a bare decode
  renders the case's text through libcx.

EVAL_CASES are the cases whose expected output is cx's evaluation of the
decoded value (a second walk, a materialized source): the reader's part of
each is checked here. KINDS_NOT_READ are the cases built from node kinds
this reader does not yet read (PathNode 0x13, MatchNode 0x14, ModifyNode
0x15, the table record 0x17), listed by id so a new case never drops out
silently.

cx-core-data#84's wide containers: a container of more than 65,535 children
travels ast_bin whole — libcx writes it under a wide tag (0x19 Element, 0x1A
SequenceNode, 0x1B ArrayNode, 0x1C MapNode) with u32 counts in a version-11
envelope, and this reader reads it back with every child; a count that
disagrees with the bytes that follow is refused, never read short.
"""
from __future__ import annotations

import os
import re
import struct

from cxlib import load_fixtures
from cxlib.ast import (Document, Element, Scalar, SequenceNode, ArrayNode,
                       MapNode, IteratorNode, ITER_TAKE, ITER_ENUMERATE)
from cxlib.binary import (ast_bin, call_bin_in_text_out, decode_ast,
                          encode_ast, WIDE_COUNT)

THIS_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(THIS_DIR, '..', '..'))
CORPUS = os.path.join(REPO_ROOT, 'deps', 'cx-core-data', 'conformance', 'ast_bin.cxd')  # pinned (RULED: RS-12)

# KINDS_NOT_READ: none — the reader reads every node kind of §4.1
# (cx-binding-python#3); kept so a kind the reader lacks is listed, never
# dropped silently, and a non-empty list fails.
KINDS_NOT_READ: dict = {}


def _unframe(framed: bytes) -> bytes:
    assert len(framed) >= 4, f'framed buffer of {len(framed)} byte(s)'
    size = struct.unpack_from('<I', framed)[0]
    assert size == len(framed) - 4, f'frame size {size}, {len(framed) - 4} byte(s) follow'
    return framed[4:]


def _reencode(doc: Document) -> bytes:
    return _unframe(encode_ast(doc))


def _single_use_restored(payloads):
    # astb-034: a second walk raises CXER0105 (code.md); the reader restores
    # single_use on the decoded iterator
    it = decode_ast(payloads[0]).elements[0]
    assert isinstance(it, IteratorNode) and it.single_use and it.source_kind == ITER_ENUMERATE, it


def _iterator_round_trip(_payloads):
    # astb-035 / astb-036: memo and exhausted are not on the wire; an
    # iterator in §4.7's shape (take 2 over the materialized source (1, 2, 3))
    # re-encodes to the bytes it was decoded from and keeps its source
    src = IteratorNode(ITER_TAKE, [SequenceNode([Scalar('int', 1), Scalar('int', 2), Scalar('int', 3)]),
                                   Scalar('int', 2)])
    b = _reencode(Document(elements=[src]))
    doc = decode_ast(b)
    back = doc.elements[0]
    assert isinstance(back, IteratorNode) and back.source_kind == ITER_TAKE and len(back.source_args) == 2
    assert _reencode(doc) == b


def _render(payload: bytes) -> str:
    """libcx renders the bytes this encoder writes for the decoded payload."""
    return call_bin_in_text_out('cx_ast_bin_to_cx', encode_ast(decode_ast(payload))).strip()


def _unquote(s: str) -> str:
    """A case's out-text: a cx string literal '…' (with \\n) is unquoted."""
    s = s.strip()
    if len(s) >= 2 and s[0] == "'" and s[-1] == "'":
        return s[1:-1].replace('\\n', '\n')
    return s


def _path_terse(p):
    # canonical.md 2.12: a PathNode renders to its terse form; two equal
    # PathNodes re-encode to the same bytes
    assert _render(p[0]) == '[a $u/email]', _render(p[0])
    assert _render(p[2]) == '[a //user]', _render(p[2])
    assert _reencode(decode_ast(p[0])) == _reencode(decode_ast(p[1]))


def _path_prefix_compare(p):
    assert _render(p[0]) == '[a $t/member[= $_@role "lead"]]', _render(p[0])
    assert _reencode(decode_ast(p[0])) == p[0]


def _path_addresses(p):
    # cx:hash / cx:equal are cx's: the reader's part — two paths re-encode to
    # different bytes, one path decoded twice to the same bytes
    a, a2, b = (_reencode(decode_ast(x)) for x in p[:3])
    assert a != b and a == a2
    assert _render(p[2]) == '[a $u/name]', _render(p[2])


def _hole(p):
    assert _render(p[0]) == '[a $x]', _render(p[0])
    assert _reencode(decode_ast(p[0])) == p[0]


EVAL_CASES = {
    'astb-037-pathnode-canonical-emit-is-the-terse-form': _path_terse,
    'astb-040-pathnode-prefix-comparison-predicate-emits-as-written': _path_prefix_compare,
    'astb-042-pathnodes-differing-in-the-path-have-two-addresses': _path_addresses,
    'astb-043-tag-0x18-is-the-hole-node-not-reserved': _hole,
    'astb-034-iterator-single-use-second-walk-refuses': _single_use_restored,
    'astb-035-iterator-wire-carries-no-consumption-state': _iterator_round_trip,
    'astb-036-iterator-round-trip-keeps-its-source': _iterator_round_trip,
}

_HEX = re.compile(r'"([0-9a-f]{8,})"')
_MSG = re.compile(r"message='([^\n]*)")


def _run_case(c) -> None:
    s = c.sections
    cid = c.name.split()[0]
    payloads = [_unframe(bytes.fromhex(h)) for h in _HEX.findall(s.get('in_code', ''))]
    if cid in EVAL_CASES:
        EVAL_CASES[cid](payloads)
        return
    if s.get('out_ast_bin_hex'):
        want = bytes.fromhex(s['out_ast_bin_hex'].strip())
        core = ast_bin(s['in_cx'])
        assert core == want, f'libcx writes {core.hex()}, golden {want.hex()}'
        assert _reencode(decode_ast(want)) == want, 're-encode differs from the golden bytes'
    elif s.get('assert_ast_bin_roundtrip'):
        # a multi-document in-cx (astb-005): one ast_bin document per
        # `---`-separated document, each round-tripped
        for src in s['in_cx'].split('\n---\n'):
            core = ast_bin(src)
            assert _reencode(decode_ast(core)) == core, 're-encode differs from the bytes libcx wrote'
    elif not payloads:
        raise AssertionError('no byte form in the case: add it to EVAL_CASES with the reader\'s part')
    elif s.get('out_err'):
        try:
            decode_ast(payloads[0])
        except ValueError as e:
            m = _MSG.search(s['out_err'])
            assert m is None or m.group(1) in str(e), f'refused with {str(e)!r}; the case names {m.group(1)!r}'
        else:
            raise AssertionError(f"decoded; the case expects {s['out_err']!r}")
    else:
        if '$ast-emit-bytes' in s.get('in_code', ''):
            # the case asserts each decoded value re-emits its own bytes
            for i, p in enumerate(payloads):
                assert _reencode(decode_ast(p)) == p, f'payload {i}: re-encode differs'
            return
        assert len(payloads) == 1, f'{len(payloads)} payloads and a text answer: add the case to EVAL_CASES'
        got = _render(payloads[0])
        assert got == _unquote(s.get('out_text', '')).strip(), f'renders {got!r}, the case expects {s.get("out_text")!r}'


def test_ast_bin_conformance():
    if not os.path.exists(CORPUS):
        raise AssertionError(f'{CORPUS} not found -- run `make deps` (a pinned suite missing is a failure, never a skip)')
    cases = load_fixtures(CORPUS)
    assert cases, 'ast_bin.cxd: no cases'
    seen, failed, ran = set(), [], 0
    for c in cases:
        cid = c.name.split()[0]
        seen.add(cid)
        if cid in KINDS_NOT_READ:
            continue
        ran += 1
        try:
            _run_case(c)
        except Exception as e:  # collect every red case, then fail once
            failed.append(f'{cid}: {type(e).__name__}: {e}')
    stale = sorted(set(KINDS_NOT_READ) - seen)
    assert not stale, f'KINDS_NOT_READ names cases ast_bin.cxd no longer holds: {stale}'
    assert not failed, '\n'.join(failed)
    assert not KINDS_NOT_READ, f'cases built from node kinds this reader does not read: {sorted(KINDS_NOT_READ)}'
    print(f'  ast_bin.cxd: {ran} case(s) run, {len(KINDS_NOT_READ)} built from node kinds this reader does not read')


SIZES = (65535, 65536, 1000000)


def _wide_text(kind: str, n: int) -> str:
    if kind == 'element':
        return '[doc [rows ' + ' '.join(f'[r n={i}]' for i in range(n)) + ']]'
    if kind == 'sequence':
        return '[doc (' + ', '.join(str(i) for i in range(n)) + ')]'
    if kind == 'array':
        return '[doc [' + ', '.join(str(i) for i in range(n)) + ']]'
    return '[doc {' + ', '.join(f'k{i}: {i}' for i in range(n)) + '}]'


def _container(doc: Document):
    def walk(x):
        if isinstance(x, Element):
            if x.name == 'rows':
                return x
            for c in x.items:
                r = walk(c)
                if r is not None:
                    return r
        if isinstance(x, (SequenceNode, ArrayNode, MapNode)):
            return x
        return None
    for e in doc.elements:
        r = walk(e)
        if r is not None:
            return r
    raise AssertionError('no container in the decoded document')


def _count_and_last(x):
    if isinstance(x, Element):
        return len(x.items), x.items[-1].attrs[0].value
    if isinstance(x, (SequenceNode, ArrayNode)):
        return len(x.items), x.items[-1].value
    return len(x.entries), x.entries[-1].value.value


def test_reads_core_written_wide_containers():
    """libcx writes each container of 65,535, 65,536 and 1,000,000 children;
    this reader reads it back whole — the count and the last child equal what
    was written — the version byte is 11 exactly when a count passes 65,535,
    and the bytes re-encode unchanged."""
    want_type = {'element': Element, 'sequence': SequenceNode, 'array': ArrayNode, 'map': MapNode}
    for kind in ('element', 'sequence', 'array', 'map'):
        for n in SIZES:
            core = ast_bin(_wide_text(kind, n))
            assert core[0] == (11 if n > WIDE_COUNT else 6), f'{kind}-{n}: version {core[0]}'
            doc = decode_ast(core)
            c = _container(doc)
            assert type(c) is want_type[kind], f'{kind}-{n}: read back {type(c).__name__}'
            count, last = _count_and_last(c)
            assert (count, last) == (n, n - 1), f'{kind}-{n}: read back {count}, last {last}'
            assert _reencode(doc) == core, f'{kind}-{n}: re-encode differs from the bytes libcx wrote'


def test_encoder_never_wraps_a_count():
    """This encoder writes a container past 65,535 under its wide tag in a
    v11 envelope, and libcx reads it back whole."""
    for n in SIZES:
        doc = Document(elements=[Element('doc', items=[SequenceNode([Scalar('int', i) for i in range(n)])])])
        framed = encode_ast(doc)
        b = framed[4:]
        wide = n > WIDE_COUNT
        assert b[0] == (11 if wide else 6), f'n={n}: version {b[0]}'
        # envelope, then the element "doc" (tag, name, five OptStrings, two
        # u16 counts), then the sequence's tag
        hdr = (1 + 4 + 4 if wide else 1 + 2 + 2) + 1 + 4 + 3 + 5 + 2 + 2
        assert b[hdr] == (0x1A if wide else 0x0F), f'n={n}: tag 0x{b[hdr]:02x}'
        count, last = _count_and_last(_container(decode_ast(b)))
        assert (count, last) == (n, n - 1)
        txt = call_bin_in_text_out('cx_ast_bin_to_cx', framed)
        assert f', {n - 1})' in txt, f'n={n}: libcx does not read the sequence to {n - 1}'


REFUSALS = (
    # astb-044: the wide SequenceNode tag 0x1a in a v6 envelope
    ('0a00000006000001001a00000000', 'ast_bin: a wide container tag in a v6 envelope'),
    # astb-045: an element count of 1 with two elements after it
    ('230000000600000100010100000061000000000000000000010100000062000000000000000000',
     'ast_bin: 15 byte(s) after the last node of the document'),
    # astb-007: version 12
    ('2c0000000c0000010001050000006f7264657200000000000100020000006964010000003103000000696e7400000000',
     'ast_bin: unsupported version 12'),
    # a v11 document whose u32 element count says 1,000,000 with 6 bytes left
    ('0f0000000b0000000040420f00010100000061', 'ast_bin: the element count 1000000 exceeds the 6 byte(s) left'),
    # a v11 wide sequence whose u32 count says 70,000 with 1 byte left
    ('0f0000000b00000000010000001a7011010004', "ast_bin: a sequence's item count 70000 exceeds the 1 byte(s) left"),
    # a v6 sequence whose u16 count says 65,535 with no items
    ('0800000006000001000fffff', "ast_bin: a sequence's item count 65535 exceeds the 0 byte(s) left"),
    # a string whose length runs past the end is refused, not read short
    ('0d00000006000001000105000000616263', 'ast_bin: a string of 5 byte(s) exceeds the 3 byte(s) left'),
)


def test_refuses_what_the_bytes_do_not_hold():
    for h, want in REFUSALS:
        try:
            decode_ast(bytes.fromhex(h)[4:])
        except ValueError as e:
            assert want in str(e), f'refused with {str(e)!r}, want {want!r}'
        else:
            raise AssertionError(f'decoded {h}; want {want!r}')


def test_path_predicate_bodies():
    """A predicate body is read as the path parser reads it (§4.4): the
    retired infix / paren-call surface is refused, every other body is
    carried as written (cx-binding-python#3)."""
    from cxlib.binary import predicate_parse, PRED_RETIRED
    retired = ['@active=true', '@a = 1', '$_@a != 2', '@a=1 and @b=2', 'x or y',
               'count(*)', 'count(*) > 1', 'last()', 'position ()',
               'and [@a] [@b=1]', 'not [@a<3]']
    carried = ['3', '@active', '@!x', '$_position', '$_last', '= $_@role "lead"',
               '= $_position 2', 'and [@a] [@b]', 'not [@a]', 'user', '[$count $_/*]',
               '= $_@note "a and b"', 'and [foo] [@b=1]', '> [$count $_/*] 1']
    for b in retired:
        res, msg = predicate_parse(b)
        assert res == PRED_RETIRED and msg, (b, res, msg)
    for b in carried:
        assert predicate_parse(b)[0] != PRED_RETIRED, b


def test_table_record_round_trips_through_libcx():
    """libcx writes a table with a collection cell; this reader reads it as
    the element's table (not an item) and re-encodes libcx's bytes unchanged
    at version 9 (§4.8)."""
    from cxlib.ast import ElementTable
    core = ast_bin('[inv [table[sku::string tags]]\n  A (1, 2)\n  B (3)]')
    assert core[0] == 9, core[0]
    doc = decode_ast(core)
    t = doc.elements[0].table
    assert isinstance(t, ElementTable) and [(c.name, c.type_name) for c in t.cols] == [('sku', 'string'), ('tags', '')]
    assert len(t.rows) == 2 and isinstance(t.rows[0][1], SequenceNode) and doc.elements[0].items == []
    assert _reencode(doc) == core


def test_match_and_modify_encode_at_version_8():
    """A match (mode 0x02 with [of]; case / when / else arms) and a modify
    encode at version 8, read back unchanged, and libcx's reader takes the
    bytes (§4.5, §4.6)."""
    from cxlib.ast import (MatchNode, MatchArm, ModifyNode, ModifyAction, MATCH_SCRUTINEE_OF,
                           CASE_ARM, WHEN_ARM, ELSE_ARM, MODIFY_SET_ATTR, MODIFY_DELETE)
    m = MatchNode(MATCH_SCRUTINEE_OF, 'Status', '$s', [MatchArm(CASE_ARM, '200', None, '"OK"'),
                  MatchArm(WHEN_ARM, None, '>= $s 400', '"ERR"'), MatchArm(ELSE_ARM, None, None, '"?"')])
    mod = ModifyNode('$doc', '//x', [ModifyAction(MODIFY_SET_ATTR, 'a', '1'), ModifyAction(MODIFY_DELETE)])
    for n in (m, mod):
        b = encode_ast(Document(elements=[Element('a', items=[n])]))[4:]
        assert b[0] == 8, (type(n).__name__, b[0])
        d = decode_ast(b)
        assert _reencode(d) == b and d.elements[0].items[0] == n
        call_bin_in_text_out('cx_ast_bin_to_cx', encode_ast(d))  # libcx's reader takes them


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
