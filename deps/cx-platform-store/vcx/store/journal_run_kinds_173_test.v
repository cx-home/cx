module store

// https://github.com/cx-home/cx-platform-store/issues/173 — with the run lane
// on, a refusal raised inside a command's body reached the flow record as
// :done (cx-platform-flow flow-044). The lane's mem:// frame kept the APPENDED
// event node for P4's hydrate, so a laned read answered the node a program
// built (a string scalar) where a classic read answers the parse of the
// canonical bytes (a text node). A command whose refusal hangs on its
// operand's kind (`[$str-starts-with $line "l"]` refuses text) then ran clean
// and its step recorded :done.
//
// journal_run_kinds_f44_test.v holds flow-044's one shape. This file holds
// the rest of the bar: every shape a command's body can be handed (each
// scalar kind as an item, text that reads like another kind, typed and
// untyped attributes, the same nested in a command's body), through both
// append paths (journal-append, journal-append-all) and three reads
// (journal-read, journal-since, journal-slice), on mem:// and file://.
// A laned read answers what a classic read answers, node for node, kind for
// kind: lane on and lane off record the same.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn ks_sig(n cx.Node) string {
	match n.kind() {
		.element {
			e := n.element()
			mut s := e.name + '('
			for a in e.attrs {
				s += '${a.name}=${a.value.kind()}'
				if a.has_dtype {
					s += '/${a.dtype}'
				}
				if a.is_ref {
					s += '/ref'
				}
				s += ' '
			}
			s += ')['
			for it in e.items {
				s += ks_sig(it) + ' '
			}
			return s + ']'
		}
		.scalar_node {
			return 'S:${n.scalar_kind()}'
		}
		.text_node {
			return 'T'
		}
		else {
			return n.kind().str()
		}
	}
}

fn ks_el(name string, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		items: items
	})
}

fn ks_attr_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

// ks_body — wrap a command's operand the way a flow command body nests it
fn ks_body(op cx.Node) cx.Node {
	return ks_el('cmd', [ks_el('body', [ks_el('step', [op])])])
}

struct KsShape {
	name  string
	event cx.Node
}

fn ks_shapes() []KsShape {
	mut out := []KsShape{}
	ops := {
		'string':          ks_el('line', [cx.mk_string('l2')])
		'string-int-like': ks_el('line', [cx.mk_string('7')])
		'string-bool-lk':  ks_el('line', [cx.mk_string('true')])
		'string-sym-like': ks_el('line', [cx.mk_string(':k')])
		'string-two':      ks_el('line', [cx.mk_string('l2'), cx.mk_string('l3')])
		'string+int':      ks_el('line', [cx.mk_string('l2'), cx.mk_int(3)])
		'text':            ks_el('line', [cx.mk_text('l2')])
		'text-int-like':   ks_el('line', [cx.mk_text('7')])
		'text-neg-int':    ks_el('line', [cx.mk_text('-3')])
		'text-float-like': ks_el('line', [cx.mk_text('1.5')])
		'text-bool-like':  ks_el('line', [cx.mk_text('true')])
		'text-null-like':  ks_el('line', [cx.mk_text('null')])
		'text-sym-like':   ks_el('line', [cx.mk_text(':k')])
		'int':             ks_el('qty', [cx.mk_int(7)])
		'int-neg':         ks_el('qty', [cx.mk_int(-3)])
		'bool':            ks_el('ok', [cx.mk_bool(true)])
		'float':           ks_el('amt', [cx.mk_float(1.5)])
		'float-whole':     ks_el('amt', [cx.mk_float(2.0)])
		'null':            ks_el('nil', [cx.mk_null()])
		'empty':           ks_el('none', [])
		'attr-str':        ks_attr_el('tag', [cx.Attribute{
			name:  't'
			value: cx.sv_of('x')
		}], [])
		'attr-str-int':    ks_attr_el('tag', [cx.Attribute{
			name:  't'
			value: cx.sv_of('7')
		}], [])
		'attr-str-bool':   ks_attr_el('tag', [cx.Attribute{
			name:  't'
			value: cx.sv_of('true')
		}], [])
		'attr-int':        ks_attr_el('tag', [cx.Attribute{
			name:      'n'
			value:     cx.sv_int(7)
			has_dtype: true
			dtype:     .int_type
		}], [])
		'attr-int-undt':   ks_attr_el('tag', [cx.Attribute{
			name:  'n'
			value: cx.sv_int(7)
		}], [])
		'attr+string':     ks_attr_el('line', [cx.Attribute{
			name:  't'
			value: cx.sv_of('x')
		}], [cx.mk_string('l2')])
	}
	for k, op in ops {
		out << KsShape{k, ks_el('args', [op])}
		out << KsShape{'nested-${k}', ks_el('args', [ks_body(op)])}
	}
	return out
}

fn ks_at(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('actor', cx.mk_string('did:key:z6Mk')),
		cx.mk_entry('authority', cx.mk_string('cap:sha2-256:c1'))])
}

// ks_reads — every shape appended (one by one, then as one append-all) and
// read back three ways; the signatures and canonical texts of every answer
fn ks_reads(url string, lane bool) []string {
	caps_set_all()
	was := g_jrn_run_lane
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = was
	}
	shapes := ks_shapes()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	for s in shapes {
		r := journal_stdlib_builtin('journal-append', [j, s.event, ks_at('one:s')]) or {
			panic('append ${s.name}')
		}
		assert !is_err_value(r), '${s.name}: ${render_canonical(r)}'
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(shapes.map(it.event)),
		ks_at('all:s')]) or { panic('append-all') }
	assert !is_err_value(r), render_canonical(r)
	mut out := []string{}
	n := cx.mk_int(shapes.len)
	for stream in ['one:s', 'all:s'] {
		for i, s in shapes {
			got := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i + 1),
				cx.mk_string(stream)]) or { panic('read') }
			out << '${stream} read ${s.name}: ${ks_sig(got)} ${render_canonical(got)}'
		}
		since := journal_stdlib_builtin('journal-since', [j, cx.mk_int(0), cx.mk_string(stream)]) or {
			panic('since')
		}
		out << '${stream} since: ${ks_sig(since)}'
		slice := journal_stdlib_builtin('journal-slice', [j, cx.mk_int(1), n, cx.mk_string(stream)]) or {
			panic('slice')
		}
		out << '${stream} slice: ${ks_sig(slice)}'
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return out
}

fn ks_case(url_of fn (string) string) {
	off := ks_reads(url_of('off'), false)
	on := ks_reads(url_of('on'), true)
	assert on.len == off.len
	mut bad := []string{}
	for i, o in off {
		if on[i] != o {
			bad << 'LANE ON  ${on[i]}\nLANE OFF ${o}'
		}
	}
	println('KINDS-173 ${url_of('')}: ${off.len} reads, ${bad.len} differ')
	for b in bad {
		println(b)
	}
	assert bad.len == 0, 'a laned read answers other kinds than a classic read (flow-044: a command handed another kind stops refusing, its step records :done)'
}

fn test_every_shape_reads_the_same_kinds_lane_on_and_off_mem_173() {
	kf := fn (t string) string {
		return 'mem://kinds-173-${t}-${os.getpid()}'
	}
	ks_case(kf)
}

fn test_every_shape_reads_the_same_kinds_lane_on_and_off_file_173() {
	root := os.join_path(os.temp_dir(), 'cx-kinds-173-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	ks_case(fn [root] (t string) string {
		return 'file://${root}/${t}'
	})
}
