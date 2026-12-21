module main

import cx

// Round-trip guard for the `cx scaffold` templates (#306, #448): every kind
// must parse as current CX, carry NO retired surface forms, and yield the
// INTENDED typed values. The retired `:table[…]` form parsed as a raw-text
// blob (zero tables, #306), and the retired single-colon type annotations
// (`port:u16=8080`, `[date :date …]`) parse as namespace-qualified names on
// the current surface (lexicon.ebnf [L50]/[L51]) — `cx --json` showed a
// `"port:u16"` KEY instead of a u16-typed `port` (#448). These tests pin the
// scaffold to live syntax at the AST level; vcx/tests/scaffold_cli_test.v
// drives the built binary over the same templates.

fn scaffold_kinds() map[string]string {
	return {
		'config': scaffold_config
		'data':   scaffold_data
		'doc':    scaffold_doc
		'log':    scaffold_log
		'table':  scaffold_table
	}
}

// Scalar type names that the RETIRED single-colon annotation could glue.
// On the current surface a type is glued with a DOUBLE colon (`::u16`); a
// single glued colon is the namespace qualifier.
const retired_glued_types = ['u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64', 'f16', 'f32',
	'f64', 'int', 'float', 'bool', 'decimal', 'bigint', 'date', 'datetime', 'time', 'atom',
	'bytes', 'string', 'null']

// first_single_colon_type returns the first retired single-colon type
// annotation (`name:type=…`, `[name :type …]`) found in src, or none.
// A `::` (current surface) never matches: the first colon is skipped because
// the NEXT char is a colon, the second because the PREVIOUS char is one.
fn first_single_colon_type(src string) ?string {
	for i := 0; i < src.len; i++ {
		if src[i] != `:` {
			continue
		}
		if i > 0 && src[i - 1] == `:` {
			continue
		}
		if i + 1 < src.len && src[i + 1] == `:` {
			continue
		}
		rest := src[i + 1..]
		for t in retired_glued_types {
			if !rest.starts_with(t) {
				continue
			}
			j := i + 1 + t.len
			if j >= src.len {
				return src[i..]
			}
			nc := src[j]
			// token must END after the type name to read as an annotation
			if nc == `=` || nc == ` ` || nc == `]` || nc == `[` || nc == `\n` {
				return src[i..j]
			}
		}
	}
	return none
}

// root_element finds the first root element named `name` (documents may
// carry top-level comments alongside the element roots).
fn root_element(doc cx.Document, name string) ?cx.Element {
	for n in doc.elements {
		if n.is_element() {
			el := n.element()
			if el.name == name {
				return *el
			}
		}
	}
	return none
}

fn attr_of(e cx.Element, name string) ?cx.Attribute {
	for a in e.attrs {
		if a.name == name {
			return a
		}
	}
	return none
}

fn test_scaffold_templates_parse() {
	for kind, tpl in scaffold_kinds() {
		cx.parse(tpl) or {
			assert false, 'scaffold ${kind} template no longer parses: ${err.msg()}'
		}
	}
}

fn test_scaffold_templates_carry_no_retired_surface() {
	for kind, tpl in scaffold_kinds() {
		assert !tpl.contains(':table['), 'scaffold ${kind} carries the retired :table[ block form'
		if hit := first_single_colon_type(tpl) {
			assert false, 'scaffold ${kind} carries a retired single-colon type annotation: `${hit}` (current surface glues types with `::`)'
		}
	}
}

fn test_scaffold_config_typed_attrs() {
	doc := cx.parse(scaffold_config) or {
		assert false, 'scaffold config no longer parses: ${err.msg()}'
		return
	}
	cfg := root_element(doc, 'config') or {
		assert false, 'scaffold config has no [config] root'
		return
	}
	assert cfg.attr('env') == 'dev', 'env must parse as an ATTRIBUTE of [config], got "${cfg.attr('env')}"'
	srv := cfg.get('server') or {
		assert false, 'scaffold config has no [server] child'
		return
	}
	port := attr_of(srv, 'port') or {
		assert false, 'server carries no `port` attribute — a retired single-colon annotation parses as a `port:u16` namespace-qualified name'
		return
	}
	assert port.data_type() or { '' } == 'u16', 'port must be ::u16 typed'
	assert srv.attr('port') == '8080'
	assert !srv.has_attr('port:u16')
	db := cfg.get('database') or {
		assert false, 'scaffold config has no [database] child'
		return
	}
	pool := attr_of(db, 'pool_size') or {
		assert false, 'database carries no `pool_size` attribute'
		return
	}
	assert pool.data_type() or { '' } == 'u8', 'pool_size must be ::u8 typed'
	timeout := attr_of(db, 'connect_timeout_ms') or {
		assert false, 'database carries no `connect_timeout_ms` attribute'
		return
	}
	assert timeout.data_type() or { '' } == 'u32', 'connect_timeout_ms must be ::u32 typed'
}

