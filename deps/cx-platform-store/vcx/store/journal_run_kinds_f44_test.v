module store

// cx-platform-store#151 P10 lane, flow-044 (store judge design-store151i,
// RULING 13:37 ET 12-09): with the run lane on, a mem:// read of an entry
// answered the APPENDED event node (the frame's kept `node`, P4's hydrate),
// not the parse of its canonical bytes. An event a program builds holds a
// string scalar where its canonical text reads back as text — `[line "l2"]`
// built by code, `[line l2]` parsed — so a laned read handed a command a
// string where the classic read hands it text, and cx-platform-flow's
// flow-044 command (`[$str-starts-with $line "l"]`, an operand-kind fault on
// text) stopped refusing: its run reached the flow record as :done.
//
// A laned read answers what a classic read answers, kind for kind: lane on
// and lane off, on mem:// and file://, the read-back event's children are the
// same kinds (here: the [line] element's one child is a text node).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn kf_event(with_map bool) cx.Node {
	// as a program builds it: [args [line "l2"] [qty 7] [tag t=x]] — a string
	// scalar child, an int child, an element child
	return cx.mk_element(cx.Element{
		name:  'args'
		items: [
			cx.mk_element(cx.Element{
				name:  'line'
				items: [cx.mk_string('l2')]
			}),
			cx.mk_element(cx.Element{
				name:  'qty'
				items: [cx.mk_int(7)]
			}),
			cx.mk_element(cx.Element{
				name:  'tag'
				attrs: [cx.Attribute{
					name:  't'
					value: cx.sv_of('x')
				}]
			}),
		]
	})
}

// kf_event_of — with_map adds flow-090's shape: a map whose keys are not in
// sorted order, which the classic read answers in the appended order (a parse
// of the strict-canonical payload sorts it: {amount, order}). The mem:// arm
// carries it; a laned file:// read answers that parse — store main does so
// before this change too (filed on cx-platform-store#151 with this test)
fn kf_event_of(with_map bool) cx.Node {
	mut e := kf_event(with_map).element()
	if with_map {
		e.items << cx.mk_element(cx.Element{
			name:  'proposal'
			items: [
				cx.mk_map([cx.mk_entry('order', cx.mk_string('o-1')),
					cx.mk_entry('amount', cx.mk_int(12000))]),
			]
		})
	}
	return cx.mk_element(*e)
}

fn kf_find(n cx.Node, name string) ?cx.Element {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if e.name == name {
		return *e
	}
	for it in e.items {
		if f := kf_find(it, name) {
			return f
		}
	}
	return none
}

// kf_kinds — the read-back [line] child's kind and the [qty] child's
fn kf_kinds(url string, lane bool, with_map bool) (string, string, string) {
	caps_set_all()
	was := g_jrn_run_lane
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = was
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	at := cx.mk_map([cx.mk_entry('stream', cx.mk_string('order:o-2')),
		cx.mk_entry('actor', cx.mk_string('did:key:z6Mk')),
		cx.mk_entry('authority', cx.mk_string('cap:sha2-256:c1'))])
	r := journal_stdlib_builtin('journal-append', [j, kf_event_of(with_map), at]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
	got := journal_stdlib_builtin('journal-read', [j, cx.mk_int(1), cx.mk_string('order:o-2')]) or {
		panic('read')
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	line := kf_find(got, 'line') or { panic('no [line] in ${render_canonical(got)}') }
	qty := kf_find(got, 'qty') or { panic('no [qty] in ${render_canonical(got)}') }
	assert line.items.len == 1 && qty.items.len == 1, render_canonical(got)
	return line.items[0].kind().str(), qty.items[0].kind().str(), render_canonical(got)
}

fn kf_case(url_of fn (string) string, with_map bool) {
	lk0, qk0, t0 := kf_kinds(url_of('off'), false, with_map)
	lk1, qk1, t1 := kf_kinds(url_of('on'), true, with_map)
	println('KINDS-F44 ${url_of('')}: classic [line] ${lk0} [qty] ${qk0}; laned [line] ${lk1} [qty] ${qk1}')
	assert t1 == t0, 'the laned read renders ${t1}; the classic read ${t0}'
	assert lk1 == lk0, 'a laned read answers [line]\'s child as ${lk1}; a classic read as ${lk0} (flow-044: a command handed a string where the classic read hands it text stops refusing)'
	assert qk1 == qk0, 'a laned read answers [qty]\'s child as ${qk1}; a classic read as ${qk0}'
}

fn test_a_laned_mem_read_answers_the_classic_kinds_f44() {
	kf_case(fn (t string) string {
		return 'mem://kinds-f44-${t}-${os.getpid()}'
	}, true)
}

fn test_a_laned_file_read_answers_the_classic_kinds_f44() {
	root := os.join_path(os.temp_dir(), 'cx-kinds-f44-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	kf_case(fn [root] (t string) string {
		return 'file://${root}/${t}'
	}, false)
}
