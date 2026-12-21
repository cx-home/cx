module cx

import math

// ── program AST ──────────────────────────────────────────────────────────────────
//
// Mirrors the seven program AST node types in spec/03-approved/core/ast.md §"program AST".
// Gate 3 of the §11.6 release gates verifies
// set-equality between this module's exported node types and spec/03-approved/core/ast.md.
//
// Pattern surface (cx-core-code:spec/03-approved/core/code.md §5) and directive slots (§8 / §10) are
// captured here; the evaluator (Phases 3.2 onward) walks these nodes.

// ProgramNode is the universal program AST sum type. Every CX code expression
// parses to one variant.
//
// Note: the surface infix pipe `expr | expr | …` desugars at parse time
// to a `ProgramDirective{name: 'pipe', …}` per cx-core-code:spec/03-approved/core/code.md §6.4
// there is no distinct pipe node type.
pub type ProgramNode = Program
	| ProgramBinding
	| ProgramCall
	| ProgramPattern
	| ProgramDirective
	| ProgramForComp
	| ProgramLiteral
	| ProgramPathExpr
	| ProgramSliceAccess
	| ProgramSliceLiteral
	| ProgramWildcard

// ── how a node is kept ────────────────────────────────────────────────────────
//
// A module's def body stays in memory for the process, and a body is mostly small nodes
// (the connector's 179 kept defs: 61 nodes a def, half of them a name or a string), so the
// four common nodes keep what most of them set and no more: ProgramLiteral, ProgramCall
// and ProgramDirective are 48 bytes, ProgramBinding 32 (they were 216, 144, 112 and 96,
// and each empty list field had a 16-byte block of its own:
// https://github.com/cx-home/cx-platform-connector/issues/61 slice S4b). Each is BUILT from its full field list by a
// constructor — program_literal(ProgramLiteralFields{…}) — and READ through methods of the
// fields' names. A node is never written after it is built; fields() answers the field list
// back, to change one and build again.

// NodePos is a source position in one word. Bit 63 set: the position itself — file 4 bits,
// foreign 1, offset 26, line 20, col 12. A position with a part past its bits (a line over
// 4,095 columns) is kept as a Position of its own and the word is its address.
//
// The position itself needs a 64-bit word. Where a pointer is 32 bits (the playground's
// wasm bundle) the word cannot hold it: there EVERY position but the zero one is a Position
// of its own (node_pos_kept), and pos() reads no bit of the word as a mark.
pub struct NodePos {
	w voidptr
}

// node_word_64 answers whether a node's pointer-sized word holds 64 bits — false in the one
// 32-bit build there is, the wasm bundle (`-d wasm32_emcc`). It is asked through the build's
// own flag: V answers `$if x64` from the machine that compiles, and the bundle's C is made
// on a 64-bit one. A constant in either build, so the branch on it costs nothing.
@[inline]
fn node_word_64() bool {
	mut w64 := true
	$if wasm32_emcc ? {
		w64 = false
	}
	return w64
}

const node_pos_inline = u64(1) << 63

@[inline]
pub fn node_pos(p Position) NodePos {
	if node_word_64() && u32(p.offset) < u32(1) << 26 && u32(p.line) < u32(1) << 20
		&& u32(p.col) < u32(1) << 12 && u32(p.file) < 16 {
		return NodePos{
			w: voidptr(node_pos_inline | u64(p.file) << 59 | u64(p.foreign) << 58 | u64(p.offset) << 32 | u64(p.line) << 12 | u64(p.col))
		}
	}
	return node_pos_kept(p)
}

// node_pos_kept is the form that fits a pointer of any width: the zero position is the nil
// word, any other is a Position of its own. node_pos takes it for a position past the
// inline bits and, on a 32-bit target, for every position.
pub fn node_pos_kept(p Position) NodePos {
	if p == (Position{}) {
		return NodePos{}
	}
	return NodePos{
		w: voidptr(&Position{
			...p
		})
	}
}

@[inline]
pub fn (n NodePos) pos() Position {
	w := u64(n.w)
	if node_word_64() && w & node_pos_inline != 0 {
		return Position{
			offset:  int((w >> 32) & 0x3ffffff)
			line:    int((w >> 12) & 0xfffff)
			col:     int(w & 0xfff)
			foreign: (w >> 58) & 1 != 0
			file:    int((w >> 59) & 15)
		}
	}
	return if isnil(n.w) { Position{} } else { *unsafe { &Position(n.w) } }
}

pub fn (a NodePos) == (b NodePos) bool {
	return a.pos() == b.pos()
}

// node_list is the n nodes at p as a list over the same memory (nothing is copied; a caller
// that appends to it gets a fresh list).
@[inline]
fn node_list(p voidptr, n u32) []ProgramNode {
	if n == 0 {
		return no_nodes
	}
	return unsafe {
		array{
			element_size: int(sizeof(ProgramNode))
			data:         p
			len:          int(n)
			cap:          int(n)
			flags:        .is_slice
		}
	}
}

// list_data is the address a node keeps for a list: nil for an empty one, so the 16-byte
// block an empty list owns is not kept
@[inline]
fn list_data(p voidptr, n int) voidptr {
	if n == 0 {
		return unsafe { nil }
	}
	return p
}

@[inline]
fn slot_list(p voidptr, n u32) []ProgramSlot {
	if n == 0 {
		return no_slots
	}
	return unsafe {
		array{
			element_size: int(sizeof(ProgramSlot))
			data:         p
			len:          int(n)
			cap:          int(n)
			flags:        .is_slice
		}
	}
}

const no_nodes = []ProgramNode{}
const no_slots = []ProgramSlot{}
const no_attrs = []ProgramAttr{}
const no_predicates = []ProgramPathPredicate{}
const no_order_keys = []ProgramOrderKey{}
const no_project_steps = []ProgramProjectStep{}
const no_pattern_attrs = []ProgramPatternAttr{}
// a call's labels when every one is empty: a view of this list as long as its arguments
const blank_labels = []string{len: 64}

// Program is the top-level wrapper around a single ProgramNode body.
// A `.cx` source file parses to exactly one Program.
pub struct Program {
pub:
	body ProgramNode @[required]
	pos  Position
	// comments — every comment the lexer skipped, in source order (#1320).
	// Deliberately on the WRAPPER and not on any node: see ProgramComment for
	// why trivia must not be reachable from `program_node_to_source`, which is
	// the equality oracle and the value of a `cx:expr` scalar as well as the
	// formatter's canonical form. Empty for a program with no comments, and
	// for any Program built by a constructor rather than by `parse_program`.
	comments []ProgramComment
}

// program_node_position returns a ProgramNode's source position. Every
// variant the parser produces carries one; the few that do not (a synthesised
// wildcard, a slice access built from parts) answer the zero Position, which
// callers must read as "unknown", never as offset 0.
//
// #1320: the formatter needs the START OFFSET of each top-level form to
// interleave the source's comments between them in source order.
pub fn program_node_position(node ProgramNode) Position {
	return match node {
		Program { node.pos }
		ProgramBinding { node.pos() }
		ProgramCall { node.pos() }
		ProgramPattern { node.pos }
		ProgramDirective { node.pos() }
		ProgramForComp { node.pos }
		ProgramLiteral { node.pos() }
		ProgramPathExpr { node.pos }
		ProgramSliceLiteral { node.pos }
		else { Position{} }
	}
}

// ProgramBinding represents `$ident` followed by zero or more path steps.
// `path` is empty for a bare binding (`$x`). Used in both pattern
// position (bind site) and expression position (read site).
pub struct ProgramBindingFields {
pub:
	name string @[required]
	path []ProgramPathStep
	pos  Position
	// type_test (pattern-position only, cx-core-code:spec/03-approved/core/code.md §5.2 rule 14) carries
	// the `::T` value-kind tag of a typed-bind pattern `$name::T`. Empty for
	// an ordinary binding. When `name == "_"` the bind is anonymous
	// (`_::T` — tests the kind, binds nothing). Erased in expression
	// position.
	type_test string
	// is_rest marks a `*$name`. In a PATTERN (cx-core-code:spec/03-approved/core/code.md §5.2 rules 11–13)
	// it is a rest-capture inside a map / sequence / array pattern: it binds
	// the unmatched items as a value of the surrounding kind — at any ONE
	// position of a sequence / array pattern (GAPS-1, #1810 §8). In an item
	// LIST — a call's arguments (§6.3, RULED: SPREAD-1, #1686), an array or
	// sequence literal's items, a list-sourced combinator's positional
	// sources (GAPS-1, #1810 §11/§13) — it is the spread, the pattern rest's
	// inverse: it READS `$name` and contributes its items there. A spread of
	// any other operand is a `program_spread_name` call (§12).
	is_rest bool
}

// pos is the node's source position (program_node_position)
@[inline]
pub fn (n ProgramNode) pos() Position {
	return program_node_position(n)
}

// ProgramBinding is the node itself, 32 bytes: the name and the packed position.
// The fields few bindings set (a path, a type test, the rest mark) are in a side
// record, nil when none is set. program_binding builds one from its fields; the
// methods of the fields' names read them back.
pub struct ProgramBinding {
pub:
	name string
	x    &ProgramBindingX = unsafe { nil }
	at   NodePos
}

pub struct ProgramBindingX {
pub:
	path      []ProgramPathStep
	type_test string
	is_rest   bool
}