fn test_scaffold_data_typed_prices() {
	doc := cx.parse(scaffold_data) or {
		assert false, 'scaffold data no longer parses: ${err.msg()}'
		return
	}
	catalog := root_element(doc, 'catalog') or {
		assert false, 'scaffold data has no [catalog] root'
		return
	}
	products := catalog.get_all('product')
	assert products.len == 3
	for p in products {
		price := attr_of(p, 'price') or {
			assert false, 'product carries no `price` attribute — a retired single-colon annotation parses as a `price:decimal` namespace-qualified name'
			return
		}
		assert price.data_type() or { '' } == 'decimal', 'price must be ::decimal typed'
		assert !p.has_attr('price:decimal')
	}
}

fn test_scaffold_doc_typed_date() {
	doc := cx.parse(scaffold_doc) or {
		assert false, 'scaffold doc no longer parses: ${err.msg()}'
		return
	}
	article := root_element(doc, 'article') or {
		assert false, 'scaffold doc has no [article] root'
		return
	}
	date_el := article.get('date') or {
		assert false, 'scaffold doc has no [date] child'
		return
	}
	assert date_el.data_type() or { '' } == 'date', 'date element must be ::date typed — the retired `[date :date …]` form parses `:date` as a child token'
}

fn test_scaffold_log_events() {
	doc := cx.parse(scaffold_log) or {
		assert false, 'scaffold log no longer parses: ${err.msg()}'
		return
	}
	mut events := []cx.Element{}
	for n in doc.elements {
		if n.is_element() {
			events << *n.element()
		}
	}
	assert events.len == 3, 'scaffold log must parse as three logfmt event roots'
	assert events[0].attr('level') == 'info'
	assert events[1].attr('slow') == 'true'
	assert events[2].attr('err') == 'connection refused'
}

fn test_scaffold_table_round_trips_through_table_api() {
	tables := cx.tables_from_cx(scaffold_table) or {
		assert false, 'tables_from_cx on scaffold table: ${err.msg()}'
		return
	}
	assert tables.len == 1
	assert tables[0].row_count() == 3
	assert tables[0].col_count() == 5
	assert tables[0].cols() == ['id', 'name', 'age', 'city', 'email']
	types := tables[0].types()
	assert types[0] == 'int'
	assert types[2] == 'int'
}

fn test_scaffold_doc_embedded_table_round_trips() {
	tables := cx.tables_from_cx(scaffold_doc) or {
		assert false, 'tables_from_cx on scaffold doc: ${err.msg()}'
		return
	}
	assert tables.len == 1
	assert tables[0].row_count() == 3
	assert tables[0].cols() == ['metric', 'value']
}

// ── the bundled namespaces a lockfile writes `bundled:` for (RULED: 1427-h) ──
// #1427-b split the bundled surface into `cx-stdlib` (Ring 1) and
// `cx-platform` (Ring 2). `cx lock` writes `resolved="bundled:<version>"` for
// a registered name it recognizes as bundled and a PLACEHOLDER (with a
// warning) for one it does not — so a Ring-2 import that stopped being
// recognized would not fail loudly, it would quietly land in the lockfile as
// an unresolved third-party name. This is the canary for that.
fn test_both_bundled_namespaces_resolve_as_bundled() {
	assert is_bundled_stdlib_name('cx-stdlib'), 'the Ring-1 namespace parent is bundled'
	assert is_bundled_stdlib_name('cx-platform'), 'the Ring-2 namespace parent is bundled (RULED: 1427-h)'
	assert is_bundled_stdlib_name('cx-stdlib/strings'), 'a Ring-1 module is bundled'
	assert is_bundled_stdlib_name('cx-platform/store'), 'a Ring-2 module is bundled after the cutover'
	assert is_bundled_stdlib_name('cx-stdlib/http-client'), 'the 1427-e Ring-1 half is bundled'
	// The pre-cutover spelling is GONE — a program still importing it is not
	// silently treated as bundled. The token is assembled at RUNTIME because
	// `cx --migrate-namespace` sweeps this file like any other, and a literal
	// here would be rewritten into the very spelling it asserts is absent.
	old_spelling := 'cx-stdlib' + '/store'
	assert !is_bundled_stdlib_name(old_spelling), 'the pre-#1427 spelling must not resolve'
	assert !is_bundled_stdlib_name('github.com/example/regex-helpers'), 'a third-party name is not bundled'
}

