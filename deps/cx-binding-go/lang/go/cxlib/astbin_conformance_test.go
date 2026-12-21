package cxlib

// The ast_bin reader against cx-core-data's conformance/ast_bin.cxd and
// spec/03-approved/core/ast-bin.md §2, §4.1, §4.2, §4.3, §4.7, §7
// (cx-binding-go#3, opened by cx-core-data#84).
//
// The corpus is read from the pinned cx-core-data checkout
// (deps/cx-core-data, RULED: RS-7, RS-12); a missing corpus is a failure,
// never a skip. Every case is a byte case for this reader:
//
//   - out-ast-bin-hex (golden): the payload decodes, and this binding's
//     encoder writes the same bytes back;
//   - assert-ast-bin-roundtrip with no golden: the bytes libcx writes for
//     the case's in-cx decode, and this encoder writes them back unchanged;
//   - in-code over a $bytes:from-hex buffer: an out-err case is refused
//     (with the core's message when the case names one); an out-text case
//     decodes, re-encodes to the same bytes when the case asserts that, and
//     a bare decode renders the case's text through libcx.
//
// astbEvalCases are the cases whose expected output is cx's evaluation of
// the decoded value (a second walk, the canonical text of a path) rather
// than the reader's: the reader's part of each — the bytes decode, with the
// property the case turns on — is checked here; the rest is cx-core-code's.
// astbKindsNotRead lists cases built from node kinds this reader does not
// read — empty since cx-binding-go#4 (PathNode 0x13, MatchNode 0x14,
// ModifyNode 0x15, the table record 0x17); a non-empty list fails.

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"testing"
)

// astbKindsNotRead: none — the reader reads every node kind of §4.1
// (cx-binding-go#4). Kept so a kind the reader lacks is listed, never
// dropped silently.
var astbKindsNotRead = map[string]string{}

// astbEvalCases: the reader's part of a case whose expected output is cx's
// evaluation of the decoded value.
var astbEvalCases = map[string]func(t *testing.T, payloads [][]byte){
	// a second walk raises CXER0105 (code.md): the reader restores single_use
	"astb-034-iterator-single-use-second-walk-refuses": func(t *testing.T, payloads [][]byte) {
		doc := astbDecodeOK(t, payloads[0])
		it, ok := doc.Elements[0].(*IteratorNode)
		if !ok || !it.SingleUse || it.SourceKind != IterEnumerate {
			t.Fatalf("decoded %#v, want a single-use iter_enumerate", doc.Elements[0])
		}
	},
	// memo / exhausted are not on the wire: an iterator libcx writes for a
	// cx expression decodes and re-encodes to the same bytes
	"astb-035-iterator-wire-carries-no-consumption-state": astbIteratorRoundTrip,
	"astb-036-iterator-round-trip-keeps-its-source":       astbIteratorRoundTrip,
	// canonical.md 2.12: a PathNode renders to its terse form, and two equal
	// PathNodes re-encode to the same bytes (libcx renders the bytes this
	// encoder writes)
	"astb-037-pathnode-canonical-emit-is-the-terse-form": func(t *testing.T, p [][]byte) {
		astbRendersAs(t, p[0], "[a $u/email]")
		astbRendersAs(t, p[2], "[a //user]")
		if !bytes.Equal(astbReencode(t, p[0]), astbReencode(t, p[1])) {
			t.Fatalf("two equal PathNodes re-encode to different bytes")
		}
	},
	"astb-040-pathnode-prefix-comparison-predicate-emits-as-written": func(t *testing.T, p [][]byte) {
		astbRendersAs(t, p[0], `[a $t/member[= $_@role "lead"]]`)
		if !bytes.Equal(astbReencode(t, p[0]), p[0]) {
			t.Fatalf("re-encode differs")
		}
	},
	// two PathNodes differing only in the path are two values (cx:hash /
	// cx:equal are cx's): the reader's part — they re-encode to different
	// bytes, the same path decoded twice to the same bytes, and $u/name
	// renders as itself
	"astb-042-pathnodes-differing-in-the-path-have-two-addresses": func(t *testing.T, p [][]byte) {
		a, a2, b := astbReencode(t, p[0]), astbReencode(t, p[1]), astbReencode(t, p[2])
		if bytes.Equal(a, b) || !bytes.Equal(a, a2) {
			t.Fatalf("$u/email and $u/name: equal=%v; $u/email twice: equal=%v", bytes.Equal(a, b), bytes.Equal(a, a2))
		}
		astbRendersAs(t, p[2], "[a $u/name]")
	},
	"astb-043-tag-0x18-is-the-hole-node-not-reserved": func(t *testing.T, p [][]byte) {
		astbRendersAs(t, p[0], "[a $x]")
		if !bytes.Equal(astbReencode(t, p[0]), p[0]) {
			t.Fatalf("re-encode differs")
		}
	},
}