pub fn program_binding(f ProgramBindingFields) ProgramBinding {
	mut x := &ProgramBindingX(unsafe { nil })
	if f.path.len != 0 || f.type_test.len != 0 || f.is_rest {
		x = &ProgramBindingX{
			path:      f.path
			type_test: f.type_test
			is_rest:   f.is_rest
		}
	}
	return ProgramBinding{
		name: f.name
		x:    x
		at:   node_pos(f.pos)
	}
}

@[inline]
pub fn (b &ProgramBinding) path() []ProgramPathStep {
	return if isnil(b.x) { no_path_steps } else { b.x.path }
}

@[inline]
pub fn (b &ProgramBinding) type_test() string {
	return if isnil(b.x) { '' } else { b.x.type_test }
}

@[inline]
pub fn (b &ProgramBinding) is_rest() bool {
	return !isnil(b.x) && b.x.is_rest
}

@[inline]
pub fn (b &ProgramBinding) pos() Position {
	return b.at.pos()
}

pub fn (b &ProgramBinding) fields() ProgramBindingFields {
	return ProgramBindingFields{
		name:      b.name
		path:      b.path()
		pos:       b.pos()
		type_test: b.type_test()
		is_rest:   b.is_rest()
	}
}

pub fn (a ProgramBinding) == (b ProgramBinding) bool {
	return a.name == b.name && a.path() == b.path() && a.at == b.at
		&& a.type_test() == b.type_test() && a.is_rest() == b.is_rest()
}

// ProgramPathStep is one element of a binding's path. `kind` selects
// between child (`/`), attr (`@`), member (`.`), descendant (`//`),
// parent (`/..`), and wildcard_children (`/*`). Each step may carry
// zero or more trailing `[…]` predicates (general
// PredicateExpr).
pub struct ProgramPathStep {
pub:
	kind PathStepKind @[required]
	name string @[required]
	// computed_name (#925, RULED: PYE-1a/PYE-1b) — non-empty marks a
	// COMPUTED step name `$binding` (`$m.$k`, `$x/$k`, `$x//$k`, `$x@$k`):
	// the step's name resolves from the binding's value at walk time
	// (resolve_computed_steps in the evaluator). `name` is empty on a
	// computed step. The computed name is a BARE binding — no inner path,
	// no QName fold; a non-scalar / empty / kind-inadmissible resolution
	// refuses loudly (refuse-never-invent).
	computed_name string
	// name_kind — set ONLY by the evaluator's resolve_computed_steps on the
	// RESOLVED copy of a computed step: the CXDM kind of the resolved name
	// value. A resolved MEMBER step with a non-string kind looks up the map
	// key by the full (kind, image) identity (`$m.$k` with $k = int 1 finds
	// the int key, never the string '1'). Empty on every parsed step.
	name_kind string
	// kind_test carries a [131b] kind test written in binding-step
	// NodeTest position (`$x/node()`, `$x//text()`). `.none` = test by
	// name, the pre-existing behaviour; otherwise `name` is empty and the
	// kind test is the whole NodeTest. `kind` still carries the AXIS the
	// step walks (child for `/`, descendant for `//`), so the two are
	// orthogonal exactly as [131] separates AxisSpecifier from NodeTest.
	kind_test ProgramPathKindTest
	predicates []ProgramPathPredicate
}

// computed_expr (GAPS-2, cx-private#1819 §17; grammar [135c]) — a MEMBER step
// whose key is a computed FORM, `$m.[EXPR]`, is carried as a member step with
// an empty `name`, no `computed_name`, no kind test, and the form as its FIRST
// predicate (an `.expr` predicate whose body is the bracketed form). The
// parser builds no other member step with an empty name, so the shape is
// unambiguous; carrying the form as a predicate body keeps every walker that
// reads a step's predicates (free-name capture, planar placement, identity,
// the AST codecs) reading the form's names too, and the fused-bracket
// predicate emission spells it back as written (`.[$concat "a"]`). The
// evaluator (resolve_computed_steps) evaluates the form, keys the step by its
// value, and applies the remaining predicates (step_predicates) as the step's.
pub fn (s ProgramPathStep) computed_expr() ?ProgramNode {
	if s.kind != .member || s.name != '' || s.computed_name != '' || s.kind_test != .none
		|| s.predicates.len == 0 || s.predicates[0].kind != .expr {
		return none
	}
	return s.predicates[0].body
}

// step_predicates — the step's own predicates: every predicate but a computed
// member step's leading key form (computed_expr).
pub fn (s ProgramPathStep) step_predicates() []ProgramPathPredicate {
	if _ := s.computed_expr() {
		return s.predicates[1..]
	}
	return s.predicates
}

pub enum PathStepKind {
	child  // /name
	attr   // @name or /@name
	member // .name (map-key access)
	wildcard_children // /*  — all child elements
	descendant        // /name — descendant-or-self::node()/child::name (G1)
	descendant_wildcard // /* — every descendant element (G1)
	parent            // .. — parent axis (G2)
}

// ProgramCall represents `name(args) [? | !]?`. `fallible` corresponds to
// the `?` postfix, `must_succeed` to `!`; both false is the default
// total form. The two are mutually exclusive — the parser enforces this.
pub struct ProgramCallFields {
pub:
	name         string @[required]
	args         []ProgramNode
	fallible     bool
	must_succeed bool
	// explicit_call is true when the source used the call form `name(...)`
	// (parens present), false for a bare reference `name`. Per 
	// D1, a bare reference to a function in value position yields a
	// first-class function VALUE rather than calling it; a 0-arg call is
	// written `name()`. A bare name resolving to a non-function binding is
	// the ordinary variable reference.
	explicit_call bool
	// arg_labels is parallel to args: a non-empty entry is
	// the `:label` of a named call-argument `name(:label v)`; an empty
	// entry marks a positional argument. Empty/absent for all-positional
	// calls.
	arg_labels   []string
	// path (RULED CRS-1, 2026-08-20, #862) carries the optional postfix
	// step run applied to the call RESULT — `[$first $h]@v`,
	// `[$nth $xs $i]/*` — mirroring ProgramBinding.path: the same [135a]
	// compact-step subset, byte-adjacency-gated to the closing `]` (or
	// `?`/`!`). Stepping a call result is semantically identical to
	// binding the result and stepping the binding (code.md §6.2). Empty
	// for step-less calls.
	path         []ProgramPathStep
	pos          Position
}

// ProgramCall is the node itself, 48 bytes: the arguments are a pointer and a count,
// the marks one byte. The label list (nearly always all empty: then one mark stands for
// it) and the path are in a side record.
pub struct ProgramCall {
pub:
	name string
	x    &ProgramCallX = unsafe { nil }
	at   NodePos
	a    voidptr // the arguments' first ProgramNode, n of them
	n    u32
	m    u8 // call_mark_*
}

pub struct ProgramCallX {
pub:
	arg_labels []string
	path       []ProgramPathStep
}

const call_mark_fallible = u8(1)
const call_mark_must_succeed = u8(2)
const call_mark_explicit = u8(4)
// the label list is as long as the arguments and every label is empty
const call_mark_blank_labels = u8(8)

pub fn program_call(f ProgramCallFields) ProgramCall {
	mut m := u8(0)
	if f.fallible {
		m |= call_mark_fallible
	}
	if f.must_succeed {
		m |= call_mark_must_succeed
	}
	if f.explicit_call {
		m |= call_mark_explicit
	}
	mut labels := unsafe { no_strings }
	if f.arg_labels.len != 0 {
		if f.arg_labels.len == f.args.len && f.arg_labels.len <= blank_labels.len
			&& f.arg_labels.all(it.len == 0) {
			m |= call_mark_blank_labels
		} else {
			labels = unsafe { f.arg_labels }
		}
	}
	mut x := &ProgramCallX(unsafe { nil })
	if labels.len != 0 || f.path.len != 0 {
		x = &ProgramCallX{
			arg_labels: labels
			path:       f.path
		}
	}
	return ProgramCall{
		name: f.name
		x:    x
		at:   node_pos(f.pos)
		a:    list_data(f.args.data, f.args.len)
		n:    u32(f.args.len)
		m:    m
	}
}

@[inline]
pub fn (c &ProgramCall) args() []ProgramNode {
	return node_list(c.a, c.n)
}

@[inline]
pub fn (c &ProgramCall) fallible() bool {
	return c.m & call_mark_fallible != 0
}

@[inline]
pub fn (c &ProgramCall) must_succeed() bool {
	return c.m & call_mark_must_succeed != 0
}

@[inline]
pub fn (c &ProgramCall) explicit_call() bool {
	return c.m & call_mark_explicit != 0
}

@[inline]
pub fn (c &ProgramCall) arg_labels() []string {
	if c.m & call_mark_blank_labels != 0 {
		return unsafe { blank_labels[..int(c.n)] }
	}
	return if isnil(c.x) { no_strings } else { c.x.arg_labels }
}

@[inline]
pub fn (c &ProgramCall) path() []ProgramPathStep {
	return if isnil(c.x) { no_path_steps } else { c.x.path }
}

// storage_key is the node's identity for a table kept beside the tree: the address of its
// list, or the node's own when the list is empty
pub fn (c &ProgramCall) storage_key() voidptr {
	if c.n == 0 {
		return unsafe { voidptr(c) }
	}
	return c.a
}

@[inline]
pub fn (c &ProgramCall) pos() Position {
	return c.at.pos()
}

