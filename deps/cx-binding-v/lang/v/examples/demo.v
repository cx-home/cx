// demo.v — the CX document model through the native binding (lang/v/native).
//
//   make examples      (builds and runs this and transform.v; part of make check)
//
// `native` is the binding: parse, the format conversions, and the Layer-1
// Doc (select / select_all / modify). The node types it hands back are the
// engine's own (cx.Document, cx.Element, cx.Node), so the tree is read and
// built with the engine module `cx` beside it.
import native
import cx

fn main() {
	src := "[config version='1.0' debug=false
  [server host=localhost port=8080]
  [database url='postgres://localhost/mydb' pool=10]
  [cache enabled=true ttl=300]
]"

	println('=== CX Document Model Demo ===\n')

	// 1. Parse
	mut doc := native.parse(src) or { panic(err) }

	// 2. Read: navigate to server and print attrs
	server := doc.at('config/server') or { panic('no config/server') }
	host := server.attr_val('host') or { panic('no host attr') }
	port := server.attr_val('port') or { panic('no port attr') }
	println('server.host = ${host.str()}')
	println('server.port = ${port.str()}')

	// 3. Update: change host to prod.example.com
	// 4. Create: append a timeout element with text child to server
	// 5. Delete: remove cache child from config
	//
	// V uses value semantics: doc.at() returns a copy.
	// To mutate the tree, copy each level, modify it, then write it back.
	mut new_top := doc.elements.clone()
	for i, top in new_top {
		if top.is_element() && top.element().name == 'config' {
			mut config := *top.element()
			mut new_items := config.items.clone()
			for j, child in new_items {
				if child.is_element() && child.element().name == 'server' {
					mut srv := *child.element()
					// 3. update host
					srv.set_attr('host', cx.sv_string('prod.example.com'))
					// 4. append timeout with text child
					srv.append(cx.mk_element(cx.Element{
						name:  'timeout'
						items: [cx.mk_text('30')]
					}))
					new_items[j] = cx.mk_element(srv)
				}
			}
			config.items = new_items
			// 5. remove cache child
			config.remove_child('cache')
			new_top[i] = cx.mk_element(config)
		}
	}
	doc.elements = new_top

	println('\nAfter mutations:')
	println(doc.to_cx())

	println('\n=== CX Streaming Demo ===\n')

	events := cx.stream(src) or { panic(err) }
	for ev in events {
		match ev {
			cx.StreamStartDoc {
				println('event: start_doc')
			}
			cx.StreamEndDoc {
				println('event: end_doc')
			}
			cx.StreamStartElement {
				mut line := 'event: start_element  name=${ev.name}'
				for a in ev.attrs {
					line += '  ${a.name}=${a.value.str()}'
				}
				println(line)
			}
			cx.StreamEndElement {
				println('event: end_element  name=${ev.name}')
			}
			cx.StreamText {
				println('event: text  ${ev.value}')
			}
			cx.StreamScalar {
				println('event: scalar  ${ev.value.str()}')
			}
			else {
				println('event: ${ev.type_name()}')
			}
		}
	}

	println('\n=== CXPath Select Demo ===\n')

	services_src := "[services\n  [service name=auth  port=8080 active=true]\n  [service name=api   port=9000 active=false]\n  [service name=web   port=80   active=true]\n]"
	sdoc := native.parse_doc(services_src) or { panic(err) }

	first_svc := sdoc.select('//service') or { panic(err) }
	first_name := first_svc.attr('name') or { panic('no name attr') }
	println('first service: ${first_name.str()}')

	active_svcs := sdoc.select_all('//service[= \$_@active true]') or { panic(err) }
	for svc in active_svcs {
		n := svc.attr('name') or { continue }
		println('active: ${n.str()}')
	}

	println('\n=== Modify Demo ===\n')

	// modify returns a new Doc; sdoc itself is unchanged.
	renamed := sdoc.modify('//service[= \$_@name "auth"]', '[set-attr name "renamed-auth"]') or {
		panic(err)
	}
	println('After modify:')
	println(renamed.bytes())

	all_active := sdoc.modify('//service', '[set-attr active true]') or { panic(err) }
	after_all := all_active.select_all('//service[= \$_@active true]') or { panic(err) }
	println('Active services after modify of every service: ${after_all.len}')
}
