@[has_globals]
module code

import cx

// eval_position.v — the err value's POSITION (RULED: 1545-a, #1545; the
// diagnostics audit's D4).
//
// THE FINDING BEHIND IT. The READER lane (data parser, program lexer/parser)
// reports `L:C: message` through `CxError`, but the EVALUATOR lane builds err
// VALUES with `mk_err(code, message)` and nothing else — so 762 of 784
// registered refusal codes could not say WHERE. Every later diagnostics batch
// asserts a position, which is why this one runs first.
//
// THE SHAPE, per the owner's letter (a). The position is DATA on the value:
// `[err code=… message=… at='L:C']`, an ordinary attribute that participates in
// canonical bytes, hashing and `[?match]` like any other — `[case [err at=$w] …]`
// is expressible, and a program that asserts an err's shape without naming `at=`
// still matches, because attribute patterns are open unless closed.
//
// WHY A SIDE TABLE AND NOT A FIELD. `cx.Node` / `cx.Element` carry no line/col
// and must not: they are the three most numerous nodes in the system and #1240
// ruled out per-value scaffolding on them. The program reader already knows
// every node's start (`ProgramNode.pos`), so the position is read from the node
// the current evaluation frame is on, held here for the length of that frame.
//
// WHY THREAD-LOCAL. The slot is written and read inside one evaluation on one
// thread — the same reason `stdlib_operand_fault.v`'s fault slot is
// thread-local — so a concurrent evaluator can never observe another's.
//
// WHY SAVE/RESTORE AND NOT JUST SET. `eval_node` is the single funnel, so
// setting on entry is enough to make the INNERMOST form's position current.
// But a parent that raises AFTER a child returned would then carry the child's
// position, which is a wrong answer rather than a missing one. The slot is
// restored on exit, so the position is always the form being evaluated.
//
// THE CALL-SITE RULE falls out of the same mechanism: a stdlib verb is native
// and evaluates no further node, so when it builds an err the current position
// is still its CALL's — never a position inside the bundled stdlib, which a
// writer cannot open. Likewise a program from `cx -e` or stdin positions as
// `1:C` of that text, because that is what the reader recorded.

// EvalPosSlot is the position side slot: one thread-local struct, not three
// thread-local ints, so eval_node's enter/leave resolve the thread's slot
// once each (cx-core-code#64 — on macOS every thread-local access is a
// _tlv_get_addr call, six per evaluated node with three variables).
struct EvalPosSlot {
mut:
	line int
	col  int
	// file is the cx.source_file_id of the text the current position is in:
	// 0 for the program's own text, else a `[?lib]` module FILE the writer
	// can open (cx-private#1812 section 4). It travels with line and col,
	// packed into the second value enter/snapshot return (col | file <<
	// pos_file_shift) so eval_node's frame keeps two ints.
	file int
	// fline / fcol are the position the innermost running def body was
	// entered at — its call's position, as eval_pos_snapshot packs it (col |
	// file << pos_file_shift). run_closure_body sets them
	// (eval_pos_frame_enter); a tail call made as an ordinary call reads them
	// (eval_pos_at_frame; https://github.com/cx-home/cx-private/issues/2181).
	fline int
	fcol  int
}

@[thread_local]
__global (
	cx_eval_pos EvalPosSlot
)

const pos_file_shift = 22

const pos_col_mask = (1 << pos_file_shift) - 1

// eval_pos_enter records the position of the node about to be evaluated and
// returns the previous one, which the caller restores. A node the reader gave
// no position (line 0) does not clear a good outer position: an absent position
// is not a better answer than the enclosing form's.
@[inline]
pub fn eval_pos_enter(node cx.ProgramNode) (int, int) {
	mut slot := unsafe { &cx_eval_pos }
	prev_line := slot.line
	prev_col := slot.col | (slot.file << pos_file_shift)
	p := cx.program_node_position(node)
	// A FOREIGN position is real in another text — a bundled `[?lib]` module's
	// def body — and 1545-a says an err a stdlib verb builds carries its CALL
	// SITE's position, never one inside the stdlib the writer cannot open. So
	// it is passed over exactly like an absent one: the caller's frame stays
	// current for as long as the verb runs.
	if p.line > 0 && !p.foreign {
		slot.line = p.line
		slot.col = p.col
		slot.file = p.file
	}
	return prev_line, prev_col
}