pub fn (c &ProgramCall) fields() ProgramCallFields {
	return ProgramCallFields{
		name:          c.name
		args:          c.args()
		fallible:      c.fallible()
		must_succeed:  c.must_succeed()
		explicit_call: c.explicit_call()
		arg_labels:    c.arg_labels()
		path:          c.path()
		pos:           c.pos()
	}
}

pub fn (a ProgramCall) == (b ProgramCall) bool {
	return a.name == b.name && a.m == b.m && a.n == b.n && a.at == b.at && a.args() == b.args()
		&& a.arg_labels() == b.arg_labels() && a.path() == b.path()
}

// ProgramPatternHeadKind selects between named, wildcard, deep-wildcard,
// and type-guard heads per cx-core-code:spec/03-approved/core/code.md §5.
pub enum ProgramPatternHeadKind {
	named       // element name
	wildcard    // *
	deep        // **
	type_guard  // :User
}

// ProgramPatternHead carries the pattern's head selector and optional
// `$bind` binding for the matched node.
pub struct ProgramPatternHead {
pub:
	kind  ProgramPatternHeadKind @[required]
	value string  // element name, or '*', or '**', or 'User' (type-guard)
	bind  string  // empty if no $bind
}

// ProgramPatternAttrKind selects between attribute predicate forms.
pub enum ProgramPatternAttrKind {
	existence  // @name
	absence    // @!name
	equality   // @name=expr
	comparison // @name relop expr
	type_test  // @name::T  (cx-core-code:spec/03-approved/core/code.md §5.2 rule 14, attribute position)
	// @* $a — the attribute REST (grammar [126d]; RULED: 1270-Q1). Binds the
	// attributes the pattern's OTHER `@` predicates do not name, as a map in
	// the candidate's own attribute order; `{}` when none remain. `name` is
	// empty and `bind` carries the binding.
	rest
}

// ProgramPatternAttr is one attribute predicate on a pattern.
pub struct ProgramPatternAttr {
pub:
	kind  ProgramPatternAttrKind @[required]
	name  string @[required]
	op    string             // '=', '!=', '<', '<=', '>', '>=', or '' for existence/absence
	value ?ProgramNode           // None for existence/absence
	// type_name carries the `::T` value-kind tag for a `type_test` attr
	// predicate (`@age::int`); empty for the other kinds.
	type_name string
	// bind carries the binding NAME of an attribute-REST predicate
	// (`@* $a` → 'a'); empty for every other kind. The rest is the one attr
	// predicate with no attribute name of its own, so it needs its own slot
	// rather than borrowing `name` (which every other kind reads as the
	// attribute to look up).
	bind string
}

// ProgramPattern is the structural shape match per cx-core-code:spec/03-approved/core/code.md §5.
// `direct: true` activates :direct adjacency-strict child matching.
pub struct ProgramPattern {
pub:
	head   ProgramPatternHead @[required]
	attrs  []ProgramPatternAttr
	direct bool
	body   []ProgramNode  // children: ProgramPattern | ProgramBinding | ProgramWildcard
	pos    Position
}

// ProgramWildcard represents `*` or `**` appearing as a child matcher
// inside a ProgramPattern body. Distinguished from ProgramPatternHead's
// wildcard/deep kinds (which are head selectors, not children).
pub struct ProgramWildcard {
pub:
	deep bool  // false for *, true for **
	pos  Position
}

// ProgramSlotKind distinguishes labeled (`:label expr`) and positional
// (bare expr) directive slots.
pub enum ProgramSlotKind {
	labeled
	positional
}

// ProgramSlot carries one directive argument slot.
pub struct ProgramSlot {
pub:
	kind  ProgramSlotKind @[required]
	label string      // empty for positional
	value ProgramNode @[required]
}

// ProgramAttr carries one element-construction attribute clause —
// `name=value` on the head of a CX element literal, where `value` is
// evaluated at the call site (so `[code lang=$l $s]` evaluates `$l`
// in scope and stores its stringified value as the attribute's value
// on the constructed Element). This is the expression-position
// dual of pattern attribute predicates (`ProgramPatternAttr`); the
// pattern form filters/binds, the literal form constructs.
pub struct ProgramAttr {
pub:
	name  string      @[required]
	value ProgramNode @[required]
	// data_type — the D3 attribute ascription `name::T=value` (lexicon §7
	// [L50]; grammar [55]): the canonical type name (`u16`, `bytes`,
	// `decimal`, …) when the attribute carries a glued `::T` annotation,
	// '' when untyped. Eval coerces the value from its ORIGINAL source
	// token (never the auto-typed re-rendering) and rides `T` on the
	// constructed cx.Attribute's data-type carrier, mirroring the DATA
	// reading's typed-attribute arm exactly (#466). Attributes are
	// scalar-only (D2), so this is never an array type.
	data_type string
}

// ProgramDirective is the universal directive AST shape. `name` is one of
// the directive names per cx.directive_names (the registry is the
// count of record — a literal number here goes stale, #705); the parser
// enforces membership and raises CXER0100 on miss.
pub struct ProgramDirectiveFields {
pub:
	name  string @[required]
	slots []ProgramSlot
	// path (RULED PS-1, 2026-08-20, #886) carries the optional [135a]
	// compact-step postfix applied to the directive's RESULT —
	// `[?let …]/name`, `[?if …]@attr` — mirroring ProgramCall.path
	// (RULED CRS-1): byte-adjacency-gated to the closing `]`, the BP-1
	// axis:: refusal inherited from the ONE shared step parser. Stepping
	// a directive result is semantically identical to binding the result
	// and stepping the binding (code.md §6.2). Empty for step-less forms.
	path  []ProgramPathStep
	pos   Position
	// pre (cx-core-code#142 lever 2): a program-level `[?def]`'s DefNode and
	// body AST, parsed once by parse_program_eval from the program's own
	// tokens; nil on every other parse and whenever that pre-parse could
	// differ from the evaluator's own (pre_parse_def). Not a slot: nothing
	// that walks a directive's slots sees a def's body through it.
	pre &PreDef = unsafe { nil }
}

// ProgramDirective is the node itself, 48 bytes: the slots are a pointer and a count;
// the path and a moved def (pre) are in a side record.
pub struct ProgramDirective {
pub:
	name string
	x    &ProgramDirectiveX = unsafe { nil }
	at   NodePos
	s    voidptr // the first ProgramSlot, n of them
	n    u32
}

pub struct ProgramDirectiveX {
pub:
	path []ProgramPathStep
	pre  &PreDef = unsafe { nil }
}

pub fn program_directive(f ProgramDirectiveFields) ProgramDirective {
	mut x := &ProgramDirectiveX(unsafe { nil })
	if f.path.len != 0 || !isnil(f.pre) {
		x = &ProgramDirectiveX{
			path: f.path
			pre:  f.pre
		}
	}
	return ProgramDirective{
		name: f.name
		x:    x
		at:   node_pos(f.pos)
		s:    list_data(f.slots.data, f.slots.len)
		n:    u32(f.slots.len)
	}
}

@[inline]
pub fn (d &ProgramDirective) slots() []ProgramSlot {
	return slot_list(d.s, d.n)
}

@[inline]
pub fn (d &ProgramDirective) path() []ProgramPathStep {
	return if isnil(d.x) { no_path_steps } else { d.x.path }
}

@[inline]
pub fn (d &ProgramDirective) pre() &PreDef {
	return if isnil(d.x) { &PreDef(unsafe { nil }) } else { d.x.pre }
}

// storage_key is the node's identity for a table kept beside the tree: the address of its
// list, or the node's own when the list is empty
pub fn (d &ProgramDirective) storage_key() voidptr {
	if d.n == 0 {
		return unsafe { voidptr(d) }
	}
	return d.s
}

@[inline]
pub fn (d &ProgramDirective) pos() Position {
	return d.at.pos()
}

pub fn (d &ProgramDirective) fields() ProgramDirectiveFields {
	return ProgramDirectiveFields{
		name:  d.name
		slots: d.slots()
		path:  d.path()
		pos:   d.pos()
		pre:   d.pre()
	}
}

pub fn (a ProgramDirective) == (b ProgramDirective) bool {
	return a.name == b.name && a.n == b.n && a.at == b.at && a.slots() == b.slots()
		&& a.path() == b.path() && voidptr(a.pre()) == voidptr(b.pre())
}

// PreDef is ProgramDirective.pre: what eval_def otherwise computes from the
// directive's raw source — parse_def(raw), then the body parsed at its place.
pub struct PreDef {
pub:
	def  DefNode
	body Program
}

