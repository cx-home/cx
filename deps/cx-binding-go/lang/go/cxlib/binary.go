package cxlib

import (
	"encoding/binary"
	"fmt"
	"math/big"
	"strings"

	"github.com/cockroachdb/apd/v3"
)

// StreamEvent represents a single CX streaming event.
type StreamEvent struct {
	Type     string
	Name     string
	Anchor   *string
	DataType *string
	Merge    *string
	Attrs    []Attr
	Value    any
	Target   string
	Data     *string
	// Chunked-table fields (StartTable / RowGroup / EndTable).
	// ColSpec is the §1.1 events-layer encoding:
	// [u32 LE: count]([u32 LE: name_len]name [u8: col_type_code])*.
	// Payload is the §3.11.2 plain-body bytes uvarint(row_count) <col-payload>(col_count) —
	// already decompressed if the source row group used §3.12 zstd wrapping.
	ColSpec  []byte
	RowCount uint32
	Payload  []byte
}

// ── buffer reader ─────────────────────────────────────────────────────────────

type binBuf struct {
	data []byte
	pos  int
}

func (b *binBuf) u8() (uint8, error) {
	if b.pos >= len(b.data) {
		return 0, fmt.Errorf("binary decode: unexpected end of data reading u8")
	}
	v := b.data[b.pos]
	b.pos++
	return v, nil
}

func (b *binBuf) u16() (uint16, error) {
	if b.pos+2 > len(b.data) {
		return 0, fmt.Errorf("binary decode: unexpected end of data reading u16")
	}
	v := binary.LittleEndian.Uint16(b.data[b.pos:])
	b.pos += 2
	return v, nil
}

func (b *binBuf) u32() (uint32, error) {
	if b.pos+4 > len(b.data) {
		return 0, fmt.Errorf("binary decode: unexpected end of data reading u32")
	}
	v := binary.LittleEndian.Uint32(b.data[b.pos:])
	b.pos += 4
	return v, nil
}

func (b *binBuf) str() (string, error) {
	n, err := b.u32()
	if err != nil {
		return "", err
	}
	if b.pos+int(n) > len(b.data) {
		return "", fmt.Errorf("binary decode: unexpected end of data reading string of length %d", n)
	}
	s := string(b.data[b.pos : b.pos+int(n)])
	b.pos += int(n)
	return s, nil
}

func (b *binBuf) bytesN(n int) ([]byte, error) {
	if b.pos+n > len(b.data) {
		return nil, fmt.Errorf("binary decode: unexpected end of data reading %d bytes", n)
	}
	out := make([]byte, n)
	copy(out, b.data[b.pos:b.pos+n])
	b.pos += n
	return out, nil
}

func (b *binBuf) optstr() (*string, error) {
	flag, err := b.u8()
	if err != nil {
		return nil, err
	}
	if flag == 0 {
		return nil, nil
	}
	s, err := b.str()
	if err != nil {
		return nil, err
	}
	return &s, nil
}

// maxASTBinVersion is the highest ast_bin format version this reader decodes
// (ast-bin.md §2, §7.2): 11 — the wide containers 0x19–0x1C and the u32
// document counts (cx-core-data#84). A higher version byte is refused (astb-007).
const maxASTBinVersion = 11

// wideCount is the count past which a container takes its wide tag (0x19–0x1C,
// a u32 count) and a document its version-11 envelope (ast-bin.md §2, §4.1).
const wideCount = 0xFFFF

// countFits refuses a count larger than the bytes left could hold — every
// node, attribute and map entry is at least one byte — before a slice of that
// capacity is allocated (ast-bin.md §2, cx-core-data#84: a count that
// disagrees with the bytes that follow is refused, never read short).
func (b *binBuf) countFits(n uint64, what string) error {
	left := len(b.data) - b.pos
	if n > uint64(left) {
		return fmt.Errorf("ast_bin: %s %d exceeds the %d byte(s) left", what, n, left)
	}
	return nil
}

// count reads a count — u32 under a wide tag, u16 otherwise — and refuses
// one the bytes left cannot hold.
func (b *binBuf) count(wide bool, what string) (int, error) {
	var n uint64
	if wide {
		v, err := b.u32()
		if err != nil {
			return 0, err
		}
		n = uint64(v)
	} else {
		v, err := b.u16()
		if err != nil {
			return 0, err
		}
		n = uint64(v)
	}
	if err := b.countFits(n, what); err != nil {
		return 0, err
	}
	return int(n), nil
}

// wideOK refuses a wide container tag (0x19–0x1C) in an envelope older than
// version 11 (ast-bin.md §2, §4.1; astb-044).
func wideOK(version uint8) error {
	if version < 11 {
		return fmt.Errorf("ast_bin: a wide container tag in a v%d envelope — wide containers are a v11 extension", version)
	}
	return nil
}

// ── scalar coercion ───────────────────────────────────────────────────────────