// astbReencode decodes a payload and re-encodes it (frame stripped).
func astbReencode(t *testing.T, payload []byte) []byte {
	t.Helper()
	return stripFrame(encodeAST(astbDecodeOK(t, payload)))
}

// astbRendersAs: libcx renders the bytes this encoder writes for the
// decoded payload as want.
func astbRendersAs(t *testing.T, payload []byte, want string) {
	t.Helper()
	got, err := astBinToCx(encodeAST(astbDecodeOK(t, payload)))
	if err != nil {
		t.Fatalf("libcx renders the re-encoded document: %v", err)
	}
	if strings.TrimSpace(got) != strings.TrimSpace(want) {
		t.Fatalf("renders %q, want %q", got, want)
	}
}

// astbUnquote reads a case's out-text: a cx string literal '…' (with \n)
// is unquoted; anything else is the text itself.
func astbUnquote(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return strings.ReplaceAll(s[1:len(s)-1], `\n`, "\n")
	}
	return s
}

// astbIteratorRoundTrip: an iterator built by hand in §4.7's shape (take 2
// over the materialized source (1, 2, 3)) re-encodes to the bytes it was
// decoded from, and carries its source program.
func astbIteratorRoundTrip(t *testing.T, _ [][]byte) {
	t.Helper()
	src := &IteratorNode{SourceKind: IterTake, SourceArgs: []Node{
		&SequenceNode{Items: []Node{
			&ScalarNode{DataType: "int", Value: int64(1)},
			&ScalarNode{DataType: "int", Value: int64(2)},
			&ScalarNode{DataType: "int", Value: int64(3)},
		}},
		&ScalarNode{DataType: "int", Value: int64(2)},
	}}
	b := stripFrame(encodeAST(wrapDoc(src)))
	doc := astbDecodeOK(t, b)
	back, ok := doc.Elements[0].(*IteratorNode)
	if !ok || back.SourceKind != IterTake || len(back.SourceArgs) != 2 {
		t.Fatalf("decoded %#v, want iter_take over two arguments", doc.Elements[0])
	}
	if got := stripFrame(encodeAST(doc)); !bytes.Equal(got, b) {
		t.Fatalf("re-encode differs:\n got %x\nwant %x", got, b)
	}
}

func astbCorpusPath(t *testing.T) string {
	t.Helper()
	_, thisFile, _, _ := runtime.Caller(0)
	dir := filepath.Dir(thisFile)
	for i := 0; i < 8; i++ {
		candidate := filepath.Join(dir, "deps", "cx-core-data", "conformance", "ast_bin.cxd")
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
		dir = filepath.Dir(dir)
	}
	t.Fatalf("deps/cx-core-data/conformance/ast_bin.cxd not found from %s -- run `make deps` (a pinned suite missing is a failure, never a skip)", filepath.Dir(thisFile))
	return ""
}

func astbDecodeOK(t *testing.T, payload []byte) *Document {
	t.Helper()
	doc, err := decodeAST(payload)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	return doc
}

// astbUnframe strips the [u32 LE size] header of a framed buffer (ast-bin.md
// §1); the size must match the bytes that follow.
func astbUnframe(t *testing.T, framed []byte) []byte {
	t.Helper()
	if len(framed) < 4 {
		t.Fatalf("framed buffer of %d byte(s)", len(framed))
	}
	size := binary.LittleEndian.Uint32(framed[:4])
	if int(size) != len(framed)-4 {
		t.Fatalf("frame size %d, %d byte(s) follow", size, len(framed)-4)
	}
	return framed[4:]
}

var astbHexLit = regexp.MustCompile(`"([0-9a-f]{8,})"`)
var astbErrMessage = regexp.MustCompile(`message='([^\n]*)`)

