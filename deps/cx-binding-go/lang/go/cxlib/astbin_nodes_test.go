package cxlib

// cx-binding-go#4: PathNode, MatchNode, ModifyNode and the table record
// (ast-bin.md §4.4–§4.6, §4.8) — what conformance/ast_bin.cxd does not
// spell out case by case.

import (
	"bytes"
	"testing"
)

// TestPathPredicateBodies: a predicate body is read as the path parser
// reads it (§4.4): the retired infix / paren-call surface is refused, every
// other body is carried as written.
func TestPathPredicateBodies(t *testing.T) {
	retired := []string{
		"@active=true", "@a = 1", "$_@a != 2", "@a=1 and @b=2", "x or y",
		"count(*)", "count(*) > 1", "last()", "position ()",
		"and [@a] [@b=1]", "not [@a<3]",
	}
	carried := []string{
		"3", "@active", "@!x", "$_position", "$_last", `= $_@role "lead"`,
		"= $_position 2", "and [@a] [@b]", "not [@a]", "user", "[$count $_/*]",
		`= $_@note "a and b"`, "and [foo] [@b=1]", "> [$count $_/*] 1",
	}
	for _, p := range retired {
		if res, msg := predicateParse(p); res != predRetired || msg == "" {
			t.Errorf("%q: %v %q, want the retired surface refused", p, res, msg)
		}
	}
	for _, p := range carried {
		if res, _ := predicateParse(p); res == predRetired {
			t.Errorf("%q: refused as retired, want it carried", p)
		}
	}
}

// TestNewKindsRoundTripThroughLibcx: libcx writes a table (with a
// collection cell) for cx text; this reader reads it as the element's table,
// not an item, and re-encodes libcx's bytes unchanged at version 9. (Path,
// match and modify values come from programs, not data text: their core
// bytes are the corpus's, astb-019, astb-022, astb-029.)
func TestNewKindsRoundTripThroughLibcx(t *testing.T) {
	cases := []struct {
		src     string
		version byte
		check   func(d *Document) bool
	}{
		{"[inv [table[sku::string tags]]\n  A (1, 2)\n  B (3)]", 9, func(d *Document) bool {
			tb := d.Elements[0].(*Element).Table
			if tb == nil || len(tb.Cols) != 2 || tb.Cols[0].TypeName != "string" || tb.Cols[1].TypeName != "" || len(tb.Rows) != 2 {
				return false
			}
			_, seq := tb.Rows[0][1].(*SequenceNode)
			return seq && len(d.Elements[0].(*Element).Items) == 0
		}},
	}
	for _, c := range cases {
		core, err := ToAstBin(c.src)
		if err != nil {
			t.Fatalf("%q: libcx: %v", c.src, err)
		}
		if core[0] != c.version {
			t.Fatalf("%q: libcx wrote version %d, want %d", c.src, core[0], c.version)
		}
		doc, err := decodeAST(core)
		if err != nil {
			t.Fatalf("%q: decode: %v", c.src, err)
		}
		if !c.check(doc) {
			t.Fatalf("%q: decoded %#v", c.src, doc.Elements[0])
		}
		if got := stripFrame(encodeAST(doc)); !bytes.Equal(got, core) {
			t.Fatalf("%q: re-encode differs:\n got %x\nwant %x", c.src, got, core)
		}
	}
}

// TestNewKindsEncoderEnvelope: the encoder writes version 8 for a match or
// a modify, the bytes read back unchanged, and libcx's reader takes them.
func TestNewKindsEncoderEnvelope(t *testing.T) {
	s := func(v string) *string { return &v }
	m := &MatchNode{Mode: MatchScrutineeOf, OfType: s("Status"), Scrutinee: s("$s"), Arms: []MatchArm{
		{Kind: CaseArm, Pattern: s("200"), Body: `"OK"`},
		{Kind: WhenArm, Guard: s(">= $s 400"), Body: `"ERR"`},
		{Kind: ElseArm, Body: `"?"`},
	}}
	mod := &ModifyNode{Doc: s("$doc"), Focus: s("//x"), Actions: []ModifyAction{
		{Kind: ModifySetAttr, Name: s("a"), Value: s("1")}, {Kind: ModifyDelete},
	}}
	for _, n := range []Node{m, mod} {
		b := stripFrame(encodeAST(&Document{Elements: []Node{&Element{Name: "a", Items: []Node{n}}}}))
		if b[0] != 8 {
			t.Fatalf("%T: version %d, want 8", n, b[0])
		}
		d, err := decodeAST(b)
		if err != nil {
			t.Fatalf("%T: %v", n, err)
		}
		if got := stripFrame(encodeAST(d)); !bytes.Equal(got, b) {
			t.Fatalf("%T: re-encode differs", n)
		}
		// libcx's reader takes the bytes this encoder wrote
		if _, err := astBinToCx(encodeAST(d)); err != nil {
			t.Fatalf("%T: libcx refuses the bytes: %v", n, err)
		}
	}
}