func coerceAttrValue(typeStr, valueStr string) any {
	switch typeStr {
	case "int":
		var v int64
		fmt.Sscan(valueStr, &v)
		return v
	case "float":
		var v float64
		fmt.Sscan(valueStr, &v)
		return v
	case "bool":
		return valueStr == "true"
	case "null":
		return nil
	case "atom":
		// atoms decode into the typed AtomValue wrapper so
		// Go-side equality is type-strict (AtomValue{"ok"} != "ok"). The
		// wire format already validated the name via V's parser, so we
		// trust the bytes — no re-validation against the §D1 production.
		return AtomValue{Name: valueStr}
	case "decimal":
		// I1 L48: decimal is a first-class semantic kind — an exact
		// base-10 host type, never float64 (binary float is the wrong
		// carrier for a scale-preserving kind). apd keeps the parsed
		// scale ("1.10" stays "1.10" through Text('f')).
		if d, _, err := apd.NewFromString(valueStr); err == nil && d.Form == apd.Finite {
			return d
		}
		return valueStr
	case "bigint":
		// I1 L48: bigint maps to *big.Int — the kind is never erased,
		// even when the image fits i64.
		if n, ok := new(big.Int).SetString(valueStr, 10); ok {
			return n
		}
		return valueStr
	default:
		return valueStr
	}
}

// ── AST decoder ───────────────────────────────────────────────────────────────

func readAttr(b *binBuf, version uint8) (Attr, error) {
	name, err := b.str()
	if err != nil {
		return Attr{}, err
	}
	valueStr, err := b.str()
	if err != nil {
		return Attr{}, err
	}
	typeStr, err := b.str()
	if err != nil {
		return Attr{}, err
	}
	dt := typeStr
	if typeStr == "string" {
		dt = ""
	}
	a := Attr{
		Name:     name,
		Value:    coerceAttrValue(typeStr, valueStr),
		DataType: dt,
	}
	if version >= 2 {
		// v3.4: is_ref flag.
		flag, err := b.u8()
		if err != nil {
			return Attr{}, err
		}
		a.IsRef = flag == 1
	}
	if version >= 5 {
		// v5 attr body tail slot: node_flag is RESERVED and MUST be 0 —
		// the node-valued attribute encoding was removed (attributes are
		// scalar-only, D2); a buffer carrying 1 is refused (ast-bin.md
		// §4.2, astb-012).
		bodyFlag, err := b.u8()
		if err != nil {
			return Attr{}, err
		}
		if bodyFlag != 0 {
			return Attr{}, fmt.Errorf("ast_bin: attr body_flag %d — node-valued attribute bodies were removed (scalar-only attributes, ast-bin.md §4.2)", bodyFlag)
		}
	}
	return a, nil
}

