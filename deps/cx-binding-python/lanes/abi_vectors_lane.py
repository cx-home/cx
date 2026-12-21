#!/usr/bin/env python3
"""
lanes/abi_vectors_lane.py — cx-binding-python grades itself against the
published ABI test vectors (RULED: D75a, RS-31, cx-home/cx-private#1591).

The four active bindings left cx-private for their own repositories
(RULED: RS-12, RS-8); their four-way Layer-1 parity check
(`test-binding-api-parity`, against cx-private's now-retired
conformance/binding_api.cxd `[call ...]`/`[out-text ...]` mini syntax)
retired with them. D75a's ruling: cx PUBLISHES the ABI test vectors
instead, at conformance/abi.cxd (gradeable by `cx corpus` in the DOCUMENT
lane, cli.md section 3.11; also checked directly against libcx by
tests/abi/c_abi_test.c in cx-private). Each binding repository grades
ITSELF against the same file, in its own language, through its own
wrapper -- this is that lane for python.

This reads deps/cx-core-code/conformance/abi.cxd (fetched by `make deps`
per the deps.cxd pin) and drives every vector through cxlib's own public
API, not through ctypes/libcx directly -- the point is proving cxlib's
wrapper agrees with the ABI the vectors describe, the same way
c_abi_test.c proves libcx does.

This is a closed-vocabulary reader for exactly the section spellings
conformance/abi.cxd uses -- not a CX parser. A section combination this
lane does not recognize is reported as a failure by name (see
`_UNRECOGNIZED` below), never silently skipped, so a new vector shape
added to the corpus fails loudly here instead of passing having checked
nothing.

Run via `make lanes` or `make check` (see the Makefile). Exit 0 iff
every vector passed.
"""
from __future__ import annotations

import os
import re
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO_ROOT, "lang", "python"))

import cxlib  # noqa: E402
import cxlib.cx as cx  # noqa: E402

ABI_CXD_CANDIDATES = [
    os.path.join(REPO_ROOT, "deps", "cx-core-code", "conformance", "abi.cxd"),
]

SECTION_NAMES = [
    "in-cx", "in-xml", "in-json", "in-yaml", "in-csv",
    "in-a", "in-b", "in-data-bin-hex",
    "out-cx", "out-canonical", "out-hash", "out-hash-eq",
    "out-xml", "out-json", "out-yaml", "out-toml", "out-csv",
    "out-err", "out-data-bin-hex", "out-data-bin-plain-hex",
    "expected-decode-error",
]


class AbiCase:
    def __init__(self, case_id: str, sections: dict[str, str]):
        self.id = case_id
        self.sections = sections

    def get(self, name: str) -> str | None:
        return self.sections.get(name)


def parse_cases(text: str) -> list[AbiCase]:
    """Split on '[case id=...' markers and pull out every '[<name> [#
    ... #]]' raw block within each case's span -- the same closed-
    vocabulary scan tests/abi/c_abi_test.c's C reader performs, so both
    sides of the D75a ruling read the file identically."""
    starts = [m.start() for m in re.finditer(r"\[case id=(\S+)", text)]
    ids = [m.group(1) for m in re.finditer(r"\[case id=(\S+)", text)]
    cases = []
    for i, start in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else len(text)
        span = text[start:end]
        sections: dict[str, str] = {}
        for name in SECTION_NAMES:
            needle = f"[{name} [#"
            j = span.find(needle)
            if j < 0:
                continue
            body_start = j + len(needle)
            close = span.find("#]]", body_start)
            if close < 0:
                continue
            sections[name] = span[body_start:close].strip()
        cases.append(AbiCase(ids[i], sections))
    return cases


def _hex_decode_framed(hex_text: str) -> bytes:
    """The fixture hex convention (shared with vcx/grading/document.v and
    c_abi_test.c): whitespace and a trailing '# comment' per line are
    non-significant; the fixture records the payload with the
    [u32 LE size] framing prefix ALREADY STRIPPED, so this re-adds it."""
    payload = bytearray()
    for line in hex_text.splitlines():
        line = line.split("#", 1)[0]
        payload += bytes.fromhex("".join(line.split()))
    size = len(payload)
    return size.to_bytes(4, "little") + bytes(payload)