// ProgramForClauseKind enumerates the for-comprehension clause vocabulary
// per cx-core-code:spec/03-approved/core/code.md §7.
pub enum ProgramForClauseKind {
	generator   // $bind :in source
	filter      // :where expr
	binding     // :let $bind = expr
	order_by    // [order-by KEY (asc|desc)? (KEY (asc|desc)?)*] — the keys ride
	//              ProgramForClause.order_keys (RULED: ORDK-1)|desc]
	group_by    // :group-by expr
	limit       // :limit expr
	par         // :par         — parallel generator evaluation (§7.3)
	lazy        // [lazy]       — lazy evaluation, yield-as-ready (§7.4;
	//              renamed from [stream] by U1.1a / #763: 'stream' is the
	//              delivery concept's name, and this kind's enum spelling
	//              is IN the Tier-2 preimage — c.kind.str() — so the
	//              rename moves the address of any hint-using def; the
	//              corpus had zero)
	ordered     // :ordered     — preserve input order under :par (§7.3)
	take        // take N, short-circuit after N yields
	drop        // drop N, skip first N candidates
	takewhile   // takewhile P, yield until predicate first fails
	dropwhile   // dropwhile P, skip while predicate holds, then yield
	fail_fast   // :fail-fast   — under :par, short-circuit on the FIRST
	//              observed [err] (stop dispatching, discard in-flight)
	//              instead of the default earliest-input-index surfacing;
	//              a no-op without :par (grammar [129r], code.md §7.3 —
	//              stream-2 W1, #711 item 3: it previously mis-parsed as a
	//              pattern-generator named fail-fast)
	window      // [window $W [partition-by EXPR]? [order-by KEY …]? [rows LO HI]?]
	//              — an analytic window over the frames reaching it (code.md
	//              §7.2a; planar_algebra.md L98's seam filled as a CLAUSE,
	//              cx-private#800 member 3 / #797). Appended LAST: the kind's
	//              enum spelling is in the Tier-2 preimage (c.kind.str()), so
	//              no existing kind moves.
	pivot_by    // [pivot-by EXPR (in LIST)?] — cx pivots (cx-core-code#250): the
	//              column axis of the [group-by] before it; each group's row
	//              carries one column per distinct EXPR value, holding the
	//              yield's aggregate over that cell (code.md §7.2). Appended
	//              LAST for the same Tier-2 preimage reason as window.
}

// ProgramForClause is one clause of a for-comprehension.
pub struct ProgramForClause {
pub:
	kind      ProgramForClauseKind @[required]
	bind      string       // generator / binding
	source    ?ProgramNode     // generator
	expr      ?ProgramNode     // filter / binding / group-by / limit / take / drop / …
	// order-by (RULED: ORDK-1, #1761): the clause's keys IN ORDER — the items
	// sort by the first, ties by the second, and so on, each key with its own
	// direction. An order-by clause carries its keys here and nowhere else
	// (`expr` stays unset on it); the parser admits one order-by clause per
	// comprehension and at least one key in it.
	order_keys []ProgramOrderKey
	// pattern (GAPS-1, #1810 §6): a `[= PATTERN value]` binding clause's
	// destructuring PATTERN — any [140a] MatchPattern; `bind` is then '_' and
	// `expr` the value. The value is matched once per frame and a value the
	// pattern does not match is the single-arm `[?match]`'s NO_MATCH refusal.
	// none for every other clause, and for a `[= $name value]` binding.
	pattern ?ProgramNode
	// par width (#94): for a `.par` clause, `par_width` = the explicit `[par N]`
	// worker bound (N≥1), 0 = unspecified (`[par]` → default ncpu); when
	// `par_max` is set (`[par max]`) the bound is ncpu. Invalid widths
	// (0 / negative / non-integer / multiple / non-`max` ident) are rejected at
	// parse time, so a `.par` clause in the AST only ever holds a valid width.
	par_width int
	par_max   bool
	// after_yield (cx-core-data#85): the clause was written AFTER the yield — an
	// execution modifier ([par], [lazy], [ordered], [fail-fast]) may stand on
	// either side of it (code.md §7.1, §7.3's `[yield [run $t]] [par N]`). The
	// two places run the same; the flag keeps the spelling, so the canonical
	// text writes the clause back where it stood and the fmt fingerprint
	// counts the place. false for every clause before the yield.
	after_yield bool
	// having (cx-core-code#248, cx pivots): a `.filter` clause written as
	// `[having COND]` — the filter over the groups of the `[group-by]` before
	// it, which runs once per group as a `[where]` written after the
	// `[group-by]` does (code.md §7.2). The two run the same; the flag keeps
	// the spelling, so the canonical text writes the clause back as `having`.
	// false for every other clause, and for a `[where]`.
	having bool
	// pivot_in (cx-core-code#250, cx pivots): a `.pivot_by` clause's explicit
	// column list — `[pivot-by EXPR in LIST]` — the columns in the order
	// listed; none ⇒ the distinct EXPR values sorted. `expr` is the pivot key.
	// none for every other clause.
	pivot_in ?ProgramNode
	// join (cx-core-code#251, cx pivots): `[join SOURCE on COND as=NAME]` is
	// parsed as the two clauses it means — a `.generator` over SOURCE binding
	// NAME, marked `join`, and the `.filter` COND right after it, marked
	// `join_on` — so every pass that knows a nested `[in]` + `[where]` (the
	// fused join kernel's hash join among them) runs it unchanged. The marks
	// keep the spelling: the canonical text writes the pair back as one
	// [join …]. `join_left` (`left=true`, on the generator) keeps a row no
	// item of SOURCE matches, with NAME bound to null. false for every other
	// clause.
	join      bool
	join_left bool
	join_on   bool
	// per_group (cx-core-code#252, cx pivots): a `.limit` clause written
	// `[limit N per-group=true]` — after `[group-by K] [order-by …]` it keeps
	// the first N rows of each group in that order and the comprehension yields
	// one item per kept row (code.md §7.2). false for every other clause.
	per_group bool
	// window (code.md §7.2a): `bind` is the window's name ($W), `expr` its
	// [partition-by] key (none ⇒ one partition), `order_keys` its [order-by]
	// keys (none ⇒ the partition in frame order), and the [rows LO HI] frame:
	// window_rows false ⇒ no [rows] (the whole partition); otherwise
	// window_lo / window_hi are row offsets from the current row (negative
	// preceding, 0 current, positive following) and *_unbounded marks the
	// `unbounded` bound on that side.
	window_rows         bool
	window_lo           i64
	window_hi           i64
	window_lo_unbounded bool
	window_hi_unbounded bool
	// pos is the clause's own `[` (cx-private#1812 gap-187): a generator's
	// NO_MATCH refusal names the `[in …]` clause it came from. Zero for a
	// clause built without a source position. Not part of any identity —
	// the canonical text and the Tier-2 preimage never read it.
	pos Position
}

// ProgramOrderKey is one key of an `[order-by …]` clause (RULED: ORDK-1):
// the expression evaluated once per item, and the direction written after it
// — 'asc', 'desc', or '' when none is written (code.md §7.2: `asc` is the
// default; the written/unwritten difference is kept so the canonical program
// text and the Tier-2 preimage reproduce the source spelling).
pub struct ProgramOrderKey {
pub:
	expr      ProgramNode
	direction string
	// tuple (cx-core-code#254, cx pivots): the clause's keys were written as ONE
	// tuple, each with its own direction inside it — `[order-by ($r.total desc,
	// $r.name)]` — and carry the same keys as `[order-by $r.total desc $r.name]`.
	// Set on every key of that clause; the canonical text writes the tuple back.
	tuple bool
}

// expr_nodes returns a clause's expression payload — its `expr` when it has
// one, and an [order-by] clause's key expressions in key order (RULED:
// ORDK-1) — never a generator's source. A consumer that reads "the clause's
// expression" reads it through this, so an order-by key is never missed.
pub fn (c ProgramForClause) expr_nodes() []ProgramNode {
	mut out := []ProgramNode{cap: c.order_keys.len + 1}
	if e := c.expr {
		out << e
	}
	for k in c.order_keys {
		out << k.expr
	}
	return out
}

// ProgramForCompYieldForm — per-iteration result shape.
//   - sequence : `:yield X`         (X is a scalar / element / inline
//                                   sequence; inner sequences flatten
//   - array    : `:yield-array X`   (each yield wraps as an Array;
//                                   arrays do NOT flatten)
//   - map      : `:yield-map K => V` (each yield is a (key, value)
//                                   pair; requires `[?for-map]` outer)
pub enum ProgramForCompYieldForm {
	sequence
	array
	map
}

// ProgramForCompOuterForm — outer container of the for-comp result
//   - sequence : `[?for]`        — default, Sequence-shaped result
//   - array    : `[?for-array]`  — preserves Array outer structure
//   - map      : `[?for-map]`    — Map outer; requires `:yield-map`
pub enum ProgramForCompOuterForm {
	sequence
	array
	map
}

// ProgramProjectStep (cx-core-code#262, cx pivots) is one projection clause of a [?for]:
// `[select a b …]` keeps the yielded record's named fields, in the order listed;
// `[rename old new …]` renames fields where they stand (pairs). Each names at least one
// field; a rename names whole pairs. The steps run on the yielded record in written order.
pub struct ProgramProjectStep {
pub:
	rename bool     // false: [select …]; true: [rename …]
	names  []string // select: the kept fields, in order; rename: old, new, old, new, …
	pos    Position
}