// ── #1258 — the market BUNDLE the scaffold teaches (RULED: INT-13) ────────
//
// `cx xap init` emits two `[bundle …]` CATALOG OBJECTS beside the three
// feature layers: a core pack over the two base features, and the suite that
// INCLUDES it and adds the composite. A bundle is a commercial grouping, never
// a semantic composition (xap_feature_distribution_market.md §5.3) — composites
// join grammars, bundles join price tags — so the scaffold teaches the shape
// rather than leaving an adopter to invent one.
//
// The claim under test is the normative one: the member set a bundle DEFINES is
// the transitive closure of its own `[members]` and the closure of every bundle
// it includes, duplicates collapsed on member identity and sorted by it. It is
// computed here over the generated TEXT, so a template that stopped composing —
// an include naming a version the core pack does not carry, a member that is
// neither a package pin nor an instance binding, a `version=1` int where the
// schema wants a string — is caught at the AST level, the way the rest of this
// file pins the `cx scaffold` templates.

// xa_bundle_member_id is §5.3's member identity: `package=` for a package pin,
// `name=` for an instance binding. A member carries one or the other, never both.
fn xa_bundle_member_id(m cx.Element) string {
	p := m.attr('package')
	if p != '' {
		return p
	}
	return m.attr('name')
}

fn xa_bundle_members_of(b cx.Element) []cx.Element {
	block := b.get('members') or { return [] }
	return block.get_all('member')
}

fn test_xap_init_bundle_scaffold_closes_over_its_include() {
	files := xap_init_files('demo')
	core_src := files['demo-core.bundle.cxd']
	suite_src := files['demo.bundle.cxd']
	assert core_src != '', 'cx xap init must scaffold the core pack (demo-core.bundle.cxd, #1258)'
	assert suite_src != '', 'cx xap init must scaffold the suite bundle (demo.bundle.cxd, #1258)'

	core_doc := cx.parse(core_src) or {
		assert false, 'the scaffolded core bundle no longer parses: ${err.msg()}'
		return
	}
	suite_doc := cx.parse(suite_src) or {
		assert false, 'the scaffolded suite bundle no longer parses: ${err.msg()}'
		return
	}
	core := root_element(core_doc, 'bundle') or {
		assert false, 'the scaffolded core pack has no [bundle] root'
		return
	}
	suite := root_element(suite_doc, 'bundle') or {
		assert false, 'the scaffolded suite has no [bundle] root'
		return
	}

	assert core.attr('name') == 'demo-core'
	assert suite.attr('name') == 'demo'
	// bundle.cxs types both identifying attributes ::string. The #846 lesson
	// (an unquoted int against ::string slipped through every schema-less
	// layer) applies to this kind too, so the root must carry the quoted form.
	// Asserted on the ROOT's own text, not on the whole file: the template's
	// comment names the bad spelling in order to warn about it.
	assert core.attr('version') == '1' && suite.attr('version') == '1'
	assert core_src.contains("[bundle name=demo-core version='1'")
		&& suite_src.contains("[bundle name=demo version='1'"),
		'a bundle version is ::string — the root must carry the QUOTED form, because `version=1` is an int and bundle.cxs refuses it'
	// Terms are the manifest's [license-terms ref=…] block unchanged; a bundle
	// carries no price (§5.1 — price is a property of a LISTING).
	for b in [core, suite] {
		terms := b.get('license-terms') or {
			assert false, 'a scaffolded bundle must carry [license-terms ref=…]'
			return
		}
		assert terms.attr('ref') != '', '[license-terms] needs its ref='
		assert !b.has_attr('price'), 'a bundle carries no price (§5.1)'
	}

	// THE CLOSURE. Start from the suite's own members, then fold in every
	// bundle it includes — the same rule [$xap:bundle-members] computes over a
	// store, run here over the two documents the scaffold just produced.
	mut closure := map[string]cx.Element{}
	for m in xa_bundle_members_of(suite) {
		closure[xa_bundle_member_id(m)] = m
	}
	includes := suite.get('includes') or {
		assert false, 'the scaffolded suite must NEST — [includes [include bundle=… version=…]] is the shape §5.3 calls the common case'
		return
	}
	incs := includes.get_all('include')
	assert incs.len == 1, 'the suite includes exactly the core pack'
	assert incs[0].attr('bundle') == 'demo-core'
	assert incs[0].attr('version') == core.attr('version'),
		'an [include] names a bundle VERSION, and it must be the one the core pack on disk carries — growth is re-issuance, never silent expansion'
	for m in xa_bundle_members_of(core) {
		id := xa_bundle_member_id(m)
		if id !in closure {
			closure[id] = m
		}
	}

	mut ids := closure.keys()
	ids.sort()
	assert ids == ['owner', 'thing', 'thing-of-owner'],
		'the suite closure is the project it is scaffolded over — its two base features and the composite that joins them — sorted by member identity, got ${ids}'

	// Every member is a package pin OR an instance binding, never both (§5.3).
	for id, m in closure {
		has_pkg := m.attr('package') != ''
		has_of := m.attr('of') != ''
		assert has_pkg != has_of,
			'member `${id}` must be a package pin (package=) or an instance binding (name= + of=), never both and never neither'
		if has_pkg {
			assert m.attr('versions') != '', 'a package pin carries its version range'
		}
	}
}
