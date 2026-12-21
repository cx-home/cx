module cx

import os

// columns_corpus_test.v: every existing table, CSV and JSON fixture answers identically through
// records read from columns and through maps (cx-core-data#76's first bar; design §8 slice 1).
//
// The corpus is this repository's conformance suites and fixtures: each suite file itself, and
// each case's input section read by its own reader (in-cx, in-json, in-csv, in-tsv, in-psv, and
// in-yaml / in-toml, whose documents are maps too), plus the third-party JSON and CSV suites of
// the cx-private checkout this repository is pinned into, when it is there
// (third_party/suites/jsontestsuite, csv-spectrum). In every document, every list whose items
// are all maps (an array, a sequence, an element's items) and every :table becomes a shaped record
// list; each record read back from the columns, and the list value itself, must be the same value
// as the map (and the list of maps) it came from: kind, contains bits, display, compact CX and
// canonical text.

struct CorpusTally {
mut:
	docs    int
	lists   int
	tables  int
	records int
	refused int
	columns map[string]int // column kind -> columns built
}

fn corpus_text(n Node) string {
	c := cx_node_canonical(n) or { 'refused: ${err.msg()}' }
	return '${n.nkind}|${n.flags & node_flag_propagated}|${n.str()}|${cx_emit_node_str(n, true)}|${c}'
}

fn corpus_same(a Node, b Node, what string) {
	ta := corpus_text(a)
	tb := corpus_text(b)
	assert ta == tb, '${what}: columns ${ta}\n  maps ${tb}'
}

fn corpus_check_records(items []Node, what string, mut t CorpusTally) {
	l := shaped_record_list_of(items) or {
		t.refused++
		return
	}
	assert l.len() == items.len, what
	for i, it in items {
		corpus_same(l.record(i), it, '${what} record ${i}')
	}
	for ch in l.chunks {
		for j in 0 .. ch.col_count() {
			t.columns['${ch.col(j).kind()}']++
		}
	}
	for name in ['__cx_arr__', '__cx_seq__'] {
		v := mk_shaped_record_list(name, l)
		plain := mk_element(Element{
			name:  name
			items: items
		})
		corpus_same(v, plain, '${what} as ${name}')
	}
	t.lists++
	t.records += items.len
}

fn all_maps(items []Node) bool {
	if items.len == 0 {
		return false
	}
	for it in items {
		if it.nkind != .map_node {
			return false
		}
	}
	return true
}

fn corpus_walk(n Node, what string, mut t CorpusTally) {
	match n.nkind {
		.element {
			el := n.element()
			if !isnil(el.table) {
				mut recs := []Node{cap: el.table.rows.len}
				for row in el.table.rows {
					mut es := []MapEntry{cap: el.table.cols.len}
					for ci, col in el.table.cols {
						if ci < row.len {
							es << mk_entry(col.name, table_cell_wire_node(row[ci]))
						}
					}
					recs << mk_map(es)
				}
				if recs.len > 0 {
					t.tables++
					corpus_check_records(recs, '${what} table [${el.name}]', mut t)
				}
			}
			if all_maps(el.items) {
				corpus_check_records(el.items, '${what} [${el.name}]', mut t)
			}
			for it in el.items {
				corpus_walk(it, what, mut t)
			}
		}
		.array_node {
			items := n.array_node().items
			if all_maps(items) {
				corpus_check_records(items, '${what} array', mut t)
			}
			for it in items {
				corpus_walk(it, what, mut t)
			}
		}
		.sequence_node {
			items := n.sequence_node().items
			if all_maps(items) {
				corpus_check_records(items, '${what} sequence', mut t)
			}
			for it in items {
				corpus_walk(it, what, mut t)
			}
		}
		.map_node {
			for i in 0 .. n.map_len() {
				corpus_walk(n.map_value_at(i), what, mut t)
			}
		}
		else {}
	}
}

fn corpus_doc(elements []Node, what string, mut t CorpusTally) {
	if elements.len == 0 {
		return
	}
	t.docs++
	for e in elements {
		corpus_walk(e, what, mut t)
	}
}

// corpus_sections answers each `[<tag> [# … #]]` body of a suite file.
fn corpus_sections(text string, tag string) []string {
	mut out := []string{}
	open := '[${tag} [#'
	mut rest := text
	for {
		i := rest.index(open) or { break }
		after := rest[i + open.len..]
		j := after.index('#]]') or { break }
		out << after[..j]
		rest = after[j..]
	}
	return out
}