func readNode(b *binBuf, version uint8) (Node, error) {
	tid, err := b.u8()
	if err != nil {
		return nil, err
	}
	switch tid {
	case 0x01, 0x19: // Element; 0x19 = Element, wide: u32 attr_count and child_count (v11, cx-core-data#84)
		wide := tid == 0x19
		if wide {
			if err := wideOK(version); err != nil {
				return nil, err
			}
		}
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		anchor, err := b.optstr()
		if err != nil {
			return nil, err
		}
		dataType, err := b.optstr()
		if err != nil {
			return nil, err
		}
		merge, err := b.optstr()
		if err != nil {
			return nil, err
		}
		var elemId *string
		if version >= 2 {
			elemId, err = b.optstr()
			if err != nil {
				return nil, err
			}
		}
		var bodyRef *string
		if version >= 3 {
			// v3.4: body-position reference.
			bodyRef, err = b.optstr()
			if err != nil {
				return nil, err
			}
		}
		attrCount, err := b.count(wide, "an element's attribute count")
		if err != nil {
			return nil, err
		}
		attrs := make([]Attr, 0, attrCount)
		for i := 0; i < attrCount; i++ {
			a, err := readAttr(b, version)
			if err != nil {
				return nil, err
			}
			attrs = append(attrs, a)
		}
		childCount, err := b.count(wide, "an element's child count")
		if err != nil {
			return nil, err
		}
		// the v9 table record (0x17) rides only in the first child slot,
		// counted in child_count, and is the element's table, not an item
		// (ast-bin.md §4.8)
		var table *ElementTable
		if childCount > 0 && b.pos < len(b.data) && b.data[b.pos] == 0x17 {
			if version < 9 {
				return nil, fmt.Errorf("ast_bin: table record (0x17) in a v%d envelope — the Element table payload is a v9 extension", version)
			}
			b.pos++
			if table, err = readTableRecord(b, version); err != nil {
				return nil, err
			}
			childCount--
		}
		items := make([]Node, 0, childCount)
		for i := 0; i < childCount; i++ {
			child, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			items = append(items, child)
		}
		el := &Element{Name: name, Attrs: attrs, Items: items, Table: table}
		if anchor != nil {
			el.Anchor = *anchor
		}
		if dataType != nil {
			el.DataType = *dataType
		}
		if merge != nil {
			el.Merge = *merge
		}
		if elemId != nil {
			el.Id = *elemId
		}
		if bodyRef != nil {
			el.BodyRef = *bodyRef
		}
		return el, nil

	case 0x02: // Text
		v, err := b.str()
		if err != nil {
			return nil, err
		}
		return &TextNode{Value: v}, nil

	case 0x03: // Scalar
		typeStr, err := b.str()
		if err != nil {
			return nil, err
		}
		valueStr, err := b.str()
		if err != nil {
			return nil, err
		}
		return &ScalarNode{DataType: typeStr, Value: coerceAttrValue(typeStr, valueStr)}, nil

	case 0x04: // Comment
		v, err := b.str()
		if err != nil {
			return nil, err
		}
		return &CommentNode{Value: v}, nil

	case 0x05: // RawText
		v, err := b.str()
		if err != nil {
			return nil, err
		}
		return &RawTextNode{Value: v}, nil

	case 0x06: // EntityRef
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		return &EntityRefNode{Name: name}, nil

	case 0x07: // Alias
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		return &AliasNode{Name: name}, nil

	case 0x08: // PI
		target, err := b.str()
		if err != nil {
			return nil, err
		}
		data, err := b.optstr()
		if err != nil {
			return nil, err
		}
		pi := &PINode{Target: target}
		if data != nil {
			pi.Data = *data
		}
		return pi, nil

	case 0x09: // XMLDecl
		version, err := b.str()
		if err != nil {
			return nil, err
		}
		encoding, err := b.optstr()
		if err != nil {
			return nil, err
		}
		standalone, err := b.optstr()
		if err != nil {
			return nil, err
		}
		node := &XMLDeclNode{Version: version}
		if encoding != nil {
			node.Encoding = *encoding
		}
		if standalone != nil {
			node.Standalone = *standalone
		}
		return node, nil

	case 0x0A: // CXDirective
		count, err := b.count(false, "a directive's attribute count")
		if err != nil {
			return nil, err
		}
		attrs := make([]Attr, 0, count)
		for i := 0; i < count; i++ {
			a, err := readAttr(b, version)
			if err != nil {
				return nil, err
			}
			attrs = append(attrs, a)
		}
		var anchor string
		var items []Node
		if version >= 4 {
			// Directive `&anchor` + nested children.
			anc, err := b.optstr()
			if err != nil {
				return nil, err
			}
			if anc != nil {
				anchor = *anc
			}
			itemCount, err := b.count(false, "a directive's child count")
			if err != nil {
				return nil, err
			}
			items = make([]Node, 0, itemCount)
			for i := 0; i < itemCount; i++ {
				child, err := readNode(b, version)
				if err != nil {
					return nil, err
				}
				items = append(items, child)
			}
		}
		return &CXDirectiveNode{Attrs: attrs, Anchor: anchor, Items: items}, nil

	case 0x0C: // BlockContent
		count, err := b.count(false, "a block's item count")
		if err != nil {
			return nil, err
		}
		items := make([]Node, 0, count)
		for i := 0; i < count; i++ {
			child, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			items = append(items, child)
		}
		return &BlockContentNode{Items: items}, nil

	case 0x0D: // Interpolation — v3.5 [58]
		expr, err := b.str()
		if err != nil {
			return nil, err
		}
		return &InterpolationNode{Expr: expr}, nil

	case 0x0E: // EvalDirective — v3.5 [59]
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		attrCount, err := b.count(false, "an eval directive's attribute count")
		if err != nil {
			return nil, err
		}
		attrs := make([]Attr, 0, attrCount)
		for i := 0; i < attrCount; i++ {
			a, err := readAttr(b, version)
			if err != nil {
				return nil, err
			}
			attrs = append(attrs, a)
		}
		itemCount, err := b.count(false, "an eval directive's item count")
		if err != nil {
			return nil, err
		}
		items := make([]Node, 0, itemCount)
		for i := 0; i < itemCount; i++ {
			child, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			items = append(items, child)
		}
		return &EvalDirectiveNode{Name: name, Attrs: attrs, Items: items}, nil

	case 0x0F, 0x10, 0x1A, 0x1B: // SequenceNode (0x0F) / ArrayNode (0x10) — [56a/56b]; 0x1A / 0x1B their wide forms (v11)
		// Layout: u16:item_count nodes[] (u32:item_count under a wide tag).
		wide := tid == 0x1A || tid == 0x1B
		if wide {
			if err := wideOK(version); err != nil {
				return nil, err
			}
		}
		what := "a sequence's item count"
		if tid == 0x10 || tid == 0x1B {
			what = "an array's item count"
		}
		count, err := b.count(wide, what)
		if err != nil {
			return nil, err
		}
		items := make([]Node, 0, count)
		for i := 0; i < count; i++ {
			child, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			items = append(items, child)
		}
		if tid == 0x0F || tid == 0x1A {
			return &SequenceNode{Items: items}, nil
		}
		return &ArrayNode{Items: items}, nil

	case 0x11, 0x1C: // MapNode — [56c]; 0x1C its wide form (v11)
		// Layout: u16:entry_count entries[]; entry = str:key_type
		// str:key_value node:value (ast_bin §4.3); u32:entry_count under 0x1C.
		wide := tid == 0x1C
		if wide {
			if err := wideOK(version); err != nil {
				return nil, err
			}
		}
		count, err := b.count(wide, "a map's entry count")
		if err != nil {
			return nil, err
		}
		entries := make([]MapEntry, 0, count)
		for i := 0; i < count; i++ {
			kt, err := b.str()
			if err != nil {
				return nil, err
			}
			// v10 (ast-bin.md §2, astb-013): a `+decl:<kind>` suffix marks a
			// declaration-only entry `{k: ::T}` — its value is ABSENT; the
			// inert null placeholder that follows is read and never surfaced.
			decl := ""
			if k := strings.Index(kt, "+decl:"); k >= 0 {
				decl = kt[k+len("+decl:"):]
				kt = kt[:k]
			}
			kv, err := b.str()
			if err != nil {
				return nil, err
			}
			val, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			if decl != "" {
				val = nil
			}
			entries = append(entries, MapEntry{KeyType: kt, KeyValue: coerceAttrValue(kt, kv), Value: val, Decl: decl})
		}
		return &MapNode{Entries: entries}, nil

	case 0x16: // IteratorNode, cap bit 37
		// Layout: u8:source_kind u8:single_use u16:source_args_count nodes[]
		// Runtime-derived `memo` / `exhausted` are NOT on the wire;
		// decoded iterator starts fresh (Memo=nil, Exhausted=false) and
		// re-evaluates from source on first walk.
		// Decoders without cap-bit-37 support MUST reject; this binding
		// rejects unknown source_kind ordinals per D7.
		// source_kind is §4.7's wire byte table 0x00..0x0D, mapped to the
		// binding's kind; 0x0E..0xFF are reserved and refused (astb-032).
		kindByte, err := b.u8()
		if err != nil {
			return nil, err
		}
		kind, ok := iterKindOfWire(kindByte)
		if !ok {
			return nil, fmt.Errorf("ast_bin: reserved IteratorNode source_kind 0x%02x (§4.7 defines 0x00..0x0D)", kindByte)
		}
		singleByte, err := b.u8()
		if err != nil {
			return nil, err
		}
		if singleByte > 1 {
			return nil, fmt.Errorf("ast_bin: reserved IteratorNode single_use byte 0x%02x", singleByte)
		}
		argsCount, err := b.count(false, "an iterator's argument count")
		if err != nil {
			return nil, err
		}
		// the per-kind argument shape is fixed (§4.7): a count outside it
		// is refused (astb-044, cx-core-data#8)
		lo, hi := iterKindArgBounds(kind)
		if argsCount < lo || (hi >= 0 && argsCount > hi) {
			return nil, fmt.Errorf("ast_bin: IteratorNode %s takes %s source argument(s), got %d (§4.7)", IterKindName(kind), iterArgShapeText(lo, hi), argsCount)
		}
		args := make([]Node, 0, argsCount)
		for i := 0; i < argsCount; i++ {
			a, err := readNode(b, version)
			if err != nil {
				return nil, err
			}
			args = append(args, a)
		}
		return &IteratorNode{
			SourceKind: kind,
			SourceArgs: args,
			SingleUse:  singleByte != 0,
		}, nil

	case 0x13: // PathNode (§4.4)
		return readPathNode(b)
	case 0x14: // MatchNode (§4.5)
		return readMatchNode(b)
	case 0x15: // ModifyNode (§4.6)
		return readModifyNode(b)
	case 0x17:
		// the table record is not a node: anywhere but an element's first
		// child slot it is refused (§4.8, astb-015, astb-016)
		return nil, fmt.Errorf("ast_bin: table record (0x17) outside the first child slot of an Element at offset %d", b.pos-1)

	case 0x18: // HoleNode — I1 row 9 (L78)
		// Authorable variable hole `$name`. Additive tag: str:name, no
		// version gate (mirrors vcx binary.v / Python binary.py).
		name, err := b.str()
		if err != nil {
			return nil, err
		}
		return &HoleNode{Name: name}, nil

	case 0xFF: // skip — no payload
		return &TextNode{Value: ""}, nil

	default:
		// Any other tag has an unknown payload; skipping it silently
		// would desynchronize the reader (the old empty-TextNode return
		// surfaced as garbage string-length errors nodes later). Fail
		// loud instead — mirrors the Python binding.
		return nil, fmt.Errorf("ast_bin: unknown node tag 0x%02x", tid)
	}
}

