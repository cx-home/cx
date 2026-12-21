module fabric

import cx
import store
import time
import code {
	Closure,
	MatchEnv,
	bus_attr,
	bus_attr_int,
	bus_map_value,
	bus_plain_string,
	bus_str,
	invoke_closure,
	is_err_value,
	mk_err,
}

// fabric_schema.v — a stream's declared schema (fabric.md §9.3; cx-platform-fabric#7,
// cx-private#1987, RULED: 1987-q1a, 1987-q4a).
//
// `declare` names a durable stream's schema by its content address (schema.md §13.1). The first
// declaration is version 1; a new address runs the compatibility verdict old -> new (cx-core-data
// schema_compat, schema.md §16.5): identical is idempotent, derivable lands version N+1 carrying
// the derived [schema-lineage] claim, refused stops with every missing rule (CXER4938) unless the
// caller hands an authored claim whose endpoints are exactly this pair. Each version is persisted
// twice: the stream's schema record behind a doc-backed alias (`fabric/<tenant>/<stream>/schema`,
// the §9 pattern) with each version's verbatim text beside it, and a [schema-version …] marker entry
// appended on the stream itself, so a replay sees the stream's own history.
//
// On a declared stream `publish` admits an event whose root `schema=` is the current or a recorded
// version, and refuses anything else (CXER4937) — fabric never rewrites a payload. `subscribe` and
// `observe` take `upcast:`, journal.md §3.9's chain, applied to each entry before delivery; an entry
// the chain refuses (CXER4641) stops the receive at that entry, which stays the head of the
// uncommitted tail.

const fab_err_schema_mismatch = 'cx-err:CXER4937' // E_FABRIC_SCHEMA_MISMATCH
const fab_err_schema_refused = 'cx-err:CXER4938' // E_FABRIC_SCHEMA_TRANSITION_REFUSED
const fab_err_claim = 'cx-err:CXER4610' // journal.md: a malformed lineage claim (reused)
const fab_err_schema_unresolved = 'cx-err:CXER1600' // schema.md §13.3: an address with no text (reused)

// FabSchemaVersion is one version row of a stream's schema record.
struct FabSchemaVersion {
	n        int
	schema   string // sha2-256:<hex>
	relation string // '' for version 1, else :additive | :narrowing | :split | :merge
	claim    cx.Node // the version's [schema-lineage] claim, or a null
	at       string
}

fn fab_schema_alias(tenant string, stream string) string {
	return 'fabric/${tenant}/${stream}/schema'
}

fn fab_schema_text_alias(tenant string, stream string, addr string) string {
	return 'fabric/${tenant}/${stream}/schema-text/${addr.all_after(':')}'
}

// fab_schema_load answers a stream's version rows (oldest first); none for an undeclared stream.
fn fab_schema_load(j &store.Journal, stream string) ?[]FabSchemaVersion {
	e := fab_load_meta_doc(j, fab_schema_alias(j.tenant, stream), 'fabric-schema') or { return none }
	mut out := []FabSchemaVersion{}
	for it in e.items {
		if !it.is_element() || it.element().name != 'version' {
			continue
		}
		v := it.element()
		mut claim := cx.mk_null()
		for c in v.items {
			if c.is_element() && c.element().name == 'schema-lineage' {
				claim = c
			}
		}
		out << FabSchemaVersion{
			n:        int(fab_elem_attr_i64(*v, 'n'))
			schema:   fab_elem_attr_str(*v, 'schema')
			relation: fab_elem_attr_str(*v, 'relation')
			claim:    claim
			at:       fab_elem_attr_str(*v, 'at')
		}
	}
	if out.len == 0 {
		return none
	}
	return out
}

fn fab_schema_version_node(v FabSchemaVersion) cx.Node {
	mut attrs := [
		bus_attr_int('n', i64(v.n)),
		bus_attr('schema', v.schema),
	]
	if v.relation != '' {
		attrs << fab_atom_attr('relation', v.relation)
	}
	if v.at != '' {
		attrs << bus_attr('at', v.at)
	}
	mut items := []cx.Node{}
	if v.claim.is_element() {
		items << v.claim
	}
	return cx.mk_element(cx.Element{
		name:  'version'
		attrs: attrs
		items: items
	})
}

