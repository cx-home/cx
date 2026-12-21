package cxlib

import (
	"encoding/binary"
	"strings"
	"testing"
)

// iterator_test.go Tier-1 binding wrapper for Go.
//
// W3f scope: synthetic IteratorNode round-trip via the ast_bin
// encoder/decoder. True lazy-pull via a C ABI `cx_iterator_pull` export
// lands in a follow-on spec change; this milestone covers wire transport +
// binding-side IteratorNode type surface.
//
// The W3c renderer (V core) materialises iterators at the host emit
// boundary — `EvalCode` returns a rendered string, never an
// IteratorNode directly. This test exercises the lower-level ast_bin
// codec where Iterator values are observable as a transport between
// CX-aware consumers (cxbin payloads, persisted caches).

// ── construction + identity ────────────────────────────────────

func TestIteratorNodeConstruction(t *testing.T) {
	it := &IteratorNode{
		SourceKind: IterRange,
		SourceArgs: []Node{
			&ScalarNode{DataType: "int", Value: int64(0)},
			&ScalarNode{DataType: "int", Value: int64(10)},
			&ScalarNode{DataType: "int", Value: int64(1)},
		},
	}
	if it.SourceKind != IterRange {
		t.Errorf("SourceKind = %d, want %d", it.SourceKind, IterRange)
	}
	if it.KindName() != "iter_range" {
		t.Errorf("KindName = %q, want iter_range", it.KindName())
	}
	if len(it.SourceArgs) != 3 {
		t.Errorf("SourceArgs len = %d, want 3", len(it.SourceArgs))
	}
	if it.SingleUse {
		t.Errorf("SingleUse default should be false")
	}
}

func TestIteratorNodeIdentityEqualityOQ4(t *testing.T) {
	// pointer-identity equality. Two distinct
	// *IteratorNode values are unequal even with matching shape.
	a := &IteratorNode{SourceKind: IterRange}
	b := &IteratorNode{SourceKind: IterRange}
	if a == b {
		t.Errorf("expected pointer-distinct iterators to compare unequal")
	}
	if a != a {
		t.Errorf("identity comparison broken")
	}
}

func TestIteratorNodeSingleUseRewalkBlocked(t *testing.T) {
	// single-use iterator can't be reset.
	it := &IteratorNode{
		SourceKind: IterRange,
		SingleUse:  true,
		Memo: []Node{
			&ScalarNode{DataType: "int", Value: int64(1)},
			&ScalarNode{DataType: "int", Value: int64(2)},
		},
	}
	out := it.Materialize()
	if len(out) != 2 {
		t.Fatalf("first walk got %d items, want 2", len(out))
	}
	if err := it.Reset(); err == nil {
		t.Errorf("expected error on single-use Reset()")
	} else if !strings.Contains(err.Error(), "single-use") {
		t.Errorf("error message %q lacks 'single-use'", err.Error())
	}
}

func TestIteratorNodeMultiUseReset(t *testing.T) {
	it := &IteratorNode{
		SourceKind: IterRange,
		Memo: []Node{
			&ScalarNode{DataType: "int", Value: int64(1)},
			&ScalarNode{DataType: "int", Value: int64(2)},
		},
	}
	out1 := it.Materialize()
	if err := it.Reset(); err != nil {
		t.Fatalf("unexpected Reset error: %v", err)
	}
	// After reset Exhausted is sticky but walk pointer is rewound.
	it.Exhausted = false
	out2 := it.Materialize()
	if len(out1) != 2 || len(out2) != 2 {
		t.Errorf("multi-use re-walk lengths = (%d, %d), want (2, 2)",
			len(out1), len(out2))
	}
}

// ── ast_bin round-trip ─────────────────────────────────────────────

func wrapDoc(n Node) *Document {
	return &Document{Elements: []Node{n}}
}

// stripFrame strips the [u32 LE size] frame from encodeAST output so
// it matches the input shape decodeAST expects.
func stripFrame(framed []byte) []byte {
	size := binary.LittleEndian.Uint32(framed[:4])
	return framed[4 : 4+size]
}

