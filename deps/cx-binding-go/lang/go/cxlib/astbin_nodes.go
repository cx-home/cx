package cxlib

// The ast_bin node kinds of spec/03-approved/core/ast-bin.md §4.4–§4.6 and
// the Element table record of §4.8 (cx-binding-go#4): PathNode (0x13),
// MatchNode (0x14), ModifyNode (0x15) and the table record (0x17). Their
// expression slots carry source text as written (the verbatim-source
// convention of §4.4–§4.6); the advisory source / loc fields are not on
// the wire.

import (
	"fmt"
	"strconv"
	"strings"
)

// ── PathNode (§4.4) ──────────────────────────────────────────────────────────

// PathForm is a PathNode's form byte (§4.4).
type PathForm uint8

const (
	PathDescendant PathForm = 0x00 // //user
	PathAbsolute   PathForm = 0x01 // /root/item
	PathRelative   PathForm = 0x02 // item/name
	PathBinding    PathForm = 0x03 // $u/email
)

var pathFormNames = [...]string{"descendant", "absolute", "relative", "binding"}

// PathNode is the first-class Path value kind (ast_bin tag 0x13).
type PathNode struct {
	Form PathForm
	// Binding is the bound identifier without its `$` — present iff Form is
	// PathBinding.
	Binding *string
	Steps   []PathStep
	// Predicates are the trailing top-level predicates on the whole path,
	// each body as written, without its brackets.
	Predicates []string
}

func (n *PathNode) cxNode() {}

// PathStep is one step of a PathNode (§4.4).
type PathStep struct {
	// Axis is §4.4's axis byte: 0x00 child .. 0x0B attribute.
	Axis uint8
	// NodeTestKind is §4.4's node-test byte: 0x00 Name, 0x01 `*`,
	// 0x02 `*:Local`, 0x03 `Prefix:*`, 0x04 node(), 0x05 text(),
	// 0x06 element(), 0x07 attribute().
	NodeTestKind uint8
	// NodeTestName is the name for kinds 0x00, 0x02, 0x03; "" otherwise.
	NodeTestName string
	// Binding is the step's `(bind $name)` identifier without its `$`.
	Binding *string
	// Predicates are the step's predicates, each body as written.
	Predicates []string
}

// ── MatchNode (§4.5) ─────────────────────────────────────────────────────────

// MatchMode is a MatchNode's mode byte (§4.5).
type MatchMode uint8

const (
	MatchScrutinee     MatchMode = 0x00
	MatchPredicateOnly MatchMode = 0x01
	MatchScrutineeOf   MatchMode = 0x02 // scrutinee mode with an `[of TypeName]` clause
)

// MatchNode is the multi-arm `[?match]` value kind (ast_bin tag 0x14).
type MatchNode struct {
	Mode MatchMode
	// OfType is the `[of TypeName]` type name — present iff Mode is
	// MatchScrutineeOf.
	OfType *string
	// Scrutinee is the scrutinee's source text — present iff Mode is
	// MatchScrutinee or MatchScrutineeOf.
	Scrutinee *string
	Arms      []MatchArm
}

func (n *MatchNode) cxNode() {}

// MatchArmKind is a MatchArm's arm_kind byte (§4.5).
type MatchArmKind uint8

const (
	CaseArm MatchArmKind = 0x00 // [case …]
	WhenArm MatchArmKind = 0x01 // [when …]
	ElseArm MatchArmKind = 0x02 // [else …], at most one and the last
)

var matchArmNames = [...]string{"case_arm", "when_arm", "else_arm"}

// MatchArm is one arm of a MatchNode (§4.5): Pattern present iff Kind is
// CaseArm; Guard optional on a case arm, required on a when arm, absent on
// an else arm.
type MatchArm struct {
	Kind    MatchArmKind
	Pattern *string
	Guard   *string
	Body    string
}

// ── ModifyNode (§4.6) ────────────────────────────────────────────────────────