func TestASTBinConformance(t *testing.T) {
	cases, err := LoadFixtures(astbCorpusPath(t))
	if err != nil {
		t.Fatalf("load ast_bin.cxd: %v", err)
	}
	if len(cases) == 0 {
		t.Fatalf("ast_bin.cxd: no cases")
	}
	var ran, notRead []string
	seen := map[string]bool{}
	for _, c := range cases {
		id := strings.Fields(c.Name)[0]
		seen[id] = true
		if why, ok := astbKindsNotRead[id]; ok {
			notRead = append(notRead, id+" ("+why+")")
			continue
		}
		ran = append(ran, id)
		c := c
		t.Run(id, func(t *testing.T) { astbRunCase(t, c) })
	}
	for id := range astbKindsNotRead {
		if !seen[id] {
			t.Errorf("astbKindsNotRead names %s, which ast_bin.cxd no longer holds", id)
		}
	}
	sort.Strings(notRead)
	t.Logf("ast_bin.cxd: %d case(s) run, %d built from node kinds this reader does not read: %s", len(ran), len(notRead), strings.Join(notRead, ", "))
	if len(notRead) != 0 {
		t.Errorf("cases built from node kinds this reader does not read: %s", strings.Join(notRead, ", "))
	}
}

func astbRunCase(t *testing.T, c FixtureCase) {
	s := c.Sections
	id := strings.Fields(c.Name)[0]
	var payloads [][]byte
	for _, m := range astbHexLit.FindAllStringSubmatch(s["in_code"], -1) {
		raw, err := hex.DecodeString(m[1])
		if err != nil {
			t.Fatalf("in-code hex: %v", err)
		}
		payloads = append(payloads, astbUnframe(t, raw))
	}
	if fn, ok := astbEvalCases[id]; ok {
		fn(t, payloads)
		return
	}
	switch {
	case s["out_ast_bin_hex"] != "":
		want, err := hex.DecodeString(strings.TrimSpace(s["out_ast_bin_hex"]))
		if err != nil {
			t.Fatalf("out-ast-bin-hex: %v", err)
		}
		// libcx writes the golden bytes for in-cx (the corpus's own claim,
		// held here so the binding and the core are read against one file)
		core, err := ToAstBin(s["in_cx"])
		if err != nil {
			t.Fatalf("libcx ToAstBin: %v", err)
		}
		if !bytes.Equal(core, want) {
			t.Fatalf("libcx writes %x, golden %x", core, want)
		}
		doc := astbDecodeOK(t, want)
		if got := stripFrame(encodeAST(doc)); !bytes.Equal(got, want) {
			t.Fatalf("re-encode differs from the golden bytes:\n got %x\nwant %x", got, want)
		}
	case s["assert_ast_bin_roundtrip"] != "":
		// a multi-document in-cx (astb-005) is one ast_bin document per
		// `---`-separated document, each round-tripped
		for _, src := range strings.Split(s["in_cx"], "\n---\n") {
			core, err := ToAstBin(src)
			if err != nil {
				t.Fatalf("libcx ToAstBin: %v", err)
			}
			doc := astbDecodeOK(t, core)
			if got := stripFrame(encodeAST(doc)); !bytes.Equal(got, core) {
				t.Fatalf("re-encode differs from the bytes libcx wrote:\n got %x\nwant %x", got, core)
			}
		}
	case len(payloads) == 0:
		t.Fatalf("no byte form in the case (no golden, no round-trip, no in-code hex): add it to astbEvalCases with the reader's part")
	case s["out_err"] != "":
		_, err := decodeAST(payloads[0])
		if err == nil {
			t.Fatalf("decoded; the case expects %q", s["out_err"])
		}
		if m := astbErrMessage.FindStringSubmatch(s["out_err"]); m != nil && !strings.Contains(err.Error(), m[1]) {
			t.Fatalf("refused with %q; the case names %q", err.Error(), m[1])
		}
	default:
		if strings.Contains(s["in_code"], "$ast-emit-bytes") {
			// the case asserts each decoded value re-emits its own bytes
			for i, p := range payloads {
				if got := astbReencode(t, p); !bytes.Equal(got, p) {
					t.Fatalf("payload %d: re-encode differs:\n got %x\nwant %x", i, got, p)
				}
			}
			return
		}
		if len(payloads) != 1 {
			t.Fatalf("%d payloads and a text answer: add the case to astbEvalCases with the reader's part", len(payloads))
		}
		astbRendersAs(t, payloads[0], astbUnquote(s["out_text"]))
	}
}