func TestIteratorRoundTripRange(t *testing.T) {
	src := &IteratorNode{
		SourceKind: IterRange,
		SourceArgs: []Node{
			&ScalarNode{DataType: "int", Value: int64(0)},
			&ScalarNode{DataType: "int", Value: int64(10)},
			&ScalarNode{DataType: "int", Value: int64(2)},
		},
	}
	doc, err := decodeAST(stripFrame(encodeAST(wrapDoc(src))))
	if err != nil {
		t.Fatalf("decodeAST: %v", err)
	}
	out, ok := doc.Elements[0].(*IteratorNode)
	if !ok {
		t.Fatalf("decoded type = %T, want *IteratorNode", doc.Elements[0])
	}
	if out.SourceKind != IterRange {
		t.Errorf("SourceKind = %d, want %d", out.SourceKind, IterRange)
	}
	if len(out.SourceArgs) != 3 {
		t.Errorf("SourceArgs len = %d, want 3", len(out.SourceArgs))
	}
	// Memo NOT preserved; decoded iterator starts fresh.
	if out.Materialize() != nil && len(out.Materialize()) != 0 {
		t.Errorf("decoded Memo should be empty (memo resets on decode)")
	}
	// identity NOT preserved across the wire.
	if out == src {
		t.Errorf("expected new pointer after wire round-trip")
	}
}

func TestIteratorRoundTripSingleUseFlag(t *testing.T) {
	// single_use byte must round-trip verbatim.
	src := &IteratorNode{
		SourceKind: IterMap,
		SingleUse:  true,
		// iter_map's shape is [source_iter, lambda] (ast-bin.md §4.7)
		SourceArgs: []Node{&ScalarNode{DataType: "int", Value: int64(1)}, &ScalarNode{DataType: "int", Value: int64(2)}},
	}
	doc, err := decodeAST(stripFrame(encodeAST(wrapDoc(src))))
	if err != nil {
		t.Fatalf("decodeAST: %v", err)
	}
	out := doc.Elements[0].(*IteratorNode)
	if !out.SingleUse {
		t.Errorf("SingleUse lost across wire")
	}
	if out.SourceKind != IterMap {
		t.Errorf("SourceKind = %d, want IterMap", out.SourceKind)
	}
}

func TestIteratorRoundTripNestedClosure(t *testing.T) {
	// combinator slot-1 closure is an EvalDirective and
	// round-trips through ast_bin via the existing tag 0x0E.
	innerIter := &IteratorNode{
		SourceKind: IterRange,
		// iter_range's shape is [start, stop, step] (ast-bin.md §4.7)
		SourceArgs: []Node{
			&ScalarNode{DataType: "int", Value: int64(0)},
			&ScalarNode{DataType: "int", Value: int64(3)},
			&ScalarNode{DataType: "int", Value: int64(1)},
		},
	}
	closure := &EvalDirectiveNode{
		Name:  "fn",
		Attrs: []Attr{{Name: "x", Value: "x", DataType: ""}},
		Items: []Node{&ScalarNode{DataType: "int", Value: int64(42)}},
	}
	src := &IteratorNode{
		SourceKind: IterMap,
		SourceArgs: []Node{innerIter, closure},
	}
	doc, err := decodeAST(stripFrame(encodeAST(wrapDoc(src))))
	if err != nil {
		t.Fatalf("decodeAST: %v", err)
	}
	out := doc.Elements[0].(*IteratorNode)
	if out.SourceKind != IterMap {
		t.Errorf("outer SourceKind = %d, want IterMap", out.SourceKind)
	}
	if len(out.SourceArgs) != 2 {
		t.Fatalf("SourceArgs len = %d, want 2", len(out.SourceArgs))
	}
	nested, ok := out.SourceArgs[0].(*IteratorNode)
	if !ok {
		t.Fatalf("nested arg[0] type = %T, want *IteratorNode", out.SourceArgs[0])
	}
	if nested.SourceKind != IterRange {
		t.Errorf("nested SourceKind = %d, want IterRange", nested.SourceKind)
	}
	closureOut, ok := out.SourceArgs[1].(*EvalDirectiveNode)
	if !ok {
		t.Fatalf("closure arg[1] type = %T, want *EvalDirectiveNode", out.SourceArgs[1])
	}
	if closureOut.Name != "fn" {
		t.Errorf("closure name = %q, want fn", closureOut.Name)
	}
}