// ModifyNode is the pure-functional update value kind (ast_bin tag 0x15).
type ModifyNode struct {
	// Doc is the document expression's source text; absent on the
	// pipeline-implicit one-head form.
	Doc *string
	// Focus is the CXPath focus expression's source text.
	Focus   *string
	Actions []ModifyAction
}

func (n *ModifyNode) cxNode() {}

// ModifyActionKind is a ModifyAction's action_kind byte (§4.6).
type ModifyActionKind uint8

const (
	ModifySet          ModifyActionKind = 0x00
	ModifyDelete       ModifyActionKind = 0x01
	ModifyUsing        ModifyActionKind = 0x02
	ModifyRename       ModifyActionKind = 0x03
	ModifySetAttr      ModifyActionKind = 0x04
	ModifyDeleteAttr   ModifyActionKind = 0x05
	ModifyAppend       ModifyActionKind = 0x06
	ModifyPrepend      ModifyActionKind = 0x07
	ModifyInsertBefore ModifyActionKind = 0x08
	ModifyInsertAfter  ModifyActionKind = 0x09
	ModifyReplace      ModifyActionKind = 0x0A
)

var modifyActionNames = [...]string{"set", "delete", "using", "rename", "set-attr", "delete-attr", "append", "prepend", "insert-before", "insert-after", "replace"}

// ModifyAction is one action of a ModifyNode (§4.6 validity matrix): Name
// present iff the kind is rename, set-attr or delete-attr; Value present
// iff the kind is set, using, set-attr, append, prepend, insert-before,
// insert-after or replace.
type ModifyAction struct {
	Kind  ModifyActionKind
	Name  *string
	Value *string
}

func modifyHasName(k ModifyActionKind) bool {
	return k == ModifyRename || k == ModifySetAttr || k == ModifyDeleteAttr
}

func modifyHasValue(k ModifyActionKind) bool {
	return k != ModifyDelete && k != ModifyRename && k != ModifyDeleteAttr
}

// ── the Element table record (§4.8) ──────────────────────────────────────────

// ElementTable is an Element's pooled `[table[…]]` payload (ast_bin table
// record, tag 0x17, version 9): declared columns and rows of cells. A cell
// is a *ScalarNode of data_type int, float, bool, null or string, or a
// *SequenceNode, *ArrayNode or *MapNode.
type ElementTable struct {
	Cols []TableColumn
	Rows [][]Node
}

// TableColumn is a declared table column: TypeName is the canonical long
// type name, "" for an undeclared (string-default) column.
type TableColumn struct {
	Name     string
	TypeName string
}

// ── reading ──────────────────────────────────────────────────────────────────