// ProgramForComp is the for-comprehension specialisation of ProgramDirective
// with name='for' / 'for-array' / 'for-map'. AST consumers MAY treat as a
// ProgramDirective; the explicit shape exists for evaluator and renderer
// ergonomics per spec/03-approved/core/ast.md §"ProgramForComp".
//
// `yield` carries the body of the yield clause (or, for `:yield-map`, the
// key expression). `yield_value` carries the value expression for
// `:yield-map K => V`; it is `none` for the scalar / array yield forms.
pub struct ProgramForComp {
pub:
	clauses     []ProgramForClause
	// projection (cx-core-code#262, cx pivots): the comprehension's [select …] and
	// [rename …] clauses, in written order — applied to the record the yield
	// produces, after every other clause (code.md §7.2). Empty when none is written.
	projection  []ProgramProjectStep
	yield       ProgramNode @[required]
	yield_value ?ProgramNode  // populated only when yield_form == .map
	yield_form  ProgramForCompYieldForm = .sequence
	outer_form  ProgramForCompOuterForm = .sequence
	// path (RULED PS-1, 2026-08-20, #886) — the optional [135a]
	// compact-step postfix on the comprehension's RESULT
	// (`[?for …]/name`), exactly as ProgramDirective.path. A stepped
	// for-comp is a READ over the materialized result — never a
	// streamable head. Empty for step-less forms.
	path        []ProgramPathStep
	pos         Position
}

// ── ProgramPathExpr (CXPath as value kind) ──────────────────────
//
// A CXPath surface like `//user[@active=true]/name` parses to a
// ProgramPathExpr. Per grammar [130]-[135], this is a
// value-kind AST node: at eval time it produces a sequence of matching
// nodes from the document. The terse `//step/step/...` form is canonical
// per D6.
//
// Chunk-1 foundation (this commit) covers descendant-rooted simple
// paths: `//name` and `//name/name` with implicit child axis on the
// trailing steps. Predicates `[…]`, the full 12-axis enumeration,
// absolute `/`-rooted paths, relative paths, sequence operators
// (union/intersect/except), and BindingPath `$x/step+` are subsequent
// chunks.

// ProgramPathExpr is one CXPath value-kind expression.
pub struct ProgramPathExpr {
pub:
	leading ProgramPathLeading @[required]
	steps   []ProgramPathExprStep
	pos     Position
}

// ProgramPathLeading selects how the path is anchored.
pub enum ProgramPathLeading {
	descendant   // '//' — search at any depth (descendant-or-self axis)
	absolute     // '/'  — anchored at the document root
	relative     // bare step — relative to context item (Chunk N)
}

// ProgramPathExprStep is one step in a PathExpr's step list per grammar [131]:
//   Step ::= (AxisSpecifier '::')? NodeTest Predicate*
// Named distinctly from ProgramPathStep (which is the BindingPath step
// shape used by `$x/foo`) — the two surface forms share conceptual
// kinship but differ in axis vocabulary and predicate scope; keeping
// them separate avoids cross-form leakage.
// Chunk-1 set the axis from leading ('/'/'//') + step position. Chunk-2
// adds explicit axis prefixes (`axis::name`) and predicates (`[…]`); the
// `axis_explicit` flag controls canonical emit so default axes round-trip
// as bare steps while explicit ones emit `axis::`.
pub struct ProgramPathExprStep {
pub:
	axis          ProgramPathAxis @[required]
	axis_explicit bool   // true when source used `axis::name` form
	name          string // element name; '*' for wildcard NodeTest.
	                     // For ns_kind == .any_ns this carries the local
	                     // name (e.g. `*:user` → name='user', ns_kind=.any_ns).
	                     // For ns_kind == .prefix_any_local this is '*'.
	                     // For ns_kind == .prefix_local this is the local
	                     // name; ns_prefix carries the prefix.
	ns_kind       ProgramPathNsKind // namespace-test shape
	ns_prefix     string // populated when ns_kind ∈ {prefix_local, prefix_any_local}
	// kind_test carries the [131b] kind-test forms `node()` / `text()` /
	// `element()` / `attribute()`. `.none` (the default) means the step
	// tests by NAME — `name`/`ns_kind`/`ns_prefix` govern. When it is
	// anything else those three fields are EMPTY: the kind test is the
	// whole NodeTest, exactly as ast-bin.md's node-test discriminator
	// table records it (payload `""` for 0x04..0x07). One carrier, so the
	// spelling can never drift from the test — emit derives the source
	// form from the enum via kind_test.spelling().
	kind_test     ProgramPathKindTest
	predicates    []ProgramPathPredicate
	bind          string // `(bind $NAME)` step annotation [160a]; '' if absent
	pos           Position
}

// ProgramPathKindTest selects the [131b] kind-test NodeTest forms. Node
// KINDS, not names: a kind test admits every node of that kind on the
// step's axis and nothing else. Semantics per ast.md's node-test table:
//
//   any_node  — `node()`      any node on the axis (element, text,
//                             scalar, comment, PI, directive; on the
//                             attribute axis, every attribute)
//   text      — `text()`      character-data nodes only
//   element   — `element()`   element nodes only (≡ `*`)
//   attribute — `attribute()` attribute nodes only — so it is non-empty
//                             on the attribute axis alone; every other
//                             axis carries no attribute nodes and
//                             selects nothing (XPath 3.1 §3.3.2).
pub enum ProgramPathKindTest {
	none
	any_node
	text
	element
	attribute
}

// program_path_kind_test_names is the closed set of [131b] kind-test
// names. `Name '(' ')'` in NodeTest position is admitted iff the name is
// in this set; anything else is a parse error (a caller wanting a
// function call writes it in a predicate body, not in the NodeTest).
pub const program_path_kind_test_names = ['node', 'text', 'element', 'attribute']

// program_path_kind_test_from_name maps a bare kind-test name (no
// parens) to its enum. `none` for any other name — callers treat that as
// "not a kind test" and raise the unknown-kind-test error.
pub fn program_path_kind_test_from_name(name string) ProgramPathKindTest {
	return match name {
		'node'      { ProgramPathKindTest.any_node }
		'text'      { ProgramPathKindTest.text }
		'element'   { ProgramPathKindTest.element }
		'attribute' { ProgramPathKindTest.attribute }
		else        { ProgramPathKindTest.none }
	}
}

// spelling returns the canonical source form of a kind test, parens
// included per canonical.md §2.12.4 ("kind tests retain their
// parentheses on output"). Empty for `.none`, which has no spelling of
// its own — the step's name/namespace fields carry it.
pub fn (k ProgramPathKindTest) spelling() string {
	return match k {
		.none      { '' }
		.any_node  { 'node()' }
		.text      { 'text()' }
		.element   { 'element()' }
		.attribute { 'attribute()' }
	}
}

// ProgramPathNsKind selects the namespace-test shape for a NodeTest per
// grammar [131b]. Default `.none` means "no namespace constraint": the
// existing `name` matches by source / expanded name as before. The other
// three forms are the namespace-wildcard NodeTests added.
pub enum ProgramPathNsKind {
	none              // bare `Name` or `*` — no namespace test
	any_ns            // `*:LocalName` — any namespace, specific local
	prefix_any_local  // `Prefix:*` — specific namespace, any local
	prefix_local      // `Prefix:LocalName` — fully qualified
}

// ProgramPathPredicateKind selects between the predicate forms a Step can
// carry per grammar [132]–[133].
//   - .position  : `[INT]` 1-indexed positional filter (sugar over
// `[$_position = INT]`)
//   - .attr_test : `[@name]` / `[@!name]` / `[@name=val]` / `[@name op val]`
// (sugar over `[$_@name op val]`)
//   - .expr      : general PredicateExpr — any ProgramExpr coerced via EBV
//                  with `$_` / `$_position` / `$_last` in scope
pub enum ProgramPathPredicateKind {
	position
	attr_test
	expr
}

// ProgramPathPredicate is one `[…]` predicate on a Step. Multiple
// predicates on a Step are conjunctive (all must hold; applied
// left-to-right). Carries the shape needed for each kind via tagged
// fields; only the fields relevant to `kind` are populated.
//
// For `.attr_test`, the same enum / op grammar as ProgramPatternAttr
// applies — eval reuses `match_attr` (matcher.v) verbatim for spec
// equivalence with `[?match]` attribute predicates.
//
// For `.expr`, `body` is the parsed ProgramNode of the predicate body.
// At eval time, `$_` / `$_position` / `$_last` are bound in the env
// before evaluating `body`; the result is coerced via EBV.
pub struct ProgramPathPredicate {
pub:
	kind ProgramPathPredicateKind @[required]
	// .position
	int_index i64
	// .attr_test
	attr_kind  ProgramPatternAttrKind
	attr_name  string
	attr_op    string
	attr_value ?ProgramNode
	// type_name carries the `::T` value-kind tag of a `.type_test` attr
	// predicate (`[@age::int]` — §5.2 rule 14 semantics in predicate
	// position); empty for the other kinds. #772: the parser previously
	// dropped it, degrading every type-test predicate to an existence
	// test.
	type_name string
	// .expr
	body       ?ProgramNode
	pos        Position
}

// ProgramPathAxis enumerates the 12 XPath 3.1 axes.
// Chunk-1 implements child + descendant_or_self; the remaining ten are
// declared here so subsequent chunks plug in without enum churn.
pub enum ProgramPathAxis {
	child
	descendant
	descendant_or_self
	parent
	ancestor
	ancestor_or_self
	following_sibling
	preceding_sibling
	following
	preceding
	self_axis     // 'self' — V keyword, renamed
	attribute
}