fn fab_schema_persist(j &store.Journal, stream string, vs []FabSchemaVersion) {
	doc := cx.mk_element(cx.Element{
		name:  'fabric-schema'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('schema', vs.last().schema),
			bus_attr_int('version', i64(vs.last().n)),
		]
		items: vs.map(fab_schema_version_node(it))
	})
	store.jrn_set_meta_alias(j.store_id, fab_schema_alias(j.tenant, stream), doc)
}

// the verbatim schema text behind an address (schema.md §13.3: text is the content, canonical
// bytes the hash basis)
fn fab_schema_text_put(j &store.Journal, stream string, addr string, text string) {
	doc := cx.mk_element(cx.Element{
		name:  'fabric-schema-text'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('schema', addr),
			bus_attr('text', text),
		]
	})
	store.jrn_set_meta_alias(j.store_id, fab_schema_text_alias(j.tenant, stream, addr), doc)
}

fn fab_schema_text_get(j &store.Journal, stream string, addr string) ?string {
	e := fab_load_meta_doc(j, fab_schema_text_alias(j.tenant, stream, addr), 'fabric-schema-text') or {
		return none
	}
	t := fab_elem_attr_str(e, 'text')
	// self-verify: the text must hash to the address it is stored under
	h := cx.schema_content_hash(t) or { return none }
	if 'sha2-256:' + h.hex() != addr {
		return none
	}
	return t
}

// fab_schema_text_of answers a SCHEMA argument's verbatim text: its .cxs text, a parsed schema
// element's emitted text, or a sha2-256: address the stream already holds the text of.
fn fab_schema_text_of(j &store.Journal, stream string, n cx.Node) !string {
	if s := bus_plain_string(n) {
		if s.starts_with('sha2-256:') {
			return fab_schema_text_get(j, stream, s) or {
				return error('${s} resolves to no schema text this stream holds')
			}
		}
		return s
	}
	if n.is_element() {
		return cx.emit_cx(cx.Document{
			elements: [n]
		})
	}
	return error('a schema is its .cxs text, a parsed schema element or a sha2-256: address')
}

fn fab_declared_node(stream string, v FabSchemaVersion) cx.Node {
	mut attrs := [
		bus_attr('stream', stream),
		bus_attr('schema', v.schema),
		bus_attr_int('version', i64(v.n)),
	]
	if v.relation != '' {
		attrs << fab_atom_attr('relation', v.relation)
	}
	return cx.mk_element(cx.Element{
		name:  'declared'
		attrs: attrs
	})
}

// fab_claim_check answers an authored claim's relation when it is a [schema-lineage] whose
// [from]/[to] are exactly old -> new and which carries an [upcaster] or [derived …]; else the
// CXER4610 refusal.
fn fab_claim_check(claim cx.Node, old string, new string) !string {
	if !claim.is_element() || claim.element().name != 'schema-lineage' {
		return error('opts.claim is a [schema-lineage] claim')
	}
	mut from := ''
	mut to := ''
	mut relation := ''
	mut has_up := false
	for c in claim.element().items {
		if !c.is_element() {
			continue
		}
		ce := c.element()
		// the first item as the journal reads a claim's (jrn_lineage_child_text): a scalar,
		// or the text node a claim read from a document carries (cx-platform-fabric#9)
		txt := if ce.items.len > 0 && ce.items[0].is_scalar_node() {
			cx.scalar_value_str_public(ce.items[0].scalar_value())
		} else if ce.items.len > 0 && ce.items[0].is_text_node() {
			ce.items[0].text_node().value
		} else {
			''
		}
		match ce.name {
			'from' { from = txt }
			'to' { to = txt }
			'relation' { relation = txt }
			'upcaster', 'derived' { has_up = true }
			else {}
		}
	}
	if from != old || to != new {
		return error('the claim reads ${from} -> ${to}; this transition is ${old} -> ${new}')
	}
	if !has_up {
		return error('the claim carries neither an [upcaster] nor [derived …] rules')
	}
	rel := if relation.starts_with(':') { relation } else { ':' + relation }
	if rel !in [':additive', ':narrowing', ':split', ':merge'] {
		return error('the claim relation ${relation} is not one of :additive :narrowing :split :merge')
	}
	return rel
}