// iterWire is §4.7's IteratorSourceKind byte table (wire byte → kind).
var iterWire = [...]IteratorSourceKind{
	IterRange, IterMap, IterFilter, IterTake, IterDrop, IterConcat, IterZip,
	IterEnumerate, IterChunks, IterCycle, IterScan, IterFlatten, IterPartition, IterGroupBy,
}

// iterKindOfWire maps a source_kind wire byte to its kind; false for a
// reserved byte (0x0E..0xFF).
func iterKindOfWire(b uint8) (IteratorSourceKind, bool) {
	if int(b) >= len(iterWire) {
		return 0, false
	}
	return iterWire[b], true
}

// iterWireOfKind maps a kind to its §4.7 wire byte; a kind with no row in
// the table (iter_none, iter_chain, iter_reduce) has no wire image and is
// written as the reserved byte 0xFF, which every decoder refuses.
func iterWireOfKind(k IteratorSourceKind) uint8 {
	for i, w := range iterWire {
		if w == k {
			return uint8(i)
		}
	}
	return 0xFF
}

// iterKindArgBounds is §4.7's per-kind source_args shape as (min, max);
// max -1 = variable (at least min).
func iterKindArgBounds(k IteratorSourceKind) (int, int) {
	switch k {
	case IterRange, IterScan:
		return 3, 3
	case IterMap, IterFilter, IterTake, IterDrop, IterChunks, IterPartition, IterGroupBy:
		return 2, 2
	case IterConcat, IterChain, IterZip:
		return 1, -1
	case IterEnumerate, IterCycle, IterFlatten:
		return 1, 1
	}
	return 0, -1
}