// ProgramLiteralKind selects between literal kinds.
pub enum ProgramLiteralKind as u8 {
	string_lit
	int_lit
	// D-H: a bare decimal integer literal that OVERFLOWS i64 auto-
	// promotes to bigint (stays numeric) rather than degrading to a string.
	// The verbatim digit text (sign-normalized, `_` stripped) is carried in
	// `str_val`; eval produces a ScalarNode with data_type=.bigint_type.
	// Mirrors the data reading's try_autotype bigint fallback so the two
	// readings agree on over-i64 integers.
	bigint_lit
	// I1 stream 11 (owner ruling 2b): a bare FIXED-POINT fraction literal
	// is a DECIMAL — exact, scale-preserving. The normalized image rides
	// `str_val`; eval → ScalarNode of data_type=.decimal_type. Exponent-
	// form literals stay float_lit — the kinds are lexically
	// self-describing, mirroring the data reading's try_autotype.
	decimal_lit
	float_lit
	bool_lit
	duration_lit
	// [L26]: calendar-span literal `3mo`/`1y`. Verbatim text in
	// `dur_val` (shared field with duration_lit); eval → ScalarNode of
	// data_type=.period_type.
	period_lit
	// Lexicon §9 [L23]/[L24]: temporal scalars. The verbatim
	// source text is carried in `str_val`; eval produces a ScalarNode
	// with data_type=.date_type / .datetime_type and value=the source.
	date_lit
	datetime_lit
	sequence_lit  // (a, b, c)
	array_lit     // [a, b, c]
	map_lit       // {k: v, …}
	cx_element    // [name body...]  — element-shaped CX literal
	block         // implicit top-level multi-statement program (eval
	              // each in order; return last value). Parsers emit this
	              // ONLY at program root with multiple statements.
	// atom literal — surface `:NAME`. Carries the
	// atom name in `str_val` (without the leading colon). At eval
	// time produces a ScalarNode with data_type=.atom_type and
	// value=sv_of(name). IDENTITY (canonical/hash/structural)
	// is type-strict — an atom never shares an address with the
	// same-named string; the [$eq] builtin's VALUE equality atomizes
	// and compares them equal (RULED: CO-11).
	atom_lit
	// DATA↔PROGRAM SEAM: an embedded pure-DATA construct the program
	// surface carries verbatim — raw text `[#…#]`, an entity / character
	// reference `&…;` / `&#…;`, or a declaration `[!…]` (DTD declarations +
	// `[!DOCTYPE …]`). The program lexer captures the construct's SPAN and the
	// parser delegates to the proven data reader (`cx.parse_data_node`), storing
	// the resulting `cx.Node` in `node`; eval returns it as-is. This keeps the
	// "data = a program that evaluates to itself" seam closed BY CONSTRUCTION —
	// the program (eval) reading of these constructs IS the data reading. The
	// verbatim span source is also kept in `str_val` for program-AST
	// re-emission (program_emit / program_xml / ast_json).
	node_lit
	// Lexicon §9 [L24a] (cx-private#1876): a time of day, `hh:mm:ss[.fff]`.
	// The verbatim source text is carried in `str_val`; eval produces a
	// ScalarNode with data_type=.time_type. Appended last (ordinals kept).
	time_lit
}

// ProgramLiteral carries a literal value. `kind` selects which of the
// optional fields is populated.
pub struct ProgramLiteralFields {
pub:
	kind    ProgramLiteralKind @[required]
	// bare_run — this literal came from a lexer BARE-VALUE RUN (#935 / #1384 /
	// RULED: CXF-5), not from a quoted string: `world.`, `0.0.0.0`, `ab:c`,
	// a dotted release tag. The DISTINCTION IS THE READING, not decoration (#1538): §9
	// [L25b] joins a comma-less body into one prose Text run when a BAREWORD is
	// present and declines the join when a QUOTED string is (a quoted run is
	// self-delimiting), and both arrive here as `.string_lit` when nothing
	// auto-types. Without this flag the glued run read as the quoted case, so
	// one word-final `.` anywhere in a prose body turned the whole body from
	// ONE text run into N discrete quoted items while the data reading answered
	// the run — the CXF-5 invariant broken by a kind, not by a scan.
	bare_run bool
	// prose_body — RULED: PROSE-1 (#1579): this cx_element's body is the
	// DATA reading of a prose body (`data_prose_body`): its bare_run items are
	// the data reading's text runs, each carrying in `src` its own SOURCE
	// spelling (a character reference kept as written), and every other item
	// was read where it stands. The emitter writes such a body back as prose
	// — each run's spelling bare, no separator invented beside an inline
	// element — because a quoted run is a different reading (#1538).
	prose_body bool
	// one_tuple — a sequence_lit written `(x,)`: ONE item and a trailing
	// comma. The program reading has one sequence either way, but the DATA
	// reading of `(x)` is no sequence literal at all (text), so the emitter
	// keeps the comma or `cx fmt` changed the data tree (FMT-3, FIX-1).
	one_tuple bool
	// splice_slot — a sequence_lit that is the DATA reading of ONE quoted prose slot
	// of an enclosing `(…)` sequence (`(1 'a' 2, 3)`): the enclosing literal
	// splices its items, as the data reading flattens it (cx-core-data#32).
	splice_slot bool
	str_val string         // string_lit
	// src — the ORIGINAL source token of a number-shaped literal
	// (int_lit / float_lit / bigint_lit and their [L20] string fallback),
	// spelling preserved (`0x3a7bd3e2`, `1_000`, `1.50`). Empty for every
	// literal not produced by parse_number_literal. An enclosing `::T`
	// ascription coerces from THIS text — never from the auto-typed value —
	// so `[hash::bytes 0x3a7bd3e2]` keeps its hex spelling instead of
	// int-coercing first (lexicon §7 [L50]: the annotation OVERRIDES §9
	// auto-typing; #457). Mirrors the data reading, whose
	// coerce_scalar_checked always receives the raw token.
	src     string
	int_val i64            // int_lit
	flt_val f64            // float_lit
	items   []ProgramNode      // sequence_lit / array_lit / map_lit values / cx_element body
	name    string         // cx_element head (empty when name_expr is set)
	// attrs — element-construction attributes `name=value` on a
	// cx_element. Each attr's value is a ProgramNode evaluated at
	// call time. Empty for non-cx_element kinds. See ProgramAttr for
	// the full rationale (pattern dual: ProgramPatternAttr).
	attrs   []ProgramAttr
	pos     Position
	bool_val bool          // bool_lit
	dur_val string         // duration_lit — preserved verbatim ('100ms')
	// slots — RETIRED (D014). The `[name … :label value]`
	// element-literal colon-slot SOURCE surface no longer parses: element
	// construction uses attributes (`code="x"`) and positional body only
	// (cx-core-code:spec/03-approved/core/code.md §9.1: `[ok VALUE]`, `[err code= message= …]`). The
	// parser never populates this list for cx_element kinds now; the field +
	// the eval reshape that consumed it remain as inert internal encoding
	// (slot-child path reads) and are always empty in practice.
	slots   []ProgramSlot
	// x — the fields only a few literal kinds set (cx-core-data#71): a map
	// literal's keys and their kinds and declaration kinds, a [?fn] parameter model, a dynamic
	// element name, a node_lit's node, a glued `::T`, a compact-step postfix.
	// nil on every literal that sets none of them — the scalar and plain element literals
	// that make up most of a body. Read them through the same-named methods
	// (`lit.path()`); a record is never written after construction (fields `pub:`), so
	// literals built from another's fields() may share it.
	x &ProgramLiteralX = unsafe { nil }
}

// ProgramLiteral is the node itself, 48 bytes whatever its kind. A literal sets few of its
// fields, and which ones follows from its kind, so `s` is the ONE text it carries (sk says
// which field that is) and `w` is either its items' address or its number. A literal that
// sets more than fits (attributes, the rare fields of ProgramLiteralX, a second text) keeps
// them in a side record. program_literal builds one from its fields; the methods of the
// fields' names read them back, each with the value it was built with.
pub struct ProgramLiteral {
pub:
	kind ProgramLiteralKind
	m    u8  // lit_mark_*
	sk   u8  // lit_text_*: the field `s` holds
	n    u32 // the items' count; 0: `w` is a number (or nothing)
	s    string
	w    voidptr // the first item, or the bits of int_val / flt_val (lit_mark_flt)
	r    &ProgramLiteralR = unsafe { nil }
	at   NodePos
}

// ProgramLiteralR is a literal's side record: its attributes, its rare fields, and what did
// not fit in the node.
pub struct ProgramLiteralR {
pub:
	attrs []ProgramAttr
	x     &ProgramLiteralX = unsafe { nil }
	o     &ProgramLiteralO = unsafe { nil }
}

// ProgramLiteralO holds the plain fields of a literal that sets more of them than the node
// carries (two texts, a number beside items), all of them as built.
pub struct ProgramLiteralO {
pub:
	str_val string
	src     string
	name    string
	dur_val string
	int_val i64
	flt_val f64
	slots   []ProgramSlot
}

const lit_mark_bare_run = u8(1)
const lit_mark_prose_body = u8(2)
const lit_mark_one_tuple = u8(4)
const lit_mark_splice_slot = u8(8)
const lit_mark_bool = u8(16)
// `w` is flt_val's bits, not int_val
const lit_mark_flt = u8(32)

const lit_text_none = u8(0)
const lit_text_str = u8(1)
const lit_text_src = u8(2)
const lit_text_name = u8(3)
const lit_text_dur = u8(4)
// str_val and src are the same text
const lit_text_str_src = u8(5)
// the texts, the numbers and the slots are in r.o
const lit_text_over = u8(6)