func readStrings(b *binBuf, n int) ([]string, error) {
	out := make([]string, 0, n)
	for i := 0; i < n; i++ {
		s, err := b.str()
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, nil
}

// readPathPredicates reads n predicate bodies and refuses one in the
// retired infix / paren-call surface (§4.4, astb-041).
func readPathPredicates(b *binBuf, n int) ([]string, error) {
	preds, err := readStrings(b, n)
	if err != nil {
		return nil, err
	}
	for _, p := range preds {
		if res, msg := predicateParse(p); res == predRetired {
			return nil, fmt.Errorf("ast_bin: PathNode predicate %s: %s", p, msg)
		}
	}
	return preds, nil
}

func readPathNode(b *binBuf) (Node, error) {
	formByte, err := b.u8()
	if err != nil {
		return nil, err
	}
	if formByte > uint8(PathBinding) {
		return nil, fmt.Errorf("ast_bin: invalid PathNode form byte 0x%02x (expected 0x00..0x03)", formByte)
	}
	form := PathForm(formByte)
	binding, err := b.optstr()
	if err != nil {
		return nil, err
	}
	// form / binding consistency (astb-020, astb-021)
	if form == PathBinding && binding == nil {
		return nil, fmt.Errorf("ast_bin: PathNode form=binding requires binding present")
	}
	if form != PathBinding && binding != nil {
		return nil, fmt.Errorf("ast_bin: PathNode form=%s forbids binding (saw present=1)", pathFormNames[form])
	}
	stepCount, err := b.count(false, "a PathNode's step count")
	if err != nil {
		return nil, err
	}
	steps := make([]PathStep, 0, stepCount)
	for i := 0; i < stepCount; i++ {
		axis, err := b.u8()
		if err != nil {
			return nil, err
		}
		if axis > 0x0B {
			return nil, fmt.Errorf("ast_bin: invalid PathStep axis byte 0x%02x (expected 0x00..0x0B)", axis)
		}
		kind, err := b.u8()
		if err != nil {
			return nil, err
		}
		if kind > 0x07 {
			return nil, fmt.Errorf("ast_bin: invalid PathStep node_test_kind byte 0x%02x (expected 0x00..0x07)", kind)
		}
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		if kind == 0x01 || kind >= 0x04 {
			name = "" // a kind test carries no name (§4.4)
		}
		sb, err := b.optstr()
		if err != nil {
			return nil, err
		}
		pc, err := b.count(false, "a PathStep's predicate count")
		if err != nil {
			return nil, err
		}
		preds, err := readPathPredicates(b, pc)
		if err != nil {
			return nil, err
		}
		steps = append(steps, PathStep{Axis: axis, NodeTestKind: kind, NodeTestName: name, Binding: sb, Predicates: preds})
	}
	pc, err := b.count(false, "a PathNode's predicate count")
	if err != nil {
		return nil, err
	}
	preds, err := readPathPredicates(b, pc)
	if err != nil {
		return nil, err
	}
	return &PathNode{Form: form, Binding: binding, Steps: steps, Predicates: preds}, nil
}

func readMatchNode(b *binBuf) (Node, error) {
	modeByte, err := b.u8()
	if err != nil {
		return nil, err
	}
	if modeByte > uint8(MatchScrutineeOf) {
		return nil, fmt.Errorf("ast_bin: invalid MatchNode mode byte 0x%02x (expected 0x00 scrutinee, 0x01 predicate-only, or 0x02 scrutinee+[of])", modeByte)
	}
	mode := MatchMode(modeByte)
	var ofType *string
	if mode == MatchScrutineeOf {
		// the [of] slot is written only under mode 0x02 (§4.5)
		if ofType, err = b.optstr(); err != nil {
			return nil, err
		}
		if ofType == nil {
			return nil, fmt.Errorf("ast_bin: MatchNode mode=scrutinee+[of] requires the [of] type present")
		}
	}
	scrutinee, err := b.optstr()
	if err != nil {
		return nil, err
	}
	if mode != MatchPredicateOnly && scrutinee == nil {
		return nil, fmt.Errorf("ast_bin: MatchNode mode=scrutinee requires scrutinee present")
	}
	if mode == MatchPredicateOnly && scrutinee != nil {
		return nil, fmt.Errorf("ast_bin: MatchNode mode=predicate-only forbids scrutinee (saw present=1)")
	}
	armCount, err := b.count(false, "a MatchNode's arm count")
	if err != nil {
		return nil, err
	}
	arms := make([]MatchArm, 0, armCount)
	for i := 0; i < armCount; i++ {
		kindByte, err := b.u8()
		if err != nil {
			return nil, err
		}
		if kindByte > uint8(ElseArm) {
			return nil, fmt.Errorf("ast_bin: invalid MatchArm arm_kind byte 0x%02x (expected 0x00..0x02)", kindByte)
		}
		kind := MatchArmKind(kindByte)
		pattern, err := b.optstr()
		if err != nil {
			return nil, err
		}
		guard, err := b.optstr()
		if err != nil {
			return nil, err
		}
		switch {
		case kind == CaseArm && pattern == nil:
			return nil, fmt.Errorf("ast_bin: MatchArm arm_kind=case_arm requires pattern present")
		case kind != CaseArm && pattern != nil:
			return nil, fmt.Errorf("ast_bin: MatchArm arm_kind=%s forbids pattern (saw present=1)", matchArmNames[kind])
		case kind == WhenArm && guard == nil:
			return nil, fmt.Errorf("ast_bin: MatchArm arm_kind=when_arm requires guard present (the :when predicate body)")
		case kind == ElseArm && guard != nil:
			return nil, fmt.Errorf("ast_bin: MatchArm arm_kind=else_arm forbids guard (saw present=1)")
		}
		body, err := b.str()
		if err != nil {
			return nil, err
		}
		if kind == ElseArm && i != armCount-1 {
			return nil, fmt.Errorf("ast_bin: MatchNode :else arm must be last (saw else_arm at index %d of %d)", i, armCount)
		}
		if mode == MatchPredicateOnly && kind == CaseArm {
			return nil, fmt.Errorf("ast_bin: MatchNode mode=predicate-only forbids :case arms (saw case_arm at index %d)", i)
		}
		arms = append(arms, MatchArm{Kind: kind, Pattern: pattern, Guard: guard, Body: body})
	}
	return &MatchNode{Mode: mode, OfType: ofType, Scrutinee: scrutinee, Arms: arms}, nil
}

func readModifyNode(b *binBuf) (Node, error) {
	doc, err := b.optstr()
	if err != nil {
		return nil, err
	}
	focus, err := b.optstr()
	if err != nil {
		return nil, err
	}
	n, err := b.count(false, "a ModifyNode's action count")
	if err != nil {
		return nil, err
	}
	actions := make([]ModifyAction, 0, n)
	for i := 0; i < n; i++ {
		kindByte, err := b.u8()
		if err != nil {
			return nil, err
		}
		if kindByte > uint8(ModifyReplace) {
			return nil, fmt.Errorf("ast_bin: invalid ModifyAction action_kind byte 0x%02x at index %d (expected 0x00..0x0A)", kindByte, i)
		}
		kind := ModifyActionKind(kindByte)
		name, err := b.optstr()
		if err != nil {
			return nil, err
		}
		value, err := b.optstr()
		if err != nil {
			return nil, err
		}
		kn := modifyActionNames[kind]
		switch {
		case modifyHasName(kind) && name == nil:
			return nil, fmt.Errorf("ast_bin: ModifyAction action_kind=%s requires name present (at action index %d)", kn, i)
		case !modifyHasName(kind) && name != nil:
			return nil, fmt.Errorf("ast_bin: ModifyAction action_kind=%s forbids name (saw present=1 at action index %d)", kn, i)
		case modifyHasValue(kind) && value == nil:
			return nil, fmt.Errorf("ast_bin: ModifyAction action_kind=%s requires value present (at action index %d)", kn, i)
		case !modifyHasValue(kind) && value != nil:
			return nil, fmt.Errorf("ast_bin: ModifyAction action_kind=%s forbids value (saw present=1 at action index %d)", kn, i)
		}
		actions = append(actions, ModifyAction{Kind: kind, Name: name, Value: value})
	}
	return &ModifyNode{Doc: doc, Focus: focus, Actions: actions}, nil
}

// readTableRecord reads the table record body after its 0x17 tag (§4.8).
func readTableRecord(b *binBuf, version uint8) (*ElementTable, error) {
	colCount, err := b.count(false, "a table record's column count")
	if err != nil {
		return nil, err
	}
	cols := make([]TableColumn, 0, colCount)
	for i := 0; i < colCount; i++ {
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		typeName, err := b.str()
		if err != nil {
			return nil, err
		}
		cols = append(cols, TableColumn{Name: name, TypeName: typeName})
	}
	rowCount, err := b.count(true, "a table record's row count")
	if err != nil {
		return nil, err
	}
	rows := make([][]Node, 0, rowCount)
	for r := 0; r < rowCount; r++ {
		cellCount, err := b.u16()
		if err != nil {
			return nil, err
		}
		if int(cellCount) != colCount {
			return nil, fmt.Errorf("ast_bin: table row %d carries %d cells; header declares %d columns", r, cellCount, colCount)
		}
		row := make([]Node, 0, cellCount)
		for c := 0; c < int(cellCount); c++ {
			n, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			// a cell is a scalar of the five base kinds or a collection,
			// refused loudly otherwise (astb-017, astb-018)
			switch x := n.(type) {
			case *ScalarNode:
				switch x.DataType {
				case "int", "float", "bool", "null", "string":
				default:
					return nil, fmt.Errorf("ast_bin: table row %d cell %d: a Scalar cell of data_type %s (cells are int, float, bool, null or string; §4.8)", r, c, x.DataType)
				}
			case *SequenceNode, *ArrayNode, *MapNode:
			default:
				return nil, fmt.Errorf("ast_bin: table row %d cell %d: a %T is not a table cell (§4.8)", r, c, n)
			}
			row = append(row, n)
		}
		rows = append(rows, row)
	}
	return &ElementTable{Cols: cols, Rows: rows}, nil
}

// ── writing ──────────────────────────────────────────────────────────────────

func (w *binWriter) optstrp(s *string) {
	if s == nil {
		w.u8(0)
		return
	}
	w.u8(1)
	w.str(*s)
}

func (w *binWriter) pathNode(x *PathNode) {
	w.u8(0x13)
	w.u8(uint8(x.Form))
	w.optstrp(x.Binding)
	w.cnt16(len(x.Steps), "a PathNode's step count")
	for _, s := range x.Steps {
		w.u8(s.Axis)
		w.u8(s.NodeTestKind)
		w.str(s.NodeTestName)
		w.optstrp(s.Binding)
		w.cnt16(len(s.Predicates), "a PathStep's predicate count")
		for _, p := range s.Predicates {
			w.str(p)
		}
	}
	w.cnt16(len(x.Predicates), "a PathNode's predicate count")
	for _, p := range x.Predicates {
		w.str(p)
	}
}

func (w *binWriter) matchNode(x *MatchNode) {
	w.u8(0x14)
	w.u8(uint8(x.Mode))
	if x.Mode == MatchScrutineeOf {
		w.optstrp(x.OfType)
	}
	w.optstrp(x.Scrutinee)
	w.cnt16(len(x.Arms), "a MatchNode's arm count")
	for _, a := range x.Arms {
		w.u8(uint8(a.Kind))
		w.optstrp(a.Pattern)
		w.optstrp(a.Guard)
		w.str(a.Body)
	}
}

func (w *binWriter) modifyNode(x *ModifyNode) {
	w.u8(0x15)
	w.optstrp(x.Doc)
	w.optstrp(x.Focus)
	w.cnt16(len(x.Actions), "a ModifyNode's action count")
	for _, a := range x.Actions {
		w.u8(uint8(a.Kind))
		w.optstrp(a.Name)
		w.optstrp(a.Value)
	}
}

func (w *binWriter) tableRecord(t *ElementTable) {
	w.u8(0x17)
	w.cnt16(len(t.Cols), "a table record's column count")
	for _, c := range t.Cols {
		w.str(c.Name)
		w.str(c.TypeName)
	}
	w.u32(uint32(len(t.Rows)))
	for _, row := range t.Rows {
		w.cnt16(len(row), "a table record row's cell count")
		for _, cell := range row {
			w.node(cell)
		}
	}
}

// ── the envelope ─────────────────────────────────────────────────────────────

// docFeatures are the extensions a document's nodes need (ast-bin.md §2).
type docFeatures struct{ wide, decl, table, v8 bool }

func (f *docFeatures) scan(nodes []Node) {
	for _, n := range nodes {
		switch x := n.(type) {
		case *Element:
			items := len(x.Items)
			if x.Table != nil {
				f.table = true
				items++
				for _, row := range x.Table.Rows {
					f.scan(row)
				}
			}
			if len(x.Attrs) > wideCount || items > wideCount {
				f.wide = true
			}
			f.scan(x.Items)
		case *SequenceNode:
			if len(x.Items) > wideCount {
				f.wide = true
			}
			f.scan(x.Items)
		case *ArrayNode:
			if len(x.Items) > wideCount {
				f.wide = true
			}
			f.scan(x.Items)
		case *MapNode:
			if len(x.Entries) > wideCount {
				f.wide = true
			}
			for _, e := range x.Entries {
				if e.Decl != "" {
					f.decl = true
				} else if e.Value != nil {
					f.scan([]Node{e.Value})
				}
			}
		case *CXDirectiveNode:
			f.scan(x.Items)
		case *BlockContentNode:
			f.scan(x.Items)
		case *EvalDirectiveNode:
			f.scan(x.Items)
		case *IteratorNode:
			f.scan(x.SourceArgs)
		case *PathNode, *MatchNode, *ModifyNode:
			f.v8 = true
		}
	}
}

// envelopeVersion is the lowest version byte that carries the document
// (ast-bin.md §2): 11 wide containers / counts, 10 a declaration-only map
// entry, 9 a table record, 8 a PathNode / MatchNode / ModifyNode, else 6.
func envelopeVersion(doc *Document) uint8 {
	var f docFeatures
	f.scan(doc.Prolog)
	f.scan(doc.Elements)
	switch {
	case f.wide || len(doc.Prolog) > wideCount || len(doc.Elements) > wideCount:
		return 11
	case f.decl:
		return 10
	case f.table:
		return 9
	case f.v8:
		return 8
	}
	return 6
}

// ── predicate bodies (§4.4) ──────────────────────────────────────────────────

// predRes is the path parser's answer for a predicate body: a notation atom
// it promotes, a body it carries as written, or a body in the RETIRED infix /
// paren-call surface (grammar [132]–[134]) it refuses.
type predRes int

const (
	predOK      predRes = iota // an atomic template
	predErr                    // not an atomic template: carried as written
	predRetired                // the retired surface: refused (astb-041)
)

type predCursor struct {
	src []byte
	pos int
}

func (c *predCursor) atEnd() bool { return c.pos >= len(c.src) }
func (c *predCursor) peek() byte {
	if c.pos < len(c.src) {
		return c.src[c.pos]
	}
	return 0
}
func (c *predCursor) peekAt(off int) byte {
	if c.pos+off < len(c.src) {
		return c.src[c.pos+off]
	}
	return 0
}
func (c *predCursor) advance() {
	if c.pos < len(c.src) {
		c.pos++
	}
}
func (c *predCursor) skipWS() {
	for !c.atEnd() {
		switch c.peek() {
		case ' ', '\t', '\n', '\r':
			c.advance()
			continue
		}
		break
	}
}

func predNameStart(b byte) bool { return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' }
func predNameCont(b byte) bool  { return predNameStart(b) || (b >= '0' && b <= '9') || b == '-' }

func (c *predCursor) readName() string {
	start := c.pos
	if c.atEnd() || !predNameStart(c.peek()) {
		return ""
	}
	c.advance()
	for !c.atEnd() && predNameCont(c.peek()) {
		c.advance()
	}
	return string(c.src[start:c.pos])
}

// readInt reads a non-negative integer literal; ok false when none.
func (c *predCursor) readInt() (int64, bool) {
	start := c.pos
	for !c.atEnd() && c.peek() >= '0' && c.peek() <= '9' {
		c.advance()
	}
	if c.pos == start {
		return 0, false
	}
	n, err := strconv.ParseInt(string(c.src[start:c.pos]), 10, 64)
	if err != nil {
		return 1 << 62, true // past int64: a positive position
	}
	return n, true
}

func (c *predCursor) readOp() (string, bool) {
	if c.atEnd() {
		return "", false
	}
	switch c.peek() {
	case '=':
		c.advance()
		return "=", true
	case '!':
		if c.peekAt(1) == '=' {
			c.advance()
			c.advance()
			return "!=", true
		}
		return "", false
	case '<', '>':
		op := string(c.peek())
		c.advance()
		if !c.atEnd() && c.peek() == '=' {
			c.advance()
			op += "="
		}
		return op, true
	}
	return "", false
}

func (c *predCursor) readRHS() bool {
	c.skipWS()
	if c.atEnd() {
		return false
	}
	b := c.peek()
	if b == '"' || b == '\'' {
		c.advance()
		for !c.atEnd() && c.peek() != b {
			if c.peek() == '\\' {
				c.advance()
				if !c.atEnd() {
					c.advance()
				}
				continue
			}
			c.advance()
		}
		if c.atEnd() {
			return false
		}
		c.advance()
		return true
	}
	if (b >= '0' && b <= '9') || b == '-' || b == '+' {
		if b == '-' || b == '+' {
			c.advance()
		}
		digit := false
		for !c.atEnd() && c.peek() >= '0' && c.peek() <= '9' {
			c.advance()
			digit = true
		}
		if !c.atEnd() && c.peek() == '.' {
			c.advance()
			for !c.atEnd() && c.peek() >= '0' && c.peek() <= '9' {
				c.advance()
				digit = true
			}
		}
		return digit
	}
	if predNameStart(b) {
		return c.readName() != ""
	}
	return false
}

func predLeadsWord(src, word string) bool {
	t := strings.TrimSpace(src)
	if !strings.HasPrefix(t, word) || len(t) <= len(word) {
		return false
	}
	switch t[len(word)] {
	case ' ', '\t', '\n', '[':
		return true
	}
	return false
}

func predLeadsWithWordOperator(src string) bool {
	t := strings.TrimSpace(src)
	for _, w := range []string{"and", "or", "not", "cast", "union", "intersect", "except"} {
		if t == w {
			return false
		}
		if predLeadsWord(t, w) {
			return true
		}
	}
	return false
}

func predHasBoolKeyword(src string) bool {
	s := []byte(src)
	for i := 0; i < len(s); {
		b := s[i]
		if b == '"' || b == '\'' {
			i++
			for i < len(s) && s[i] != b {
				if s[i] == '\\' && i+1 < len(s) {
					i += 2
					continue
				}
				i++
			}
			i++
			continue
		}
		if predNameStart(b) && (i == 0 || !predNameCont(s[i-1])) {
			end := i + 1
			for end < len(s) && predNameCont(s[end]) {
				end++
			}
			if w := string(s[i:end]); w == "and" || w == "or" {
				return true
			}
			i = end
			continue
		}
		i++
	}
	return false
}

// predicateParse mirrors the path parser's reading of a predicate body
// (cx-core-data vcx/cx/predicate_expr.v predicate_expr_parse): the atomic
// templates, the bodies it carries as written, and the retired surfaces it
// refuses — infix `and` / `or`, the infix attribute comparison `@a=1`, and
// a paren call `count(*)`.
func predicateParse(src string) (predRes, string) {
	if len(src) == 0 {
		return predErr, ""
	}
	c := &predCursor{src: []byte(src)}
	c.skipWS()
	if !predLeadsWithWordOperator(src) && predHasBoolKeyword(src) {
		return predRetired, "infix `and`/`or` in a CXPath predicate is retired — write the prefix form `[and P Q]` (code.md §5.5.2)"
	}
	if !c.atEnd() && (c.peek() == '=' || c.peek() == '!' || c.peek() == '<' || c.peek() == '>') {
		return predPrefixCompare(c)
	}
	if predLeadsWord(src, "and") || predLeadsWord(src, "or") || predLeadsWord(src, "not") {
		return predConnective(c)
	}
	if !c.atEnd() && c.peek() == '$' && c.peekAt(1) == '_' {
		c.advance()
		c.advance()
		if !c.atEnd() && c.peek() == '@' {
			return predAttr(c)
		}
		suffix := c.readName()
		c.skipWS()
		if !c.atEnd() || (suffix != "position" && suffix != "last" && suffix != "") {
			return predErr, ""
		}
		return predOK, ""
	}
	if !c.atEnd() && c.peek() == '@' {
		return predAttr(c)
	}
	if !c.atEnd() && c.peek() >= '0' && c.peek() <= '9' {
		n, _ := c.readInt()
		c.skipWS()
		if !c.atEnd() || n < 1 {
			return predErr, ""
		}
		return predOK, ""
	}
	if !c.atEnd() && predNameStart(c.peek()) {
		name := c.readName()
		c.skipWS()
		if !c.atEnd() && c.peek() == '(' {
			hint := "use the head-dispatch builtin with the context binding, e.g. `[> [$count $_/*] 1]`"
			if name == "last" {
				hint = "write `[= $_position $_last]`"
			}
			return predRetired, fmt.Sprintf("paren-call `%s(…)` in a CXPath predicate is retired — %s (code.md §6.3)", name, hint)
		}
		return predErr, ""
	}
	return predErr, ""
}

func predAttr(c *predCursor) (predRes, string) {
	c.advance() // @
	name := c.readName()
	if name == "" {
		return predErr, ""
	}
	c.skipWS()
	if c.atEnd() {
		return predOK, ""
	}
	if op, ok := c.readOp(); ok {
		return predRetired, fmt.Sprintf("infix attribute comparison `[@%s%s…]` is retired — write the prefix operator form `[%s $_@%s …]` (code.md §5.5.2)", name, op, op, name)
	}
	return predErr, ""
}

func predPrefixCompare(c *predCursor) (predRes, string) {
	op, ok := c.readOp()
	if !ok {
		return predErr, ""
	}
	c.skipWS()
	if c.atEnd() || c.peek() != '$' || c.peekAt(1) != '_' {
		return predErr, ""
	}
	c.advance()
	c.advance()
	if !c.atEnd() && c.peek() == '@' {
		c.advance()
		if c.readName() == "" {
			return predErr, ""
		}
		c.skipWS()
		if !c.readRHS() {
			return predErr, ""
		}
		c.skipWS()
		if !c.atEnd() {
			return predErr, ""
		}
		return predOK, ""
	}
	if c.readName() == "position" && op == "=" {
		c.skipWS()
		n, ok := c.readInt()
		if !ok {
			return predErr, ""
		}
		c.skipWS()
		if !c.atEnd() || n < 1 {
			return predErr, ""
		}
		return predOK, ""
	}
	return predErr, ""
}

func predConnective(c *predCursor) (predRes, string) {
	word := c.readName()
	children := 0
	for {
		c.skipWS()
		if c.atEnd() {
			break
		}
		if c.peek() != '[' {
			return predErr, ""
		}
		sub, ok := c.readBracketBody()
		if !ok {
			return predErr, ""
		}
		// a child that is not an atomic template ends the parse there, as
		// the path parser's does; a retired child refuses the whole body
		if res, msg := predicateParse(sub); res != predOK {
			return res, msg
		}
		children++
	}
	if (word == "not" && children != 1) || (word != "not" && children < 2) {
		return predErr, ""
	}
	return predOK, ""
}

func (c *predCursor) readBracketBody() (string, bool) {
	if c.peek() != '[' {
		return "", false
	}
	start := c.pos + 1
	depth := 0
	for !c.atEnd() {
		b := c.peek()
		if b == '"' || b == '\'' {
			c.advance()
			for !c.atEnd() && c.peek() != b {
				if c.peek() == '\\' {
					c.advance()
				}
				c.advance()
			}
			c.advance()
			continue
		}
		if b == '[' {
			depth++
		} else if b == ']' {
			depth--
			if depth == 0 {
				body := string(c.src[start:c.pos])
				c.advance()
				return body, true
			}
		}
		c.advance()
	}
	return "", false
}