func iterArgShapeText(lo, hi int) string {
	if hi < 0 {
		return fmt.Sprintf("at least %d", lo)
	}
	if lo == hi {
		return fmt.Sprintf("exactly %d", lo)
	}
	return fmt.Sprintf("%d..%d", lo, hi)
}

// decodeAST decodes a binary AST payload into a Document.
func decodeAST(data []byte) (*Document, error) {
	b := &binBuf{data: data}

	// version byte: 1..11 decode (§7.1); a higher one is refused (§7.2, astb-007)
	version, err := b.u8()
	if err != nil {
		return nil, err
	}
	if version < 1 || version > maxASTBinVersion {
		return nil, fmt.Errorf("ast_bin: unsupported version %d", version)
	}

	// v11 (cx-core-data#84): the two document counts are u32
	prologCount, err := b.count(version >= 11, "the prolog count")
	if err != nil {
		return nil, err
	}
	prolog := make([]Node, 0, prologCount)
	for i := 0; i < prologCount; i++ {
		node, err := readNode(b, version)
		if err != nil {
			return nil, err
		}
		prolog = append(prolog, node)
	}

	elemCount, err := b.count(version >= 11, "the element count")
	if err != nil {
		return nil, err
	}
	elements := make([]Node, 0, elemCount)
	for i := 0; i < elemCount; i++ {
		node, err := readNode(b, version)
		if err != nil {
			return nil, err
		}
		elements = append(elements, node)
	}
	// bytes after the last node: a count disagrees with the bytes that
	// follow — refused, never read short (ast-bin.md §2, astb-045)
	if b.pos != len(b.data) {
		return nil, fmt.Errorf("ast_bin: %d byte(s) after the last node of the document — a count disagrees with the bytes that follow (ast-bin.md §2)", len(b.data)-b.pos)
	}

	return &Document{Prolog: prolog, Elements: elements}, nil
}

// ── Events decoder ────────────────────────────────────────────────────────────

var evtTypeNames = map[uint8]string{
	0x01: "StartDoc",
	0x02: "EndDoc",
	0x03: "StartElement",
	0x04: "EndElement",
	0x05: "Text",
	0x06: "Scalar",
	0x07: "Comment",
	0x08: "PI",
	0x09: "EntityRef",
	0x0A: "RawText",
	0x0B: "Alias",
	0x0C: "StartTable",
	0x0D: "RowGroup",
	0x0E: "EndTable",
}