pub fn program_literal(f ProgramLiteralFields) ProgramLiteral {
	mut m := u8(0)
	if f.bare_run {
		m |= lit_mark_bare_run
	}
	if f.prose_body {
		m |= lit_mark_prose_body
	}
	if f.one_tuple {
		m |= lit_mark_one_tuple
	}
	if f.splice_slot {
		m |= lit_mark_splice_slot
	}
	if f.bool_val {
		m |= lit_mark_bool
	}
	mut sk := lit_text_none
	mut s := ''
	mut texts := 0
	if f.str_val.len != 0 {
		sk = lit_text_str
		s = f.str_val
		texts++
	}
	if f.src.len != 0 {
		if texts == 1 && f.src == f.str_val {
			sk = lit_text_str_src
		} else {
			sk = lit_text_src
			s = f.src
			texts++
		}
	}
	if f.name.len != 0 {
		sk = lit_text_name
		s = f.name
		texts++
	}
	if f.dur_val.len != 0 {
		sk = lit_text_dur
		s = f.dur_val
		texts++
	}
	fbits := math.f64_bits(f.flt_val)
	nums := int(f.int_val != 0) + int(fbits != 0) + int(f.items.len != 0)
	mut w := unsafe { nil }
	mut o := &ProgramLiteralO(unsafe { nil })
	// `w` holds a number's 64 bits only where a pointer is that wide; on a 32-bit target a
	// literal with a number keeps it in the side record.
	num_out := !node_word_64() && (f.int_val != 0 || fbits != 0)
	if texts > 1 || nums > 1 || f.slots.len != 0 || num_out {
		sk = lit_text_over
		s = ''
		o = &ProgramLiteralO{
			str_val: f.str_val
			src:     f.src
			name:    f.name
			dur_val: f.dur_val
			int_val: f.int_val
			flt_val: f.flt_val
			slots:   f.slots
		}
	} else if f.int_val != 0 {
		w = voidptr(u64(f.int_val))
	} else if fbits != 0 {
		w = voidptr(fbits)
		m |= lit_mark_flt
	}
	if f.items.len != 0 {
		w = f.items.data
	}
	mut r := &ProgramLiteralR(unsafe { nil })
	if f.attrs.len != 0 || !isnil(f.x) || !isnil(o) {
		r = &ProgramLiteralR{
			attrs: if f.attrs.len == 0 { no_attrs } else { f.attrs }
			x:     f.x
			o:     o
		}
	}
	return ProgramLiteral{
		kind: f.kind
		m:    m
		sk:   sk
		n:    u32(f.items.len)
		s:    s
		w:    w
		r:    r
		at:   node_pos(f.pos)
	}
}

@[inline]
pub fn (l &ProgramLiteral) bare_run() bool {
	return l.m & lit_mark_bare_run != 0
}

@[inline]
pub fn (l &ProgramLiteral) prose_body() bool {
	return l.m & lit_mark_prose_body != 0
}

@[inline]
pub fn (l &ProgramLiteral) one_tuple() bool {
	return l.m & lit_mark_one_tuple != 0
}

@[inline]
pub fn (l &ProgramLiteral) splice_slot() bool {
	return l.m & lit_mark_splice_slot != 0
}

@[inline]
pub fn (l &ProgramLiteral) bool_val() bool {
	return l.m & lit_mark_bool != 0
}

@[inline]
pub fn (l &ProgramLiteral) str_val() string {
	if l.sk == lit_text_str || l.sk == lit_text_str_src {
		return l.s
	}
	return if l.sk == lit_text_over { l.r.o.str_val } else { '' }
}

@[inline]
pub fn (l &ProgramLiteral) src() string {
	if l.sk == lit_text_src || l.sk == lit_text_str_src {
		return l.s
	}
	return if l.sk == lit_text_over { l.r.o.src } else { '' }
}

@[inline]
pub fn (l &ProgramLiteral) name() string {
	if l.sk == lit_text_name {
		return l.s
	}
	return if l.sk == lit_text_over { l.r.o.name } else { '' }
}

@[inline]
pub fn (l &ProgramLiteral) dur_val() string {
	if l.sk == lit_text_dur {
		return l.s
	}
	return if l.sk == lit_text_over { l.r.o.dur_val } else { '' }
}

@[inline]
pub fn (l &ProgramLiteral) int_val() i64 {
	if l.sk == lit_text_over {
		return l.r.o.int_val
	}
	if l.n != 0 || l.m & lit_mark_flt != 0 {
		return 0
	}
	return i64(u64(l.w))
}

@[inline]
pub fn (l &ProgramLiteral) flt_val() f64 {
	if l.sk == lit_text_over {
		return l.r.o.flt_val
	}
	return if l.m & lit_mark_flt != 0 { math.f64_from_bits(u64(l.w)) } else { 0.0 }
}

@[inline]
pub fn (l &ProgramLiteral) items() []ProgramNode {
	return node_list(l.w, l.n)
}

@[inline]
pub fn (l &ProgramLiteral) attrs() []ProgramAttr {
	return if isnil(l.r) { no_attrs } else { l.r.attrs }
}

@[inline]
pub fn (l &ProgramLiteral) slots() []ProgramSlot {
	return if l.sk == lit_text_over { l.r.o.slots } else { no_slots }
}

@[inline]
pub fn (l &ProgramLiteral) x() &ProgramLiteralX {
	return if isnil(l.r) { &ProgramLiteralX(unsafe { nil }) } else { l.r.x }
}

// storage_key is the node's identity for a table kept beside the tree: the address of its
// list, or the node's own when the list is empty
pub fn (l &ProgramLiteral) storage_key() voidptr {
	if l.n == 0 {
		return unsafe { voidptr(l) }
	}
	return l.w
}

@[inline]
pub fn (l &ProgramLiteral) pos() Position {
	return l.at.pos()
}

pub fn (l &ProgramLiteral) fields() ProgramLiteralFields {
	return ProgramLiteralFields{
		kind:        l.kind
		bare_run:    l.bare_run()
		prose_body:  l.prose_body()
		one_tuple:   l.one_tuple()
		splice_slot: l.splice_slot()
		str_val:     l.str_val()
		src:         l.src()
		int_val:     l.int_val()
		flt_val:     l.flt_val()
		items:       l.items()
		name:        l.name()
		attrs:       l.attrs()
		pos:         l.pos()
		bool_val:    l.bool_val()
		dur_val:     l.dur_val()
		slots:       l.slots()
		x:           l.x()
	}
}

// ProgramLiteralX holds ProgramLiteral's rarely-set fields (cx-core-data#71);
// each keeps its documentation here.
pub struct ProgramLiteralX {
pub:
	keys    []string       // map_lit keys (parallel to items)
	// key_kinds — the CXDM KIND of each map_lit key, parallel to `keys`
	// (#777, RULED: 777-1a). Empty when the literal predates the carriage
	// or was built without kinds; an empty ENTRY means "the image is
	// self-identifying" (a bare `7` is an int key, `true` a bool key), so
	// only a key whose kind does NOT follow from its image carries a tag —
	// a STRING key with a name/number-shaped image (`'7'`, `'true'`) or an
	// ASCRIBED numeric (`1::bigint`). Key IDENTITY is the pair (kind,
	// image): `{'7':}` and `{7:}` are two keys, and #776's `{1:}` ≠
	// `{1::bigint:}` ≠ `{1.0:}` is delivered by the kind rather than by
	// smuggling the ascription into the key text.
	key_kinds []string
	// decl_kinds — RULED: MSS-4 (#917), parallel to `keys`: a non-empty
	// entry marks a DECLARATION-ONLY map entry `{k: ::T}` (declared kind T,
	// value ABSENT — never null). The parallel `items` slot holds an inert
	// empty string_lit placeholder that eval never reads. The kind draws
	// from [157] KindName (is_valid_kind_tag), optionally `[]`-suffixed.
	decl_kinds []string
	// def_params — the [153] §12.2.4 PARAMETER-LIST model, populated ONLY for
	// a `[?fn]` parameter-list sequence_lit (#1140 / FE-4a), parallel to
	// `items`. FE-4 ruled that §12.2.4's three shapes govern `[?fn]` and
	// `[?def]` alike, and `[?fn]` is parsed structurally rather than deferred
	// to a raw-source span, so the parsed model has to ride on the AST. Both
	// slots come from ONE read — `parse_fn_param_list` runs the SAME
	// `def_parse_param_list` the module loader runs and derives `items` from
	// its result — so there is one parameter grammar and one reader, not two:
	//   `items[i]`      the ProgramBinding view every existing consumer
	//                   already understands (name, `::T` in `type_test`, `*`
	//                   in `is_rest`);
	//   `def_params[i]` the full model, carrying the two facts a
	//                   ProgramBinding has no slot for — `is_named` (the
	//                   `=`-form) and the default-value SOURCE.
	// Empty for every other literal, and for a `[?fn $x BODY]` single-binding
	// sugar (no list to read).
	def_params []DefParam
	// name_expr dynamic element-name form. When set on a
	// cx_element ProgramLiteral, the element's name is computed at
	// evaluation time by evaluating this expression, coercing to a
	// string / atom name. `name` is empty when `name_expr` is set; the
	// two are mutually exclusive.
	name_expr ?ProgramNode
	// node — the parsed data node for a `node_lit` literal (DATA↔PROGRAM seam).
	// Populated ONLY for kind=.node_lit; carries the `cx.parse_data_node` result
	// for a `[#…#]` raw / `&…;` entity / `[!…]` declaration span. Eval returns it
	// verbatim. None for every other kind.
	node ?Node
	// data_type — a glued head TypeAnnotation `::T` / `::T[]` / `::[]` on a
	// cx_element (lexicon §7 [L50], §9 [L25d]). Empty when absent. `'T'` →
	// the body is ONE scalar of T; `'T[]'` → a typed array of T; `'[]'` →
	// an inferred-type array. An annotation OVERRIDES §9 auto-typing.
	data_type string
	// path (RULED PS-1, 2026-08-20, #886) — the optional [135a]
	// compact-step postfix on the literal's VALUE in program position:
	// element literals and operator forms (`[user [b 1]]/b`, `[+ 1 2]/x`),
	// array literals (`[1, 2]/x`), sequence literals (`(1, 2)/x`), map
	// literals (`{a: 1}.a`). Byte-adjacency-gated to the closing
	// bracket, exactly as ProgramCall.path (CRS-1); the parser attaches
	// it only at program-position value sites (never in pattern mode,
	// never inside data documents). Empty for step-less forms.
	path    []ProgramPathStep
}