@[inline]
pub fn eval_pos_leave(prev_line int, prev_col int) {
	mut slot := unsafe { &cx_eval_pos }
	slot.line = prev_line
	slot.col = prev_col & pos_col_mask
	slot.file = prev_col >> pos_file_shift
}

// eval_pos_attr answers the `at='L:C'` attribute for the form being evaluated,
// or none when there is no position to state — an err built outside any
// evaluation (a library caller, a seeded sentinel) says nothing rather than
// inventing `1:1`, because a wrong position costs more than a missing one.
pub fn eval_pos_attr() ?cx.Attribute {
	if cx_eval_pos.line <= 0 {
		return none
	}
	return cx.Attribute{
		name:  'at'
		value: cx.sv_of('${cx_eval_pos.line}:${cx_eval_pos.col}')
	}
}

// eval_pos_reset clears the slot. Called at the head of a top-level evaluation
// so a previous program's last position can never leak into the next one's
// errs (the CLI evaluates once per process, but libcx and the test harness
// evaluate many times in one).
pub fn eval_pos_reset() {
	cx_eval_pos.line = 0
	cx_eval_pos.col = 0
	cx_eval_pos.file = 0
}

// eval_pos_frame_enter records the current position as the position the def
// body about to run was entered at and returns the previous frame's, which
// run_closure_body restores when the body's chain ends
// (https://github.com/cx-home/cx-private/issues/2181).
@[inline]
pub fn eval_pos_frame_enter() (int, int) {
	mut slot := unsafe { &cx_eval_pos }
	prev_line := slot.fline
	prev_col := slot.fcol
	slot.fline = slot.line
	slot.fcol = slot.col | (slot.file << pos_file_shift)
	return prev_line, prev_col
}

@[inline]
pub fn eval_pos_frame_leave(prev_line int, prev_col int) {
	mut slot := unsafe { &cx_eval_pos }
	slot.fline = prev_line
	slot.fcol = prev_col
}

// eval_pos_at_frame makes the running def body's entry position current and
// returns the previous position for eval_pos_leave: the position a trampolined
// tail call is made at, the caller's frame left. With no frame position (no
// def body runs, or it was entered with none) the current one stays.
@[inline]
pub fn eval_pos_at_frame() (int, int) {
	mut slot := unsafe { &cx_eval_pos }
	prev_line := slot.line
	prev_col := slot.col | (slot.file << pos_file_shift)
	if slot.fline > 0 {
		slot.line = slot.fline
		slot.col = slot.fcol & pos_col_mask
		slot.file = slot.fcol >> pos_file_shift
	}
	return prev_line, prev_col
}

// eval_pos_snapshot reads the slot without changing it — the half of
// enter/leave a TOP-LEVEL entry needs, which resets rather than sets.
@[inline]
pub fn eval_pos_snapshot() (int, int) {
	return cx_eval_pos.line, cx_eval_pos.col | (cx_eval_pos.file << pos_file_shift)
}

// eval_pos_module_attr answers `module='<resolver>'` when the form being
// evaluated sits in a `[?lib]` module FILE rather than the program — so a
// refusal raised in a module's def body names the module, and `at='L:C'`
// beside it is that FILE's line and column (cx-private#1812 section 4) — or
// none for the program's own text.
pub fn eval_pos_module_attr() ?cx.Attribute {
	if cx_eval_pos.line <= 0 || cx_eval_pos.file == 0 {
		return none
	}
	name := cx.source_file_name(cx_eval_pos.file)
	if name == '' {
		return none
	}
	return cx.Attribute{
		name:  'module'
		value: cx.sv_of(name)
	}
}