// decodeOneEvent reads a single event from the buffer at the current
// position. Used by both the whole-buffer decoder (decodeEvents) and
// the per-event handle path (Phase 5 / CB-4).
func decodeOneEvent(b *binBuf) (StreamEvent, error) {
	tid, err := b.u8()
	if err != nil {
		return StreamEvent{}, err
	}
	typeName, ok := evtTypeNames[tid]
	if !ok {
		typeName = "Unknown"
	}
	evt := StreamEvent{Type: typeName}

	switch tid {
	case 0x03: // StartElement
		name, err := b.str()
		if err != nil {
			return evt, err
		}
		anchor, err := b.optstr()
		if err != nil {
			return evt, err
		}
		dataType, err := b.optstr()
		if err != nil {
			return evt, err
		}
		merge, err := b.optstr()
		if err != nil {
			return evt, err
		}
		attrCount, err := b.u16()
		if err != nil {
			return evt, err
		}
		attrs := make([]Attr, 0, attrCount)
		for j := uint16(0); j < attrCount; j++ {
			attrName, err := b.str()
			if err != nil {
				return evt, err
			}
			valStr, err := b.str()
			if err != nil {
				return evt, err
			}
			typStr, err := b.str()
			if err != nil {
				return evt, err
			}
			dt := typStr
			if typStr == "string" {
				dt = ""
			}
			// v3.4: is_ref byte (events buffer follows
			// ast_bin v2 attr layout).
			refFlag, err := b.u8()
			if err != nil {
				return evt, err
			}
			// v3.5: BracketBody attr body tail (events
			// buffer follows ast_bin v5 attr layout). Body items
			// are read but discarded — events are a flattened view.
			bodyFlag, err := b.u8()
			if err != nil {
				return evt, err
			}
			if bodyFlag == 1 {
				count, err := b.u16()
				if err != nil {
					return evt, err
				}
				for i := uint16(0); i < count; i++ {
					if _, err := readNode(b, 5); err != nil {
						return evt, err
					}
				}
			}
			attrs = append(attrs, Attr{
				Name:     attrName,
				Value:    coerceAttrValue(typStr, valStr),
				DataType: dt,
				IsRef:    refFlag == 1,
			})
		}
		evt.Name = name
		evt.Anchor = anchor
		evt.DataType = dataType
		evt.Merge = merge
		evt.Attrs = attrs

	case 0x04: // EndElement
		name, err := b.str()
		if err != nil {
			return evt, err
		}
		evt.Name = name

	case 0x05, 0x07, 0x0A: // Text, Comment, RawText
		v, err := b.str()
		if err != nil {
			return evt, err
		}
		evt.Value = v

	case 0x06: // Scalar
		typeStr, err := b.str()
		if err != nil {
			return evt, err
		}
		valueStr, err := b.str()
		if err != nil {
			return evt, err
		}
		s := typeStr
		evt.DataType = &s
		evt.Value = coerceAttrValue(typeStr, valueStr)

	case 0x08: // PI
		target, err := b.str()
		if err != nil {
			return evt, err
		}
		data, err := b.optstr()
		if err != nil {
			return evt, err
		}
		evt.Target = target
		evt.Data = data

	case 0x09, 0x0B: // EntityRef, Alias
		v, err := b.str()
		if err != nil {
			return evt, err
		}
		evt.Value = v

	case 0x0C: // StartTable
		name, err := b.str()
		if err != nil {
			return evt, err
		}
		n, err := b.u32()
		if err != nil {
			return evt, err
		}
		cs, err := b.bytesN(int(n))
		if err != nil {
			return evt, err
		}
		evt.Name = name
		evt.ColSpec = cs

	case 0x0D: // RowGroup
		rc, err := b.u32()
		if err != nil {
			return evt, err
		}
		n, err := b.u32()
		if err != nil {
			return evt, err
		}
		pl, err := b.bytesN(int(n))
		if err != nil {
			return evt, err
		}
		evt.RowCount = rc
		evt.Payload = pl

	case 0x0E: // EndTable
		name, err := b.str()
		if err != nil {
			return evt, err
		}
		evt.Name = name

		// 0x01 StartDoc, 0x02 EndDoc: no payload
	}
	return evt, nil
}

// decodeEvents decodes a binary events payload (whole-buffer form,
// [u32 count][events...]) into a slice of StreamEvent.
func decodeEvents(data []byte) ([]StreamEvent, error) {
	b := &binBuf{data: data}
	count, err := b.u32()
	if err != nil {
		return nil, err
	}
	events := make([]StreamEvent, 0, count)
	for i := uint32(0); i < count; i++ {
		evt, err := decodeOneEvent(b)
		if err != nil {
			return nil, err
		}
		events = append(events, evt)
	}
	return events, nil
}

// ── Binary AST encoder (Phase 5 / CB-1) ──────────────────────────────────────
// Inverse of decodeAST. Produces a FRAMED [u32 LE size][payload] buffer that
// matches V's emit_ast_bin output. Used by Document.ToAstBin to feed
// cx_ast_bin_to_<format> directly without the ToCx round-trip.

type binWriter struct{ buf []byte }

func (w *binWriter) u8(v byte) { w.buf = append(w.buf, v) }
func (w *binWriter) u16(v uint16) {
	var b [2]byte
	binary.LittleEndian.PutUint16(b[:], v)
	w.buf = append(w.buf, b[:]...)
}
func (w *binWriter) u32(v uint32) {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], v)
	w.buf = append(w.buf, b[:]...)
}

