module code

import cx

// compiled_frame_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: peak 1.16 of Go's,
// bar 1.05). The compiled tree's compiler recurses a level of a program's nesting through one function,
// CCtx.node_inner, and that function's frame was 24,576 bytes: it made each shape's node as a `&CN{…}` literal — 42
// of them — and the C compiler kept a CN (424 bytes) of stack for every literal, no two in one slot. fasta's module
// compiled 140 KB deep on the main thread: six of the nine 16 KB pages of stack its built program touched (the
// first touch of each page below the start's depth: CCtx.node_inner's own prologue or the callee it had just
// entered; box-2 arm64, cx-core-code 3bea9cbd), 96 KB of a 4,880 KB peak against Go's 4,300-4,460 — and the cli's
// runs and every [par] worker that compiles pay the same.
//
// Now node_inner makes a node with cn_new() and assigns its fields.
//
// The row compiles conditionals nested in each other's then-branch at two depths on a stack painted below the
// caller and reads how deep the paint was written: a nested conditional costs at most cft_bound bytes of stack in
// a build like the tests' own. The nested conditionals answer as written.

// depth conditionals, each the then-branch of the one around it, a sum at the bottom: x + depth for a positive x
fn cft_nested(depth int) string {
	return '[?if [> \$x 0] [then [+ 1 '.repeat(depth) + '\$x' + ']] [else 0]]'.repeat(depth)
}

const cft_span = 3 * 1024 * 1024

// a nested conditional is two levels of the compiler's recursion (the conditional and its then-branch's sum). This
// file is compiled as the tests are — not optimised, every temporary its own slot — where a level cost 98,976
// bytes with the literals (two frames of ~50 KB) and costs 57,760 without them (box-2 arm64, 11-28); the bound lies
// between. (Optimised, node_inner's frame was 24,576 bytes, 17,808 of them the 42 literals.)
const cft_bound = 80_000

// cft_paint writes the pattern over cft_span bytes of dead stack from 1,024 bytes below its own frame down (the
// frame's address is the C compiler's: V moves a local whose address is taken to the heap)
fn C.__builtin_frame_address(level int) voidptr

@[noinline]
fn cft_paint() usize {
	base := usize(C.__builtin_frame_address(0)) - 1024
	unsafe {
		C.memset(voidptr(base - usize(cft_span)), 0xA5, cft_span)
	}
	return base
}

// cft_deepest answers how far below `base` the paint was written over — the lowest byte that no longer holds it —
// and writes zeros where the paint was (what runs next reads a fresh stack's zeros there, as it did before)
@[noinline]
fn cft_deepest(base usize) int {
	lo := base - usize(cft_span)
	mut used := 0
	unsafe {
		mut p := &u8(voidptr(lo))
		for i in 0 .. cft_span {
			if p[i] != 0xA5 {
				used = cft_span - i
				break
			}
		}
		C.memset(voidptr(lo), 0, cft_span - used)
	}
	return used
}

@[noinline]
fn cft_compile(src string) bool {
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	cd := compile_def(['x'], []ParamSpec{}, p.body, unsafe { nil })
	return !isnil(cd)
}

// cft_stack_of answers the stack the compile of `depth` nested conditionals wrote, in bytes below this frame. The program
// is parsed once before the paint as well (the parser's own depth is not the compiler's: parsed first, its frames
// lie in the same bytes and are painted over)
@[noinline]
fn cft_stack_of(depth int) int {
	src := cft_nested(depth)
	base := cft_paint()
	ok := cft_compile(src)
	used := cft_deepest(base)
	assert ok, 'the compiled tree refused ${depth} nested conditionals'
	return used
}

@[noinline]
fn cft_probe(n int) int {
	mut pad := [1024]u8{}
	pad[0] = u8(n)
	if n == 0 {
		return 0
	}
	return cft_probe(n - 1) + int(pad[0])
}

fn test_a_level_of_nesting_costs_the_compiler_less_than_a_node_a_literal_did() {
	// the paint reads a known recursion: 100 levels of a 1 KB local
	b0 := cft_paint()
	r0 := cft_probe(100)
	u0 := cft_deepest(b0)
	assert r0 == 5050 && u0 > 100 * 1024 && u0 < 400 * 1024, 'the paint read ${u0} bytes for 100 levels of a 1 KB local'
	// the parser alone, for the difference: the same sources parsed and not compiled
	mut parse_used := []int{}
	for depth in [4, 12] {
		src := cft_nested(depth)
		base := cft_paint()
		_ := cx.parse_program(src) or { panic('parse failed: ${err}') }
		parse_used << cft_deepest(base)
	}
	shallow := cft_stack_of(4)
	deep := cft_stack_of(12)
	assert deep > shallow && deep < cft_span - 16384, 'the paint read ${shallow} bytes at 4 levels and ${deep} at 12 (the span is ${cft_span})'
	per_level := (deep - shallow) / 8
	parse_level := (parse_used[1] - parse_used[0]) / 8
	println('compiled_frame_test: ${per_level} bytes of stack a nested conditional (${shallow} at 4 levels, ${deep} at 12); the parser alone ${parse_level} a level')
	assert per_level <= cft_bound, 'compiling nested conditionals wrote ${per_level} bytes of stack a level of nesting (${shallow} bytes deep at 4 levels, ${deep} at 12; the parser alone ${parse_level} a level; the bound ${cft_bound}): CCtx.node_inner keeps a CN of its frame for every node literal it holds, and a module\'s compile reaches 140 KB deep on the main thread of an optimised build — pages of stack a built program touches once and keeps (https://github.com/cx-home/cx-private/issues/2052)'
}

fn test_the_nested_conditionals_answer_as_written() {
	caps_set_all()
	effects_trace_disable()
	for depth in [1, 10, 40] {
		prog := '[?def f (\$x) ${cft_nested(depth)}]\n[\$sum [?for [in \$k [\$range 1 60]] [yield [\$f \$k]]]]'
		got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		// 60 calls of x + depth over x = 1..60
		assert got.trim_space() == '${1830 + 60 * depth}', 'depth ${depth}: ${got}'
		neg := eval_code('', '[?def f (\$x) ${cft_nested(depth)}]\n[\$f -3]', 'cx') or { 'ERR ${err.msg()}' }
		assert neg.trim_space() == '0', 'depth ${depth}, a negative x: ${neg}'
	}
}