func TestIteratorRoundTripAllW3aW3cKinds(t *testing.T) {
	// ast-bin.md §4.7: every kind in the source_kind byte table (0x00..0x0D)
	// round-trips at its wire byte with its argument shape; a kind with no
	// row (iter_none, iter_chain, iter_reduce) has no wire image — the
	// encoder writes the reserved byte 0xFF and the decoder refuses it.
	for wire, k := range iterWire {
		wire, k := wire, k
		t.Run(IterKindName(k), func(t *testing.T) {
			lo, _ := iterKindArgBounds(k)
			args := make([]Node, lo)
			for i := range args {
				args[i] = &ScalarNode{DataType: "int", Value: int64(i)}
			}
			framed := encodeAST(wrapDoc(&IteratorNode{SourceKind: k, SourceArgs: args}))
			b := stripFrame(framed)
			if got := b[6]; got != byte(wire) {
				t.Fatalf("wire byte 0x%02x, want 0x%02x", got, wire)
			}
			doc, err := decodeAST(b)
			if err != nil {
				t.Fatalf("decodeAST: %v", err)
			}
			out, ok := doc.Elements[0].(*IteratorNode)
			if !ok {
				t.Fatalf("type = %T, want *IteratorNode", doc.Elements[0])
			}
			if out.SourceKind != k || len(out.SourceArgs) != lo {
				t.Errorf("read back %s with %d args, want %s with %d", IterKindName(out.SourceKind), len(out.SourceArgs), IterKindName(k), lo)
			}
		})
	}
	for _, k := range []IteratorSourceKind{IterNone, IterChain, IterReduce} {
		b := stripFrame(encodeAST(wrapDoc(&IteratorNode{SourceKind: k, SourceArgs: []Node{&ScalarNode{DataType: "int", Value: int64(1)}}})))
		if b[6] != 0xFF {
			t.Errorf("%s: wire byte 0x%02x, want the reserved 0xFF", IterKindName(k), b[6])
		}
		if _, err := decodeAST(b); err == nil {
			t.Errorf("%s: decoded a reserved source_kind", IterKindName(k))
		}
	}
}

// TestIteratorDecodeRejectsAnArgumentCountOutsideItsShape: astb-044 —
// iter_take (0x03) with zero arguments is refused at decode.
func TestIteratorDecodeRejectsAnArgumentCountOutsideItsShape(t *testing.T) {
	_, err := decodeAST([]byte{0x06, 0x00, 0x00, 0x01, 0x00, 0x16, 0x03, 0x00, 0x00, 0x00})
	if err == nil || !strings.Contains(err.Error(), "IteratorNode iter_take takes exactly 2 source argument(s), got 0") {
		t.Fatalf("err = %v, want the iter_take shape refusal", err)
	}
}

// ── error path ─────────────────────────────────────────────

func TestIteratorDecodeRejectsUnknownKindOrdinal(t *testing.T) {
	// Hand-craft a buffer with kind byte 0xFF — reserved (ast-bin.md §4.7
	// defines 0x00..0x0D). Decoder MUST reject (astb-032).
	buf := []byte{}
	buf = append(buf, 0x05)       // version
	buf = append(buf, 0x00, 0x00) // prolog count = 0
	buf = append(buf, 0x01, 0x00) // element count = 1
	buf = append(buf, 0x16)       // Iterator tag
	buf = append(buf, 0xFF)       // bogus source_kind ordinal
	buf = append(buf, 0x00)       // single_use
	buf = append(buf, 0x00, 0x00) // source_args_count = 0

	_, err := decodeAST(buf)
	if err == nil {
		t.Fatalf("expected error on unknown ordinal 0xFF")
	}
	if !strings.Contains(err.Error(), "reserved IteratorNode source_kind 0xff") {
		t.Errorf("error message %q lacks the reserved source_kind 0xff", err.Error())
	}
}