fn corpus_file(f string, mut t CorpusTally) {
	text := os.read_file(f) or { return }
	name := os.file_name(f)
	match os.file_ext(f) {
		'.json' {
			if v := json_parse_strict(text, JsonParseOpts{}) {
				t.docs++
				corpus_walk(v, name, mut t)
			}
			return
		}
		'.csv' {
			pdoc := parse_delimited(text, ParseOptions{}) or { return }
			corpus_doc(pdoc.elements, name, mut t)
			return
		}
		else {}
	}

	d0 := parse(text) or { Document{} }
	corpus_doc(d0.elements, name, mut t)
	for k, body in corpus_sections(text, 'in-cx') {
		d1 := parse(body) or { Document{} }
		corpus_doc(d1.elements, '${name} in-cx #${k}', mut t)
	}
	for k, body in corpus_sections(text, 'in-json') {
		if v := json_parse_strict(body.trim_space(), JsonParseOpts{}) {
			t.docs++
			corpus_walk(v, '${name} in-json #${k}', mut t)
		}
	}
	for tag, d in {
		'in-csv': `,`
		'in-tsv': `\t`
		'in-psv': `|`
	} {
		for k, body in corpus_sections(text, tag) {
			d2 := parse_delimited(body.trim_left('\n'), ParseOptions{ delimiter: d }) or {
				Document{}
			}
			corpus_doc(d2.elements, '${name} ${tag} #${k}', mut t)
		}
	}
	for k, body in corpus_sections(text, 'in-yaml') {
		d3 := parse_yaml(body) or { Document{} }
		corpus_doc(d3.elements, '${name} in-yaml #${k}', mut t)
	}
	for k, body in corpus_sections(text, 'in-toml') {
		d4 := parse_toml(body) or { Document{} }
		corpus_doc(d4.elements, '${name} in-toml #${k}', mut t)
	}
}

fn test_every_fixture_reads_the_same_through_columns_and_through_maps() {
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	mut files := []string{}
	for sub in ['conformance', 'fixtures'] {
		for ext in ['.cxd', '.cxs', '.cx', '.json', '.csv'] {
			files << os.walk_ext(os.join_path(root, sub), ext)
		}
	}
	files.sort()
	assert files.len > 40, 'no corpus under ${root}'
	mut t := CorpusTally{}
	for f in files {
		corpus_file(f, mut t)
	}
	println('columns corpus (this repository): ${files.len} files, ${t.docs} documents, ${t.lists} record lists (${t.tables} tables), ${t.records} records, ${t.refused} lists of maps that are not records; columns ${t.columns}')
	assert t.lists > 100, 'only ${t.lists} record lists in the corpus'
	assert t.tables > 20, 'only ${t.tables} tables in the corpus'
}

// The third-party suites of the cx-private checkout this repository is pinned into (deps/<repo>):
// read when they are there, and counted.
fn test_the_third_party_json_and_csv_suites_read_the_same() {
	suites := os.real_path(os.join_path(os.dir(@FILE), '..', '..', '..', '..', 'third_party',
		'suites'))
	if !os.is_dir(suites) {
		println('columns corpus (third-party suites): not in this checkout (${suites})')
		return
	}
	mut files := []string{}
	for f in os.walk_ext(os.join_path(suites, 'jsontestsuite', 'test_parsing'), '.json') {
		if os.file_name(f).starts_with('y_') {
			files << f
		}
	}
	files << os.walk_ext(os.join_path(suites, 'csv-spectrum'), '.csv')
	files << os.walk_ext(os.join_path(suites, 'csv-spectrum'), '.json')
	files.sort()
	mut t := CorpusTally{}
	for f in files {
		corpus_file(f, mut t)
	}
	println('columns corpus (third-party suites): ${files.len} files, ${t.docs} documents, ${t.lists} record lists (${t.tables} tables), ${t.records} records, ${t.refused} not records; columns ${t.columns}')
	assert files.len > 100
	assert t.lists > 10
}

// The cx-private checkout's own corpus, and its sibling cx-core-code's conformance (the cx-stdlib
// csv and json suites among them): read when this repository is pinned into it, and counted.
fn test_the_pinned_checkout_corpus_reads_the_same() {
	top := os.real_path(os.join_path(os.dir(@FILE), '..', '..', '..', '..'))
	if !os.is_dir(os.join_path(top, 'deps', 'cx-core-code', 'conformance')) {
		println('columns corpus (pinned checkout): not in one (${top})')
		return
	}
	mut files := []string{}
	for sub in ['conformance', 'corpus', 'examples', 'deps/cx-core-code/conformance',
		'deps/cx-core-code/examples'] {
		for ext in ['.cxd', '.cxs', '.cx', '.json', '.csv'] {
			files << os.walk_ext(os.join_path(top, sub), ext)
		}
	}
	files.sort()
	mut t := CorpusTally{}
	for f in files {
		corpus_file(f, mut t)
	}
	println('columns corpus (pinned checkout): ${files.len} files, ${t.docs} documents, ${t.lists} record lists (${t.tables} tables), ${t.records} records, ${t.refused} not records; columns ${t.columns}')
	assert files.len > 100
	assert t.lists > 20
}