// cnt16 writes a 16-bit count at a site that has no wide form (ast-bin.md
// §2, §4.1): a count past 65,535 is refused by name, never written wrapped
// (cx-core-data#84; §7.3: there is no silent-loss path).
func (w *binWriter) cnt16(n int, site string) {
	if n > wideCount {
		panic(fmt.Sprintf("ast_bin: %s of %d exceeds the 65,535 a 16-bit count holds (ast-bin.md §4.1)", site, n))
	}
	w.u16(uint16(n))
}

// cnt writes a container count: u32 under a wide tag, u16 otherwise.
func (w *binWriter) cnt(n int, wide bool) {
	if wide {
		w.u32(uint32(n))
	} else {
		w.u16(uint16(n))
	}
}

func (w *binWriter) str(s string) {
	w.u32(uint32(len(s)))
	w.buf = append(w.buf, s...)
}
func (w *binWriter) optstr(s string) {
	if s == "" {
		w.u8(0)
	} else {
		w.u8(1)
		w.str(s)
	}
}

// scalarValueStr serializes a Scalar/Attr value to its canonical CX
// string form (matching V's scalar_value_str). Booleans first since
// Go's untyped bool isn't a numeric subclass.
func scalarValueStr(dt string, v any) string {
	if v == nil || dt == "null" {
		return "null"
	}
	if b, ok := v.(bool); ok {
		if b {
			return "true"
		}
		return "false"
	}
	// atom encodes as just the name on the wire (no `:` prefix);
	// the data_type field tags it as "atom" so the decoder reconstructs the
	// typed wrapper. Handle the type-strict AtomValue first so a caller who
	// constructed dt="atom" but passed a plain string still emits correctly.
	if a, ok := v.(AtomValue); ok {
		return a.Name
	}
	switch x := v.(type) {
	case string:
		return x
	case int:
		return fmt.Sprintf("%d", x)
	case int64:
		return fmt.Sprintf("%d", x)
	case int32:
		return fmt.Sprintf("%d", x)
	case float64:
		return fmt.Sprintf("%v", x)
	case float32:
		return fmt.Sprintf("%v", x)
	case *big.Int:
		// I1 L48: bigint image — base-10 integer string.
		return x.Text(10)
	case *apd.Decimal:
		// I1 L48: decimal image — FIXED-POINT base-10, scale preserved
		// (never exponent form; %v on apd may print scientific).
		return x.Text('f')
	}
	return fmt.Sprintf("%v", v)
}

func (w *binWriter) attr(a Attr) {
	w.str(a.Name)
	dt := a.DataType
	if dt == "" {
		dt = "string"
	}
	w.str(scalarValueStr(dt, a.Value))
	w.str(dt)
	// v3.4: is_ref flag — format version 2.
	if a.IsRef {
		w.u8(1)
	} else {
		w.u8(0)
	}
	// v3.5: BracketBody attribute body tail — format version 5.
	if a.Body == nil {
		w.u8(0)
	} else {
		w.u8(1)
		w.u16(uint16(len(a.Body)))
		for _, n := range a.Body {
			w.node(n)
		}
	}
}