// with_eval_pos appends the `at='L:C'` attribute for the form being evaluated
// to an err's leading `code=` / `message=` attributes — the one placement
// mk_err_attrs uses — for the err constructors that build their element
// directly (RULED: 1545-a: an err the evaluator constructs carries `at=`,
// whichever constructor builds it).
fn with_eval_pos(attrs []cx.Attribute) []cx.Attribute {
	if at := eval_pos_attr() {
		mut out := attrs.clone()
		out << at
		if m := eval_pos_module_attr() {
			out << m
		}
		return out
	}
	return attrs
}

// dir_refusal builds a DIRECTIVE's thrown refusal carrying the line and column
// of the directive being evaluated (cx-private#1812 gap-177, GAPS-1): a
// builtin's err value says `at='L:C'` (1545-a), and a directive's refusal —
// `[?chunks 0 …]`, `[?cycle]` without its bound, a single-arm `[?match]`
// without `[yield]` — said nothing, from a file or `-e`. A directive evaluator
// raises after its children returned, so the slot eval_node restored is the
// directive's own `[?…` position. The suffix is the reader lane's sentence
// shape (` at line L:C`, as a parse refusal ends), so a writer reads one form
// whichever lane refused. A message that already names a position (an inner
// parse refusal folded into it) keeps the one it has; with no position (a
// library caller) the message is unchanged rather than inventing one.
fn dir_refusal(err_code string, message string) EvalError {
	return EvalError{
		code:    err_code
		message: with_dir_pos(message, cx_eval_pos.line, cx_eval_pos.col)
	}
}

// unbound_variable_refusal is CXER0001 for a `$name` nothing binds, naming
// the reference's own line and column (the enclosing form's when the
// reference carries none, or a foreign one: a bundled module's text) —
// cx-private#1812 gap 6's class: an unbound-variable refusal named no
// position at all, from a file or from -e.
fn unbound_variable_refusal(name string, pos cx.Position) EvalError {
	msg := 'unbound variable \$${name}'
	if pos.line > 0 && !pos.foreign {
		// the err's at= is the refusing form's evaluation position, as main's
		// (program-err-032: a refusal recovered by [?fallback] names $nope,
		// never the [?fallback]); the message carries the binding's own place
		return EvalError{
			code:    'cx-err:CXER0001'
			message: with_dir_pos(msg, pos.line, pos.col)
			at:      eval_pos_text()
		}
	}
	return dir_refusal('cx-err:CXER0001', msg)
}

// with_dir_pos appends ` at line L:C` to `message` unless it already ends in a
// position or no position is known.
fn with_dir_pos(message string, line int, col int) string {
	if line <= 0 || message.contains(' at line ') {
		return message
	}
	if line == cx_eval_pos.line && cx_eval_pos.file != 0 {
		name := cx.source_file_name(cx_eval_pos.file)
		if name != '' {
			return '${message} at line ${line}:${col} in module `${name}`'
		}
	}
	return '${message} at line ${line}:${col}'
}

// shape_fault_refusal maps a Ring-0 directive shape fault (directive_shape.v)
// to the evaluator's EvalError: same code and sentence, plus the fault's own
// position (the offending clause's, else the directive's), else the slot's.
fn shape_fault_refusal(f cx.DirectiveShapeFault) EvalError {
	if f.line > 0 {
		return EvalError{
			code:    f.code
			message: with_dir_pos(f.message, f.line, f.col)
		}
	}
	return dir_refusal(f.code, f.message)
}

// eval_pos_text is the slot as `L:C`, '' when unset — what a raise site
// stores on its EvalError (cx-core-code#11), with the module file appended
// after a `|` when the form is in a [?lib] module file (eval_pos_module_attr).
pub fn eval_pos_text() string {
	if cx_eval_pos.line <= 0 {
		return ''
	}
	at := '${cx_eval_pos.line}:${cx_eval_pos.col}'
	if m := eval_pos_module_attr() {
		return at + '|' + m.value.string_value()
	}
	return at
}
