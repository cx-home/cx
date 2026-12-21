package cxlib

// cx-binding-go#3 (cx-core-data#84; ast-bin.md §2, §4.1): a container of
// more than 65,535 children travels ast_bin whole — the core writes it under
// a wide tag (0x19 Element, 0x1A SequenceNode, 0x1B ArrayNode, 0x1C MapNode)
// with u32 counts in a version-11 envelope, and this reader reads it back
// with every child; one of 65,535 or fewer keeps its 16-bit tag. A count
// that disagrees with the bytes that follow is refused, never read short.

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"strings"
	"testing"
)

var astbWideSizes = []int{65535, 65536, 1000000}

// astbWideText is the cx text of one container of n children whose last
// child is n-1: an element of n ints, a sequence, an array, a map.
func astbWideText(kind string, n int) string {
	var b strings.Builder
	b.Grow(n * 12)
	switch kind {
	case "element":
		b.WriteString("[doc [rows")
		for i := 0; i < n; i++ {
			fmt.Fprintf(&b, " [r n=%d]", i)
		}
		b.WriteString("]]")
	case "sequence", "array":
		open, close := "(", ")"
		if kind == "array" {
			open, close = "[", "]"
		}
		b.WriteString("[doc " + open)
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteString(", ")
			}
			fmt.Fprintf(&b, "%d", i)
		}
		b.WriteString(close + "]")
	case "map":
		b.WriteString("[doc {")
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteString(", ")
			}
			fmt.Fprintf(&b, "k%d: %d", i, i)
		}
		b.WriteString("}]")
	}
	return b.String()
}

// astbContainer finds the one container node of a decoded wide document.
func astbContainer(t *testing.T, doc *Document) Node {
	t.Helper()
	var walk func(n Node) Node
	walk = func(n Node) Node {
		switch x := n.(type) {
		case *Element:
			if x.Name == "rows" {
				return x
			}
			for _, c := range x.Items {
				if r := walk(c); r != nil {
					return r
				}
			}
		case *SequenceNode, *ArrayNode, *MapNode:
			return x
		}
		return nil
	}
	for _, e := range doc.Elements {
		if r := walk(e); r != nil {
			return r
		}
	}
	t.Fatalf("no container in the decoded document")
	return nil
}

// astbCountAndLast is the container's child count and its last child's
// integer (the element's last [r n=…], or the last item / entry value).
func astbCountAndLast(t *testing.T, n Node) (int, int64) {
	t.Helper()
	asInt := func(x Node) int64 {
		s, ok := x.(*ScalarNode)
		if !ok {
			t.Fatalf("last child %T, want a scalar", x)
		}
		v, ok := s.Value.(int64)
		if !ok {
			t.Fatalf("last child value %T %v, want int64", s.Value, s.Value)
		}
		return v
	}
	switch x := n.(type) {
	case *Element:
		last := x.Items[len(x.Items)-1].(*Element)
		v, ok := last.Attrs[0].Value.(int64)
		if !ok {
			t.Fatalf("last element attr %T, want int64", last.Attrs[0].Value)
		}
		return len(x.Items), v
	case *SequenceNode:
		return len(x.Items), asInt(x.Items[len(x.Items)-1])
	case *ArrayNode:
		return len(x.Items), asInt(x.Items[len(x.Items)-1])
	case *MapNode:
		return len(x.Entries), asInt(x.Entries[len(x.Entries)-1].Value)
	}
	t.Fatalf("container %T", n)
	return 0, 0
}

// TestASTBinReadsCoreWrittenWideContainers: libcx writes each container of
// 65,535, 65,536 and 1,000,000 children; this reader reads it back whole —
// the count and the last child equal what was written — the version byte is
// 11 exactly when a count passes 65,535, and the bytes re-encode unchanged.
func TestASTBinReadsCoreWrittenWideContainers(t *testing.T) {
	wantKind := map[string]string{"element": "*cxlib.Element", "sequence": "*cxlib.SequenceNode", "array": "*cxlib.ArrayNode", "map": "*cxlib.MapNode"}
	for _, kind := range []string{"element", "sequence", "array", "map"} {
		for _, n := range astbWideSizes {
			kind, n := kind, n
			t.Run(fmt.Sprintf("%s-%d", kind, n), func(t *testing.T) {
				core, err := ToAstBin(astbWideText(kind, n))
				if err != nil {
					t.Fatalf("libcx ToAstBin: %v", err)
				}
				wantVersion := byte(6)
				if n > wideCount {
					wantVersion = 11
				}
				if core[0] != wantVersion {
					t.Fatalf("libcx wrote version %d, want %d", core[0], wantVersion)
				}
				doc, err := decodeAST(core)
				if err != nil {
					t.Fatalf("decode: %v", err)
				}
				c := astbContainer(t, doc)
				if got := fmt.Sprintf("%T", c); got != wantKind[kind] {
					t.Fatalf("read back %s, want %s", got, wantKind[kind])
				}
				count, last := astbCountAndLast(t, c)
				if count != n || last != int64(n-1) {
					t.Fatalf("read back %d children, last %d; wrote %d, last %d", count, last, n, n-1)
				}
				if got := stripFrame(encodeAST(doc)); !bytes.Equal(got, core) {
					t.Fatalf("re-encode differs from the bytes libcx wrote (%d vs %d bytes)", len(got), len(core))
				}
			})
		}
	}
}