// fab_schema_marker appends the [schema-version …] marker entry on the stream.
fn fab_schema_marker(f &FabricState, stream string, v FabSchemaVersion, opts cx.Node) cx.Node {
	mut actor := 'fabric:declare'
	if a := bus_map_value(opts, 'actor') {
		if s := bus_plain_string(a) {
			actor = s
		}
	}
	marker := cx.mk_element(cx.Element{
		name:  'schema-version'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('schema', v.schema),
			bus_attr_int('version', i64(v.n)),
			bus_attr('at', v.at),
		]
	})
	attribution := cx.mk_map([
		cx.mk_entry('actor', bus_str(actor)),
		cx.mk_entry('authority', bus_str('fabric:schema')),
		cx.mk_entry('stream', bus_str(stream)),
	])
	return store.journal_stdlib_builtin('journal-append', [f.journal_elem, marker, attribution]) or {
		mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: journal-append unavailable')
	}
}

// fabric_declare is [$fabric:declare $f STREAM SCHEMA opts?] -> [declared stream= schema= version=N
// relation=].
fn fabric_declare(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declare expects ($fabric, $stream, $schema, $opts?)')
	}
	f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_empty_map() }
	if fab_latest_has(f, stream) || stream in f.responders {
		return mk_err(fab_err_schema_refused, 'E_FABRIC_SCHEMA_TRANSITION_REFUSED: ${stream} is a transient channel — no history, nothing to evolve (fabric.md §9.3)')
	}
	j, jerr, jok := fab_journal_of(f)
	if !jok {
		return jerr
	}
	text := fab_schema_text_of(j, stream, args[2]) or {
		return mk_err(fab_err_schema_unresolved, 'E_VALIDATE_SCHEMA_NOT_FOUND: declare ${stream}: ${err.msg()}')
	}
	h := cx.schema_content_hash(text) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declare ${stream}: the schema does not load: ${err.msg()}')
	}
	addr := 'sha2-256:' + h.hex()
	at := time.utc().format_rfc3339()
	vs := fab_schema_load(j, stream) or { []FabSchemaVersion{} }
	if vs.len == 0 {
		cx.schema_compat(text, text, cx.SchemaCompatOpts{}) or {
			return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declare ${stream}: the schema does not load: ${err.msg()}')
		}
		v := FabSchemaVersion{
			n:      1
			schema: addr
			claim:  cx.mk_null()
			at:     at
		}
		fab_schema_text_put(j, stream, addr, text)
		r := fab_schema_marker(f, stream, v, opts)
		if is_err_value(r) {
			return r
		}
		fab_schema_persist(j, stream, [v])
		return fab_declared_node(stream, v)
	}
	cur := vs.last()
	if cur.schema == addr {
		return fab_declared_node(stream, cur)
	}
	old_text := fab_schema_text_get(j, stream, cur.schema) or {
		return mk_err(fab_err_schema_unresolved, 'E_VALIDATE_SCHEMA_NOT_FOUND: declare ${stream}: the current version ${cur.schema} has no text in the store')
	}
	rep := cx.schema_compat(old_text, text, cx.SchemaCompatOpts{}) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declare ${stream}: ${err.msg()}')
	}
	if rep.verdict == 'identical' {
		return fab_declared_node(stream, cur)
	}
	mut relation := ':additive'
	mut claim := cx.mk_null()
	if rep.verdict == 'derivable' {
		at_l := rep.translator.index('[schema-lineage') or { -1 }
		if at_l >= 0 {
			doc := cx.parse(rep.translator[at_l..]) or { cx.Document{} }
			if doc.elements.len > 0 {
				claim = doc.elements[0]
			}
		}
	} else {
		authored := bus_map_value(opts, 'claim') or {
			mut rows := []cx.Node{}
			for c in rep.changes {
				if c.prompt == '' {
					continue
				}
				rows << cx.mk_element(cx.Element{
					name:  'missing-rule'
					attrs: [
						fab_atom_attr('class', c.class),
						bus_attr('type', c.type_name),
						bus_attr('field', c.field),
						bus_attr('prompt', c.prompt),
					]
				})
			}
			fields := rep.changes.filter(it.prompt != '').map('${it.type_name}/${it.field}').join(', ')
			return cx.mk_element(cx.Element{
				name:  'err'
				attrs: [
					bus_attr('code', fab_err_schema_refused),
					bus_attr('message', 'E_FABRIC_SCHEMA_TRANSITION_REFUSED: ${stream}: ${cur.schema} -> ${addr} is refused (${fields}); hand opts.claim, an authored [schema-lineage] claim of this pair, to land it'),
				]
				items: rows
			})
		}
		relation = fab_claim_check(authored, cur.schema, addr) or {
			return mk_err(fab_err_claim, 'E_JOURNAL_LINEAGE_CLAIM_INVALID: declare ${stream}: ${err.msg()}')
		}
		claim = authored
	}
	v := FabSchemaVersion{
		n:        cur.n + 1
		schema:   addr
		relation: relation
		claim:    claim
		at:       at
	}
	fab_schema_text_put(j, stream, addr, text)
	r := fab_schema_marker(f, stream, v, opts)
	if is_err_value(r) {
		return r
	}
	mut all := vs.clone()
	all << v
	fab_schema_persist(j, stream, all)
	return fab_declared_node(stream, v)
}

