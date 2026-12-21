// transform.v — every format conversion and the document API through the
// native binding (lang/v/native), over the sample documents in
// examples/data/ (copies of cx's examples/, cx-private de90bc534).
//
//   make examples      (builds and runs this and demo.v; part of make check)
import os
import native
import cx

const examples = os.join_path(@VMODROOT, 'examples', 'data')

fn read(name string) string {
	return os.read_file(os.join_path(examples, name)) or { panic(err) }
}

fn section(title string) {
	println('\n' + '─'.repeat(60))
	println('  ${title}')
	println('─'.repeat(60))
}

fn main() {
	println('cx native binding ${native.version()}')

	// ── article.cx: comments, mixed content, raw text, entity refs ──────────

	section('article.cx  (source)')
	println(read('article.cx'))

	section('article.cx  →  CX  (canonical round-trip)')
	println(native.to_cx(read('article.cx')) or { panic(err) })

	section('article.cx  →  XML')
	println(native.to_xml(read('article.cx')) or { panic(err) })

	section("article.cx  →  JSON  (mixed content uses '_' for text runs)")
	println(native.to_json(read('article.cx')) or { panic(err) })

	section('article.cx  →  YAML')
	println(native.to_yaml(read('article.cx')) or { panic(err) })

	// ── env.cx: anchors, merges, comments ───────────────────────────────────

	section('env.cx  (source)')
	println(read('env.cx'))

	section('env.cx  →  CX  (canonical round-trip)')
	println(native.to_cx(read('env.cx')) or { panic(err) })

	section('env.cx  →  XML  (anchor/merge as cx:anchor / cx:merge attrs)')
	println(native.to_xml(read('env.cx')) or { panic(err) })

	section('env.cx  →  JSON')
	println(native.to_json(read('env.cx')) or { panic(err) })

	section('env.cx  →  YAML')
	println(native.to_yaml(read('env.cx')) or { panic(err) })

	section('env.cx  →  TOML')
	println(native.to_toml(read('env.cx')) or { panic(err) })

	// ── config.cx: typed scalars, arrays ────────────────────────────────────

	section('config.cx  →  JSON')
	println(native.to_json(read('config.cx')) or { panic(err) })

	section('config.cx  →  YAML')
	println(native.to_yaml(read('config.cx')) or { panic(err) })

	section('config.cx  →  TOML')
	println(native.to_toml(read('config.cx')) or { panic(err) })

	// ── books.cx: repeated elements become arrays ────────────────────────────

	// books.cx carries a comment with `--` in it, which XML 1.0 cannot hold,
	// so the XML emitter refuses the document by name rather than emit a
	// comment that would close early.
	section('books.cx  →  XML  (refused: a comment holding `--` has no XML image)')
	println(native.to_xml(read('books.cx')) or { 'refused: ${err.msg()}' })

	section("books.cx  →  JSON  (repeated elements auto-collect into arrays)")
	println(native.to_json(read('books.cx')) or { panic(err) })

	// ── cross-format round-trips ─────────────────────────────────────────────

	section('books.xml   →  CX')
	println(native.xml_to_cx(read('books.xml')) or { panic(err) })

	section('books.json  →  CX')
	println(native.json_to_cx(read('books.json')) or { panic(err) })

	section('config.yaml  →  CX')
	println(native.yaml_to_cx(read('config.yaml')) or { panic(err) })

	section('config.toml  →  CX')
	println(native.toml_to_cx(read('config.toml')) or { panic(err) })

	// ── vcore.cx: v3.3 features ─────────────────────────────────────────────

	section('vcore.cx  (source)')
	println(read('vcore.cx'))

	section('vcore.cx  →  CX  (short aliases expand; auto-array gains explicit :type[])')
	println(native.to_cx(read('vcore.cx')) or { panic(err) })

	section('vcore.cx  →  JSON  (auto-array, :[], triple-quoted, block content)')
	println(native.to_json(read('vcore.cx')) or { panic(err) })

	section('vcore.cx  →  XML  (cx:type annotations; cx:block for block content)')
	println(native.to_xml(read('vcore.cx')) or { panic(err) })

	// ── doc.cx: structured document ─────────────────────────────────────────────
	section('doc.cx  (source)')
	println(read('doc.cx'))

	section('doc.cx  →  XML')
	println(native.to_xml(read('doc.cx')) or { panic(err) })

	// ── Document API: parse, navigate, query ─────────────────────────────────────
	section('config.cx  →  Document  (parse, navigate, query)')
	doc := native.parse(read('config.cx')) or { panic(err) }

	// config.cx keeps each host and name as an attribute and each port as a
	// typed child ([port::u16 8080]).
	server := doc.at('server') or { panic('no server') }
	println('server host: ${server.attr('host')}')
	server_port := server.find_first('port') or { panic('no port') }
	port_value := server_port.scalar() or { panic('port is not a scalar') }
	println('server port: ${port_value.str()}')

	all_ports := doc.find_all('port')
	println('port elements: ${all_ports.map(it.scalar() or { cx.sv_null() }.str())}')

	db := doc.get('database') or { panic('no database') }
	println('db name: ${db.attr('name')}')

	// ── Document API: build and mutate programmatically ───────────────────────────
	// Note: V uses value semantics — mutate elements before inserting into the tree.
	section('Document  (build programmatically + mutate)')
	mut srv := cx.Element{
		name: 'server'
	}
	srv.set_attr('host', cx.sv_string('localhost'))
	srv.set_attr('port', cx.sv_int(8080))
	srv.append(cx.mk_element(cx.Element{
		name:  'timeout'
		items: [cx.mk_int(30)]
	}))
	srv.remove_attr('port')
	srv.set_attr('port', cx.sv_int(9090))
	mut new_doc := cx.Document{}
	new_doc.append(cx.mk_element(srv))
	println(new_doc.to_cx())

	// ── chapter.cx: XML-style structured document ─────────────────────────────

	section('chapter.cx  (source)')
	println(read('chapter.cx'))

	section('chapter.cx  →  CX  (canonical)')
	println(native.to_cx(read('chapter.cx')) or { panic(err) })

	section('chapter.cx  →  XML  (structured document with sections and table)')
	println(native.to_xml(read('chapter.cx')) or { panic(err) })

	section('chapter.cx  →  JSON  (nested sections as nested objects)')
	println(native.to_json(read('chapter.cx')) or { panic(err) })

	// ── post.cx: structured blog post ─────────────────────────────────────────

	section('post.cx  (source)')
	println(read('post.cx'))

	section('post.cx  →  CX  (canonical)')
	println(native.to_cx(read('post.cx')) or { panic(err) })

	// ── AST inspection ────────────────────────────────────────────────────────
	section('article.cx  →  AST  →  CX  (round-trip: AST JSON back to canonical CX)')
	println(native.ast_to_cx(native.to_ast(read('article.cx')) or { panic(err) }) or { panic(err) })

	section('article.cx  →  CX  (compact)')
	println(native.to_cx_compact(read('article.cx')) or { panic(err) })

	// ── Document API: CXPath select / transform ──────────────────────────────────

	section('Document API: CXPath select')
	cx_src := "[services\n  [service name=auth  port=8080 active=true]\n  [service name=api   port=9000 active=false]\n  [service name=web   port=80   active=true]\n]"
	doc2 := native.parse_doc(cx_src) or { panic(err) }
	first_svc := doc2.select('//service') or { panic(err) }
	name_attr := first_svc.attr('name') or { panic('no name attr') }
	println('first service: ${name_attr.str()}')
	active_svcs := doc2.select_all('//service[= \$_@active true]') or { panic(err) }
	for svc in active_svcs {
		n := svc.attr('name') or { continue }
		println('active: ${n.str()}')
	}

	section('Document API: modify (a new Doc; the receiver is unchanged)')
	updated2 := doc2.modify('//service[= \$_@name "auth"]', '[set-attr name "renamed-auth"]') or {
		panic(err)
	}
	println(updated2.bytes())

	section('Document API: modify every match')
	all_active2 := doc2.modify('//service', '[set-attr active true]') or { panic(err) }
	active_svcs2 := all_active2.select_all('//service[= \$_@active true]') or { panic(err) }
	println('active services after modify of every service: ${active_svcs2.len}')
}