func (w *binWriter) node(n Node) {
	switch x := n.(type) {
	case *Element:
		// more than 65,535 attributes or children: the wide tag 0x19, u32 counts (v11, cx-core-data#84)
		children := len(x.Items)
		if x.Table != nil {
			children++ // the table record rides as the first child (§4.8)
		}
		wide := len(x.Attrs) > wideCount || children > wideCount
		if wide {
			w.u8(0x19)
		} else {
			w.u8(0x01)
		}
		w.str(x.Name)
		w.optstr(x.Anchor)
		w.optstr(x.DataType)
		w.optstr(x.Merge)
		// v3.4: syntactic ID declaration — format version 2.
		w.optstr(x.Id)
		// v3.4: body-position reference — format version 3.
		w.optstr(x.BodyRef)
		w.cnt(len(x.Attrs), wide)
		for _, a := range x.Attrs {
			w.attr(a)
		}
		w.cnt(children, wide)
		if x.Table != nil {
			w.tableRecord(x.Table)
		}
		for _, c := range x.Items {
			w.node(c)
		}
	case *PathNode:
		w.pathNode(x)
	case *MatchNode:
		w.matchNode(x)
	case *ModifyNode:
		w.modifyNode(x)
	case *TextNode:
		w.u8(0x02)
		w.str(x.Value)
	case *HoleNode:
		// I1 row 9 (L78) — additive tag 0x18: str:name.
		w.u8(0x18)
		w.str(x.Name)
	case *ScalarNode:
		w.u8(0x03)
		w.str(x.DataType)
		w.str(scalarValueStr(x.DataType, x.Value))
	case *CommentNode:
		w.u8(0x04)
		w.str(x.Value)
	case *RawTextNode:
		w.u8(0x05)
		w.str(x.Value)
	case *EntityRefNode:
		w.u8(0x06)
		w.str(x.Name)
	case *AliasNode:
		w.u8(0x07)
		w.str(x.Name)
	case *PINode:
		w.u8(0x08)
		w.str(x.Target)
		w.optstr(x.Data)
	case *XMLDeclNode:
		w.u8(0x09)
		w.str(x.Version)
		w.optstr(x.Encoding)
		w.optstr(x.Standalone)
	case *CXDirectiveNode:
		w.u8(0x0A)
		w.cnt16(len(x.Attrs), "a directive's attribute count")
		for _, a := range x.Attrs {
			w.attr(a)
		}
		// (format version 4) — directive `&anchor` + nested children.
		w.optstr(x.Anchor)
		w.cnt16(len(x.Items), "a directive's child count")
		for _, c := range x.Items {
			w.node(c)
		}
	case *BlockContentNode:
		w.u8(0x0C)
		w.cnt16(len(x.Items), "a block's item count")
		for _, it := range x.Items {
			w.node(it)
		}
	case *InterpolationNode:
		// v3.5 [58] — `[?=EXPR]`.
		w.u8(0x0D)
		w.str(x.Expr)
	case *EvalDirectiveNode:
		// v3.5 [59] — `[?Name attrs body]`.
		w.u8(0x0E)
		w.str(x.Name)
		w.cnt16(len(x.Attrs), "an eval directive's attribute count")
		for _, a := range x.Attrs {
			w.attr(a)
		}
		w.cnt16(len(x.Items), "an eval directive's item count")
		for _, it := range x.Items {
			w.node(it)
		}
	case *IteratorNode:
		// Iterator wire format (tag 0x16, cap bit 37).
		// Layout: u8:source_kind u8:single_use u16:source_args_count nodes[]
		// Runtime-derived Memo / Exhausted are NEVER serialised
		// decoders restore a fresh iterator that
		// re-evaluates from source on first pull.
		w.u8(0x16)
		w.u8(iterWireOfKind(x.SourceKind))
		if x.SingleUse {
			w.u8(1)
		} else {
			w.u8(0)
		}
		w.cnt16(len(x.SourceArgs), "an iterator's argument count")
		for _, arg := range x.SourceArgs {
			w.node(arg)
		}
	case *SequenceNode:
		// v6 [56a]; more than 65,535 items: the wide tag 0x1A (v11)
		wide := len(x.Items) > wideCount
		if wide {
			w.u8(0x1A)
		} else {
			w.u8(0x0F)
		}
		w.cnt(len(x.Items), wide)
		for _, it := range x.Items {
			w.node(it)
		}
	case *ArrayNode:
		// v6 [56b]; more than 65,535 items: the wide tag 0x1B (v11)
		wide := len(x.Items) > wideCount
		if wide {
			w.u8(0x1B)
		} else {
			w.u8(0x10)
		}
		w.cnt(len(x.Items), wide)
		for _, it := range x.Items {
			w.node(it)
		}
	case *MapNode:
		// v6 [56c] (§4.3); more than 65,535 entries: the wide tag 0x1C (v11)
		wide := len(x.Entries) > wideCount
		if wide {
			w.u8(0x1C)
		} else {
			w.u8(0x11)
		}
		w.cnt(len(x.Entries), wide)
		for _, e := range x.Entries {
			if e.Decl != "" {
				// v10: a declaration-only entry — the key type carries
				// `+decl:<kind>` and the value is the inert null placeholder
				w.str(e.KeyType + "+decl:" + e.Decl)
				w.str(scalarValueStr(e.KeyType, e.KeyValue))
				w.u8(0x03)
				w.str("null")
				w.str("null")
				continue
			}
			w.str(e.KeyType)
			w.str(scalarValueStr(e.KeyType, e.KeyValue))
			w.node(e.Value)
		}
	default:
		// DTD / unknown — emit 0xFF skip marker.
		w.u8(0xFF)
	}
}

// encodeAST encodes a Document to a FRAMED [u32 LE size][payload]
// binary AST buffer suitable for direct hand-off to cx_ast_bin_to_<format>.
func encodeAST(doc *Document) []byte {
	w := &binWriter{}
	// the lowest version byte that carries the document (ast-bin.md §2);
	// version 11's two document counts are u32
	version := envelopeVersion(doc)
	w.u8(version)
	v11 := version >= 11
	w.cnt(len(doc.Prolog), v11)
	for _, n := range doc.Prolog {
		w.node(n)
	}
	w.cnt(len(doc.Elements), v11)
	for _, n := range doc.Elements {
		w.node(n)
	}
	out := make([]byte, 4+len(w.buf))
	binary.LittleEndian.PutUint32(out[:4], uint32(len(w.buf)))
	copy(out[4:], w.buf)
	return out
}