// fabric_declared is [$fabric:declared $f STREAM] -> [declared stream= schema= version=N
// [version n= schema= relation= [schema-lineage …]?]*] | [empty]: each version row carries its claim
// itself, so `$d/version/schema-lineage` is the claim set journal's lineage-path takes.
fn fabric_declared(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declared expects ($fabric, $stream)')
	}
	f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	j, jerr, jok := fab_journal_of(f)
	if !jok {
		return jerr
	}
	vs := fab_schema_load(j, stream) or { return cx.mk_element(cx.Element{
		name: 'empty'
	}) }
	cur := vs.last()
	mut rows := []cx.Node{}
	for v in vs {
		mut attrs := [
			bus_attr_int('n', i64(v.n)),
			bus_attr('schema', v.schema),
		]
		if v.relation != '' {
			attrs << fab_atom_attr('relation', v.relation)
		}
		mut items := []cx.Node{}
		if v.claim.is_element() {
			items << v.claim
		}
		rows << cx.mk_element(cx.Element{
			name:  'version'
			attrs: attrs
			items: items
		})
	}
	return cx.mk_element(cx.Element{
		name:  'declared'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('schema', cur.schema),
			bus_attr_int('version', i64(cur.n)),
		]
		items: rows
	})
}

// fab_publish_schema_check answers the CXER4937 refusal for an event a declared stream does not
// admit, or none (an undeclared stream, or a current / recorded address).
fn fab_publish_schema_check(f &FabricState, stream string, event cx.Node) ?cx.Node {
	j, _, jok := fab_journal_of(f)
	if !jok {
		return none
	}
	vs := fab_schema_load(j, stream) or { return none }
	recorded := vs.map(it.schema)
	mut addr := ''
	if event.is_element() {
		addr = event.element().attr('schema')
	}
	if addr != '' && addr in recorded {
		return none
	}
	why := if !event.is_element() {
		'the event is not element-shaped'
	} else if addr == '' {
		'the event carries no schema='
	} else {
		'schema=${addr} is unknown to the stream'
	}
	return mk_err(fab_err_schema_mismatch, 'E_FABRIC_SCHEMA_MISMATCH: ${stream}: ${why}; current ${vs.last().schema}, recorded ${recorded.join(' ')}')
}

// fab_upcast_entry applies a subscription's chain to one [entry] (journal.md §3.9 through the
// journal's own upcast verb): the upcast entry, or the journal's refusal.
fn fab_upcast_entry(entry cx.Node, chain cx.Node, mut env MatchEnv) cx.Node {
	r := invoke_closure(Closure{
		builtin_name: 'journal-upcast'
	}, [cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: [entry]
	}), chain], mut env) or { return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: upcast: ${err.msg()}') }
	if is_err_value(r) {
		return r
	}
	if r.is_element() && r.element().items.len == 1 {
		return r.element().items[0]
	}
	return entry
}

// fab_atom_attr is an attribute whose value is the atom `:v` (a leading `:` in v is dropped).
fn fab_atom_attr(name string, v string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v.trim_left(':')), cx.AttributeMeta{
		data_type: ?string('atom')
	})
}
