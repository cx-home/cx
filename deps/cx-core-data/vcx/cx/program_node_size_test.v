module cx

import math

// A module's def body stays in memory for the process once it is decoded
// (https://github.com/cx-home/cx-platform-connector/issues/61 slice S4b): the connector's 179 kept defs
// were 14.0 KB a def, 229 bytes a node, most of it fields the node does not set and a 16-byte block
// for each empty list. Two rows: the bytes a kept body's decode allocates for each node, and every
// field of every node read back as it was built.

const node_size_body = "[?let [= \$rows [\$cx:children \$batch]] [= \$n [\$count \$rows]]
  [?if [\$gt \$n \$limit]
    [err code='connector:batch-too-large' message=[\$str:concat 'the batch holds ' \$n ' rows, the limit is ' \$limit] at=\$at]
    [?if [\$eq \$kind 'insert']
      [?for [in \$r \$rows] [yield [row id=\$r@id [name \$r/name] [total [\$num:round \$r/total 2]] true]]]
      [?if [\$eq \$kind 'delete']
        [\$sql-exec-page \$db \$table \$rows mode='delete' retry=3]
        [?do [\$log:warn 'unknown kind' \$kind] {kind: \$kind, count: \$n, rate: 1.5, done: false}]]]]]"

fn node_size_count(n ProgramNode) int {
	mut c := 1
	match n {
		ProgramBinding {}
		ProgramCall {
			for a in n.args() {
				c += node_size_count(a)
			}
		}
		ProgramDirective {
			for s in n.slots() {
				c += node_size_count(s.value)
			}
		}
		ProgramLiteral {
			for i in n.items() {
				c += node_size_count(i)
			}
			for a in n.attrs() {
				c += node_size_count(a.value)
			}
		}
		ProgramForComp {
			for k in n.clauses {
				if s := k.source {
					c += node_size_count(s)
				}
				if e := k.expr {
					c += node_size_count(e)
				}
			}
			c += node_size_count(n.yield)
		}
		else {}
	}
	return c
}

// the decode of a kept body: at most 100 bytes a node, everything it allocates counted (a node, its
// reference, its lists and side records). 225 bytes a node before.
fn test_a_kept_body_decodes_small() {
	p := parse_program(node_size_body)!
	def := DefNode{
		name: 'size'
	}
	img := emit_def_kept_bin(def, p)
	n := node_size_count(p.body)
	assert n > 40
	def_kept_from_bin(img)!
	a0 := gc_thread_allocated()
	def_kept_head_from_bin(img)!
	a1 := gc_thread_allocated()
	k := def_kept_from_bin(img)!
	a2 := gc_thread_allocated()
	bytes := i64(a2 - a1) - i64(a1 - a0)
	assert k.prog == p
	assert bytes / n <= 100, '${bytes} bytes for ${n} nodes: ${bytes / n} a node'
}

// every field answers what the node was built with, whichever of them are set together
fn test_a_node_reads_back_its_fields() {
	at := Position{
		offset: 70_000_000
		line:   3
		col:    9
	}
	far := Position{
		offset:  12
		line:    4
		col:     5_000
		foreign: true
		file:    3
	}
	near := Position{
		offset:  12
		line:    4
		col:     4_095
		foreign: true
		file:    15
	}
	for p in [at, far, near, Position{}, Position{
		offset: -1
		line:   -2
		col:    -3
		file:   99
	}] {
		assert node_pos(p).pos() == p
		// the form a 32-bit target takes for every position (no bit of the word is a mark
		// there: https://github.com/cx-home/cx-platform-connector/issues/61 S4b's fault in the wasm bundle)
		assert node_pos_kept(p).pos() == p
		assert node_pos_kept(p) == node_pos(p)
	}
	assert isnil(node_pos_kept(Position{}).w)
	item := ProgramNode(program_binding(ProgramBindingFields{ name: 'i' }))
	slot := ProgramSlot{
		kind:  .labeled
		label: 'l'
		value: item
	}
	step := ProgramPathStep{
		kind: .child
		name: 's'
	}
	x := program_literal_x(ProgramLiteralX{ data_type: 'int' })
	// each bit sets one field: every combination
	for c in 0 .. 1 << 11 {
		f := ProgramLiteralFields{
			kind:     .int_lit
			bare_run: c & 1 != 0
			str_val:  if c & 2 != 0 { 'text' } else { '' }
			src:      if c & 4 != 0 { if c & 1 != 0 { 'text' } else { '0x1' } } else { '' }
			name:     if c & 8 != 0 { 'row' } else { '' }
			dur_val:  if c & 16 != 0 { '1s' } else { '' }
			int_val:  if c & 32 != 0 { i64(-7) } else { 0 }
			flt_val:  if c & 64 != 0 { -0.0 } else { 0.0 }
			items:    if c & 128 != 0 { [item, item] } else { []ProgramNode{} }
			attrs:    if c & 256 != 0 { [ProgramAttr{ name: 'a', value: item }] } else { []ProgramAttr{} }
			slots:    if c & 512 != 0 { [slot] } else { []ProgramSlot{} }
			x:        if c & 1024 != 0 { x } else { &ProgramLiteralX(unsafe { nil }) }
			pos:      near
		}
		l := program_literal(f)
		g := l.fields()
		assert g.kind == f.kind && g.bare_run == f.bare_run && g.str_val == f.str_val, '${c}'
		assert g.src == f.src && g.name == f.name && g.dur_val == f.dur_val, '${c}'
		assert g.int_val == f.int_val && math.f64_bits(g.flt_val) == math.f64_bits(f.flt_val), '${c}'
		assert g.items == f.items && g.attrs == f.attrs && g.slots == f.slots, '${c}'
		assert voidptr(g.x) == voidptr(f.x) && g.pos == f.pos, '${c}'
		assert !g.prose_body && !g.one_tuple && !g.splice_slot && !g.bool_val
		assert l == program_literal(g)
	}
	for labels in [[]string{}, ['', ''], ['k', ''], ['']] {
		for path in [[]ProgramPathStep{}, [step]] {
			c := program_call(ProgramCallFields{
				name:         'f'
				args:         [item, item]
				arg_labels:   labels
				path:         path
				must_succeed: labels.len == 2
				pos:          far
			})
			assert c.args() == [item, item] && c.arg_labels() == labels && c.path() == path
			assert c.must_succeed() == (labels.len == 2) && !c.fallible() && !c.explicit_call()
			assert c.pos() == far
			assert c == program_call(c.fields())
			b := program_binding(ProgramBindingFields{
				name:      'b'
				path:      path
				type_test: if labels.len == 2 { 'int' } else { '' }
				is_rest:   labels.len == 1
				pos:       near
			})
			assert b.path() == path && b.is_rest() == (labels.len == 1) && b.pos() == near
			assert b.type_test() == if labels.len == 2 { 'int' } else { '' }
			d := program_directive(ProgramDirectiveFields{
				name:  'do'
				slots: [slot]
				path:  path
				pos:   at
			})
			assert d.slots() == [slot] && d.path() == path && d.pos() == at && isnil(d.pre())
		}
	}
	// a call of more arguments than the one blank list holds keeps its labels
	many := program_call(ProgramCallFields{
		name:       'f'
		args:       []ProgramNode{len: 70, init: item}
		arg_labels: []string{len: 70}
	})
	assert many.arg_labels().len == 70
	// an empty node has no list and its own key
	e1 := program_call(ProgramCallFields{ name: 'f' })
	e2 := program_call(ProgramCallFields{ name: 'f' })
	assert e1.args().len == 0 && e1.storage_key() != e2.storage_key()
}