// TestASTBinEncoderNeverWrapsACount: this encoder writes a container past
// 65,535 under its wide tag in a v11 envelope, and libcx reads it back whole.
func TestASTBinEncoderNeverWrapsACount(t *testing.T) {
	for _, n := range astbWideSizes {
		items := make([]Node, n)
		for i := range items {
			items[i] = &ScalarNode{DataType: "int", Value: int64(i)}
		}
		doc := &Document{Elements: []Node{&Element{Name: "doc", Items: []Node{&SequenceNode{Items: items}}}}}
		framed := encodeAST(doc)
		b := stripFrame(framed)
		wantVersion, wantTag := byte(6), byte(0x0F)
		if n > wideCount {
			wantVersion, wantTag = 11, 0x1A
		}
		if b[0] != wantVersion {
			t.Fatalf("n=%d: version %d, want %d", n, b[0], wantVersion)
		}
		back, err := decodeAST(b)
		if err != nil {
			t.Fatalf("n=%d: decode: %v", n, err)
		}
		count, last := astbCountAndLast(t, astbContainer(t, back))
		if count != n || last != int64(n-1) {
			t.Fatalf("n=%d: read back %d, last %d", n, count, last)
		}
		// libcx reads what this encoder wrote: its text holds every item
		txt, err := astBinToCx(framed)
		if err != nil {
			t.Fatalf("n=%d: libcx reads the binding's bytes: %v", n, err)
		}
		if !strings.Contains(txt, fmt.Sprintf(", %d)", n-1)) {
			t.Fatalf("n=%d: libcx's text does not end the sequence at %d", n, n-1)
		}
		// envelope (version + two counts: u16 at v6, u32 at v11), then the
		// element "doc": tag, String name, five OptStrings, attr and child
		// counts (u16: one child), then the sequence's tag
		hdr := 1 + 2 + 2
		if n > wideCount {
			hdr = 1 + 4 + 4
		}
		hdr += 1 + 4 + 3 + 5 + 2 + 2
		if b[hdr] != wantTag {
			t.Fatalf("n=%d: container tag 0x%02x, want 0x%02x", n, b[hdr], wantTag)
		}
	}
}

func astbHexPayload(t *testing.T, framedHex string) []byte {
	t.Helper()
	raw, err := hex.DecodeString(framedHex)
	if err != nil {
		t.Fatal(err)
	}
	return astbUnframe(t, raw)
}

// TestASTBinRefusesWhatTheBytesDoNotHold: §2 and §4.1's refusals.
func TestASTBinRefusesWhatTheBytesDoNotHold(t *testing.T) {
	cases := []struct {
		name, hex, want string
	}{
		// astb-044: the wide SequenceNode tag 0x1a in a v6 envelope
		{"wide tag in a v6 envelope", "0a00000006000001001a00000000", "ast_bin: a wide container tag in a v6 envelope"},
		// astb-045: an element count of 1 with two elements after it
		{"bytes after the last node", "230000000600000100010100000061000000000000000000010100000062000000000000000000", "ast_bin: 15 byte(s) after the last node of the document"},
		// astb-007: version 12
		{"a newer version", "2c0000000c0000010001050000006f7264657200000000000100020000006964010000003103000000696e7400000000", "ast_bin: unsupported version 12"},
		// a v11 document whose element count (u32) says 1,000,000 with 6 bytes left
		{"a document count larger than the bytes left", "0f0000000b0000000040420f00010100000061", "ast_bin: the element count 1000000 exceeds the 6 byte(s) left"},
		// a v11 wide sequence whose u32 count says 70,000 with 1 byte left
		{"a wide count larger than the bytes left", "0f0000000b00000000010000001a7011010004", "ast_bin: a sequence's item count 70000 exceeds the 1 byte(s) left"},
		// a v6 sequence whose u16 count says 65,535 with no items
		{"a 16-bit count larger than the bytes left", "0800000006000001000fffff", "ast_bin: a sequence's item count 65535 exceeds the 0 byte(s) left"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			raw, err := hex.DecodeString(c.hex)
			if err != nil {
				t.Fatalf("hex: %v", err)
			}
			_, err = decodeAST(raw[4:])
			if err == nil {
				t.Fatalf("decoded; want %q", c.want)
			}
			if !strings.Contains(err.Error(), c.want) {
				t.Fatalf("refused with %q, want %q", err.Error(), c.want)
			}
		})
	}
}