// The rarely-set fields, read as if inline: the zero value when `x` is nil.
// The zero value of an array field is one shared empty array (cx-private#1836):
// a `[]T{}` literal here allocated on every read, and the walker reads a
// literal's path on every evaluation of every literal, operator form and
// element — 8.8 % of a walker def-call loop's samples were that allocation. A
// caller that appends to the answer gets a fresh array (cap 0 grows by copy),
// so the shared one is never written.
const no_strings = []string{}
const no_def_params = []DefParam{}
const no_path_steps = []ProgramPathStep{}

pub fn (l &ProgramLiteral) keys() []string {
	return if isnil(l.x()) { no_strings } else { l.x().keys }
}

pub fn (l &ProgramLiteral) key_kinds() []string {
	return if isnil(l.x()) { no_strings } else { l.x().key_kinds }
}

pub fn (l &ProgramLiteral) decl_kinds() []string {
	return if isnil(l.x()) { no_strings } else { l.x().decl_kinds }
}

pub fn (l &ProgramLiteral) def_params() []DefParam {
	return if isnil(l.x()) { no_def_params } else { l.x().def_params }
}

pub fn (l &ProgramLiteral) name_expr() ?ProgramNode {
	if isnil(l.x()) {
		return none
	}
	return l.x().name_expr
}

pub fn (l &ProgramLiteral) node() ?Node {
	if isnil(l.x()) {
		return none
	}
	return l.x().node
}

pub fn (l &ProgramLiteral) data_type() string {
	return if isnil(l.x()) { '' } else { l.x().data_type }
}

pub fn (l &ProgramLiteral) path() []ProgramPathStep {
	return if isnil(l.x()) { no_path_steps } else { l.x().path }
}

// program_literal_x answers the side record for the given rare fields, nil
// when every one is empty (the literal then carries no record).
pub fn program_literal_x(x ProgramLiteralX) &ProgramLiteralX {
	if x.keys.len == 0 && x.key_kinds.len == 0 && x.decl_kinds.len == 0 && x.def_params.len == 0
		&& x.name_expr == none && x.node == none && x.data_type == ''
		&& x.path.len == 0 {
		return unsafe { nil }
	}
	return &ProgramLiteralX{
		...x
	}
}

// with_x answers the literal with its side record replaced (the
// literal-with-a-changed-field of the inline fields).
pub fn (l ProgramLiteral) with_x(x ProgramLiteralX) ProgramLiteral {
	return program_literal(ProgramLiteralFields{
		...l.fields()
		x: program_literal_x(x)
	})
}

// xv answers a copy of the side record's values (all empty when nil), to
// change one field and rebuild with with_x.
pub fn (l &ProgramLiteral) xv() ProgramLiteralX {
	return if isnil(l.x()) { ProgramLiteralX{} } else { *l.x() }
}

// == compares the side records by value, as the inline fields compared.
pub fn (a ProgramLiteral) == (b ProgramLiteral) bool {
	return a.kind == b.kind && a.str_val() == b.str_val() && a.src() == b.src() && a.bare_run() == b.bare_run()
		&& a.prose_body() == b.prose_body() && a.one_tuple() == b.one_tuple()
		&& a.splice_slot() == b.splice_slot() && a.int_val() == b.int_val() && a.flt_val() == b.flt_val()
		&& a.bool_val() == b.bool_val() && a.dur_val() == b.dur_val() && a.items() == b.items() && a.name() == b.name()
		&& a.attrs() == b.attrs() && a.slots() == b.slots() && a.pos() == b.pos() && a.xv() == b.xv()
}

// ── slice / multi-axis postfix on a $binding ─────────────────────
//
// `ProgramSliceAccess` represents a slice / multi-axis index expression
// on a `$binding`, BindingPostfix production:
//
//     $xs[2:5]            — single-axis closed range
//     $xs[:5]             — open start, closed stop=5
//     $xs[-3:]            — closed start=-3, open stop (negative index)
//     $xs[::2]            — strided (every other element)
//     $xs[::-1]           — reversed walk (step=-1)
//     $xs[*]              — full axis (rare on 1-D, common on multi-axis)
//     $matrix[1:3, 2:4]   — multi-axis (N axes, N = source rank)
//
// Disambiguation from the existing CXPath predicate `[Expr]`:
// the choice is positional — the token preceding the `[` decides. After
// `$NCName` (a binding), the parser performs a slice-shape lookahead
// (leading `:`, top-level `:` between exprs, leading `*`, or top-level
// `,`) and routes to this node when any of those tokens are seen;
// otherwise the bracket parses as a single-expression predicate per
// locks the rule. The W5b implementation
// constructs the AST only — `eval_slice_access` is deferred to W5c.
pub struct ProgramSliceAccess {
pub:
	// binding — the underlying `$NCName` reference the slice applies
	// to. Path steps on the binding (`$obj/x[2:5]`) are admitted by
	// re-using the existing ProgramBinding shape; the slice always sits
	// at the postfix of the binding-with-path.
	binding ProgramBinding @[required]
	// axes — one or more SliceAxis values. Single-axis form is the
	// common case; multi-axis (comma-separated) is parsed for forward
	// compatibility with W6's `$matrix[1:3, 2:4]` surface but is not
	// evaluable yet.
	axes []SliceAxis @[required]
	pos  Position
}

// SliceAxisKind selects the shape of one axis index.
pub enum SliceAxisKind {
	single   // single expression — `[N]` form ; semantics deferred to W5c
	range    // start:stop[:step] — any/all components may be absent
	full     // `*` — full axis (no slicing on this dimension)
}

// SliceAxis is one comma-separated axis inside a `ProgramSliceAccess`.
//
// For `.range` axes, any of `start` / `stop` / `step` may be absent
// (`none`), e.g.:
//   - `[2:5]`     → start=2,  stop=5,    step=none
//   - `[:5]`      → start=none, stop=5,  step=none
//   - `[-3:]`     → start=-3, stop=none, step=none
//   - `[::2]`     → all bounds open, step=2
//   - `[::-1]`    → all bounds open, step=-1 (reverse walk)
//
// Per the stop value is INCLUSIVE; W5b parses only.
// Step semantics (D21: parse-time error on step-of-zero) is handled by
// W5c at evaluation time — the W5b parser preserves the literal AST.
pub struct SliceAxis {
pub:
	kind  SliceAxisKind @[required]
	// For `.single`: `start` carries the single index expression;
	// `stop` and `step` are `none`.
	// For `.range`: any of `start` / `stop` / `step` may be `none`.
	// For `.full` (`*`): all three are `none`.
	start ?ProgramNode
	stop  ?ProgramNode
	step  ?ProgramNode
	pos   Position
}

// ── Slice as a first-class value ─────────────────────────────
//
// `ProgramSliceLiteral` represents a bracketed slice expression in
// expression position (NOT after a $binding postfix), e.g.:
//
//     [?def $w [2:$_last-1]]
//     [?let $s = [::2] :in $xs[$s]]
//
// Per the slice evaluates to a first-class `Slice` value
// that can be bound and re-applied to multiple receivers. Per D11 the
// `$_last` sigil resolves at APPLICATION time (against the receiver's
// length), not at construction — so the unevaluated SliceAxis AST is
// what we hand around, parked in `ProgramState.slice_literals` and
// reachable through a `__cx_slice__` element wrapper.
//
// Grammar (parser disambiguation in parse_bracket):
//
//   SliceLiteral ::= '[' SliceAxes ']'    (single-axis only; multi-axis
//                                           slice literals defer to a
//                                           future slot — they would
//                                           collide with array literals
//                                           and need a stronger guard).
//
// Disambiguation from `[name body…]` element literal: the slice-literal
// surface admits exactly the shapes that the binding-postfix disambig-
// uator already recognises (leading `:` / `::`, leading `*` alone, or a
// top-level `:` between expressions). The element-head guard (ident or
// arithmetic head) takes precedence — so `[+ 1 2]` stays an element.
pub struct ProgramSliceLiteral {
pub:
	axes []SliceAxis @[required]
	// path (RULED PS-1, 2026-08-20, #886) — the optional [135a]
	// compact-step postfix on the slice VALUE (`[2:5]/x` — kind-driven,
	// like any stepped value); a bracketed value form takes steps like
	// every other. Empty for step-less forms.
	path []ProgramPathStep
	pos  Position
}