def _hex_encode_payload(framed: bytes) -> str:
    size = int.from_bytes(framed[:4], "little")
    return " ".join(f"{b:02X}" for b in framed[4:4 + size])


def _norm(s: str) -> str:
    return s.strip()


def _norm_csv(s: str) -> str:
    # cx_to_csv (and the tsv/psv siblings) emit RFC4180 CRLF; the fixture
    # records LF, the same normalization vcx/grading/document.v's own
    # out_csv comparison applies.
    return s.replace("\r\n", "\n").strip()


def _json_eq(a: str, b: str) -> bool:
    return "".join(a.split()) == "".join(b.split())


class AbiCheckFailed(Exception):
    pass


def check_case(c: AbiCase) -> None:
    in_cx = c.get("in-cx")
    in_xml = c.get("in-xml")
    in_json = c.get("in-json")
    in_csv = c.get("in-csv")
    in_yaml = c.get("in-yaml")
    in_a = c.get("in-a")
    in_b = c.get("in-b")
    in_hex = c.get("in-data-bin-hex")

    out_cx = c.get("out-cx")
    out_canonical = c.get("out-canonical")
    out_hash = c.get("out-hash")
    out_hash_eq = c.get("out-hash-eq")
    out_xml = c.get("out-xml")
    out_json = c.get("out-json")
    out_yaml = c.get("out-yaml")
    out_toml = c.get("out-toml")
    out_csv = c.get("out-csv")
    out_err = c.get("out-err")
    out_data_bin_hex = c.get("out-data-bin-hex")
    out_data_bin_plain_hex = c.get("out-data-bin-plain-hex")
    expected_decode_error = c.get("expected-decode-error")

    if in_a and in_b and out_hash_eq:
        got = cx.eq(in_a, in_b)
        want = _norm(out_hash_eq) == "true"
        if got != want:
            raise AbiCheckFailed(f"cx.eq mismatch: expected {want}, got {got}")
    elif in_hex and expected_decode_error:
        framed = _hex_decode_framed(in_hex)
        try:
            reader = cxlib.TableReader(data_bin=framed)
            reader.close()
            raise AbiCheckFailed("TableReader: expected a decode error, opened cleanly")
        except AbiCheckFailed:
            raise
        except Exception as e:  # noqa: BLE001 - the point is any binding-level refusal
            if _norm(expected_decode_error) not in str(e):
                raise AbiCheckFailed(
                    f"TableReader: error did not contain the expected text: {e}"
                ) from e
    elif in_hex and out_cx:
        framed = _hex_decode_framed(in_hex)
        got = cx.from_data_bin(framed)
        if _norm(got) != _norm(out_cx):
            raise AbiCheckFailed(f"from_data_bin mismatch\n  got: {got!r}\n  want: {out_cx!r}")
    elif in_cx and out_data_bin_hex:
        got_framed = cx.to_data_bin_chunked(in_cx)
        got_hex = _hex_encode_payload(got_framed)
        want_framed = _hex_decode_framed(out_data_bin_hex)
        want_hex = _hex_encode_payload(want_framed)
        if got_hex != want_hex:
            raise AbiCheckFailed("to_data_bin_chunked mismatch")
    elif in_cx and out_data_bin_plain_hex:
        got_framed = cx.to_data_bin(in_cx)
        got_hex = _hex_encode_payload(got_framed)
        want_framed = _hex_decode_framed(out_data_bin_plain_hex)
        want_hex = _hex_encode_payload(want_framed)
        if got_hex != want_hex:
            raise AbiCheckFailed("to_data_bin mismatch")
    elif in_xml and out_err:
        try:
            cx.xml_to_cx(in_xml)
            raise AbiCheckFailed("xml_to_cx: expected an error, parse succeeded")
        except AbiCheckFailed:
            raise
        except Exception as e:  # noqa: BLE001
            if _norm(out_err) not in str(e):
                raise AbiCheckFailed(f"xml_to_cx: error did not contain expected text: {e}") from e
    elif in_yaml and out_err:
        try:
            cx.yaml_to_cx(in_yaml)
            raise AbiCheckFailed("yaml_to_cx: expected an error, parse succeeded")
        except AbiCheckFailed:
            raise
        except Exception as e:  # noqa: BLE001
            if _norm(out_err) not in str(e):
                raise AbiCheckFailed(f"yaml_to_cx: error did not contain expected text: {e}") from e
    elif in_xml and out_cx:
        got = cx.xml_to_cx(in_xml)
        if _norm(got) != _norm(out_cx):
            raise AbiCheckFailed(f"xml_to_cx mismatch\n  got: {got!r}\n  want: {out_cx!r}")
    elif in_json and out_cx:
        got = cx.json_to_cx(in_json)
        if _norm(got) != _norm(out_cx):
            raise AbiCheckFailed(f"json_to_cx mismatch\n  got: {got!r}\n  want: {out_cx!r}")
    elif in_csv and out_cx:
        got = cx.from_csv(in_csv)
        if _norm(got) != _norm(out_cx):
            raise AbiCheckFailed(f"from_csv mismatch\n  got: {got!r}\n  want: {out_cx!r}")
    elif in_cx and out_csv:
        got = cx.to_csv(in_cx)
        if _norm_csv(got) != _norm_csv(out_csv):
            raise AbiCheckFailed(f"to_csv mismatch\n  got: {got!r}\n  want: {out_csv!r}")
    elif in_cx and out_xml:
        got = cx.to_xml(in_cx)
        if _norm(got) != _norm(out_xml):
            raise AbiCheckFailed(f"to_xml mismatch\n  got: {got!r}\n  want: {out_xml!r}")
    elif in_cx and out_json:
        got = cx.to_json(in_cx)
        if not _json_eq(got, out_json):
            raise AbiCheckFailed(f"to_json mismatch\n  got: {got!r}\n  want: {out_json!r}")
    elif in_cx and out_yaml:
        got = cx.to_yaml(in_cx)
        if _norm(got) != _norm(out_yaml):
            raise AbiCheckFailed(f"to_yaml mismatch\n  got: {got!r}\n  want: {out_yaml!r}")
    elif in_cx and out_toml:
        got = cx.to_toml(in_cx)
        if _norm(got) != _norm(out_toml):
            raise AbiCheckFailed(f"to_toml mismatch\n  got: {got!r}\n  want: {out_toml!r}")
    elif in_cx and out_canonical:
        got = cx.canonical(in_cx)
        if _norm(got) != _norm(out_canonical):
            raise AbiCheckFailed(f"canonical mismatch\n  got: {got!r}\n  want: {out_canonical!r}")
    elif in_cx and out_hash:
        got = cx.hash(in_cx)
        if _norm(got) != _norm(out_hash):
            raise AbiCheckFailed(f"hash mismatch\n  got: {got!r}\n  want: {out_hash!r}")
    elif in_cx and out_cx:
        got = cx.fmt(in_cx)
        if _norm(got) != _norm(out_cx):
            raise AbiCheckFailed(f"fmt mismatch\n  got: {got!r}\n  want: {out_cx!r}")
    else:
        raise AbiCheckFailed(
            "no cxlib entry point recognized for this case's section "
            "combination -- this lane's vocabulary needs a new arm"
        )


def main() -> int:
    path = None
    for candidate in ABI_CXD_CANDIDATES:
        if os.path.exists(candidate):
            path = candidate
            break
    if path is None:
        print(
            "abi_vectors_lane: conformance/abi.cxd not found under deps/cx-core-code "
            "-- run `make deps` first (see deps.cxd)",
            file=sys.stderr,
        )
        return 2

    text = open(path, encoding="utf-8").read()
    cases = parse_cases(text)
    if not cases:
        print(
            f"abi_vectors_lane: parsed zero [case id=...] elements out of {path} "
            "-- the reader's markers no longer match the file",
            file=sys.stderr,
        )
        return 2

    n_failed = 0
    for c in cases:
        try:
            check_case(c)
            print(f"ok   abi-vector {c.id}")
        except AbiCheckFailed as e:
            n_failed += 1
            print(f"FAIL {c.id}: {e}", file=sys.stderr)

    print(f"abi vectors: {len(cases) - n_failed}/{len(cases)} passed "
          f"({path}, RULED: D75a, RS-31)")
    return 1 if n_failed else 0


if __name__ == "__main__":
    sys.exit(main())
