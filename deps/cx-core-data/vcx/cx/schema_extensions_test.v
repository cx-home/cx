module cx

// Tenant extension fields (#1186, RULED: AD-6).
//
// The four load-bearing properties are the point of the mechanism, and each is
// asserted BOTH ways here. A mechanism that only ever accepts is the untyped
// blob the ruling refused; a mechanism that only ever refuses is the binding
// that forks the grammar. The value is precisely in where the line falls.

const ext_schema = "[schema of=order mode=strict]
[order [attr id::string [req]] [attr total::string [opt]]]
[person [attr id::string [req]]]
"

fn ext_validate(doc_text string, exts string) []Diagnostic {
	doc := parse(doc_text) or { panic('doc: ${err}') }
	rep := validate(doc, ext_schema, ValidateOptions{ extensions: exts }) or {
		panic('validate: ${err}')
	}
	return rep.diagnostics
}

fn ext_codes(doc_text string, exts string) []string {
	mut out := []string{}
	for d in ext_validate(doc_text, exts) {
		out << d.code
	}
	return out
}

fn ext_pin() string {
	return cx_text_hash(ext_schema) or { panic(err) }
}

// ── property 1: validated on write ──────────────────────────────────────────

// The baseline the mechanism exists to change: without declarations, a tenant
// field is an unknown attribute and strict mode refuses it.
fn test_undeclared_field_still_refuses() {
	codes := ext_codes("[order id='1' cost-centre='CC-9']", '')
	assert 'S012' in codes, 'an undeclared tenant field must still refuse: ${codes}'
}

// With the tenant's declaration, the same document validates — and NOTHING
// about the vendor schema changed to make that true.
fn test_declared_field_is_accepted() {
	exts := "[extensions of='${ext_pin()}'
  [extension on=order name=cost-centre label='Cost centre' type=text]]"
	codes := ext_codes("[order id='1' cost-centre='CC-9']", exts)
	assert codes.len == 0, 'a declared tenant field must validate: ${codes}'
}

// Declaring a field does not make it untyped. This is the whole difference
// between this mechanism and an extension blob.
fn test_declared_field_is_checked_against_its_declared_type() {
	exts := "[extensions of='${ext_pin()}'
  [extension on=order name=seats label='Seats' type=int]]"
	ok := ext_codes("[order id='1' seats='12']", exts)
	assert ok.len == 0, 'a well-typed extension value must pass: ${ok}'
	bad := ext_codes("[order id='1' seats='dozen']", exts)
	assert 'S005' in bad, 'a mistyped extension value must refuse: ${bad}'
}

// A declaration covers the record type it names and no other.
fn test_a_declaration_does_not_leak_to_another_record_type() {
	exts := "[extensions of='${ext_pin()}'
  [extension on=person name=nickname label='Nickname' type=text]]"
	codes := ext_codes("[order id='1' nickname='x']", exts)
	assert 'S012' in codes, 'a person declaration must not admit the field on an order: ${codes}'
}

// ── property 2: cannot invent a shape ───────────────────────────────────────

// Asserted positively, never as an empty `if _ := …` body: that shape reports
// "NO asserts" and would pass just as happily if the call started succeeding.
fn test_type_vocabulary_is_closed() {
	mut errored := false
	parse_schema_extensions('[extensions [extension on=order name=x type=blob]]') or { errored = true }
	assert errored, 'an open type vocabulary is the blob outcome the ruling refused'
}

fn test_ref_must_point_at_a_type_the_schema_declares() {
	// ref WITHOUT ref-to — a field that points at nothing in particular.
	mut no_refto := false
	parse_schema_extensions('[extensions [extension on=order name=owner type=ref]]') or {
		no_refto = true
	}
	assert no_refto, 'type=ref must require ref-to'

	sm := parse_schema(ext_schema) or { panic(err) }

	// ref-to naming a type the schema does not declare — inventing a shape.
	ext := parse_schema_extensions('[extensions [extension on=order name=owner type=ref ref-to=unicorn]]') or {
		panic(err)
	}
	mut unresolved := false
	bind_schema_extensions(ext, ext_schema, sm) or { unresolved = true }
	assert unresolved, 'ref-to must resolve against the schema — a tenant may POINT at a noun the schema declares, never invent one'

	// ref-to naming a declared type resolves.
	good := parse_schema_extensions('[extensions [extension on=order name=owner type=ref ref-to=person]]') or {
		panic(err)
	}
	bound := bind_schema_extensions(good, ext_schema, sm) or {
		panic('a ref to a declared type must bind: ${err}')
	}
	assert 'order' in bound
}

// ── the pin ─────────────────────────────────────────────────────────────────

// Declarations are pinned to the schema they were written against, exactly
// like every other pin in CX. Applying a tenant's declarations to a schema
// they were not written for is how a field silently lands on the wrong record.
fn test_of_pin_is_load_bearing() {
	exts := "[extensions of='sha2-256:${'ab'.repeat(32)}'
  [extension on=order name=cost-centre type=text]]"
	codes := ext_codes("[order id='1' cost-centre='CC-9']", exts)
	assert codes.len > 0, 'a mismatched pin must refuse rather than silently apply'
	assert codes[0] == 'S026', 'a mismatched pin is an extension-declaration fault: ${codes}'
}

// A BROKEN declaration must not be a silent no-op: an adopter whose extension
// document does not load would otherwise believe fields are validated that
// simply are not.
fn test_a_broken_declaration_refuses_rather_than_doing_nothing() {
	codes := ext_codes("[order id='1']", '[extensions [extension on=order name=x type=nope]]')
	assert codes.len > 0, 'a malformed extensions document must be surfaced, not ignored'
}

// ── property 3/4: the firewall ──────────────────────────────────────────────

// The firewall, asserted rather than promised: extension declarations are a
// TENANT document. They are never a feature document, so they cannot reach the
// composed grammar — and therefore cannot be read by a fold's conservation
// rule, which is what keeps an upgrade a pin move however many fields exist.
//
// Asserted structurally: binding declarations mutates only the SchemaModel's
// extensions map, and leaves the declared type set — the thing a grammar and a
// fold are built from — byte-identical.
fn test_declarations_never_enter_the_declared_type_set() {
	before := parse_schema(ext_schema) or { panic(err) }
	ext := parse_schema_extensions("[extensions [extension on=order name=cost-centre type=text]]") or {
		panic(err)
	}
	mut after := parse_schema(ext_schema) or { panic(err) }
	after.extensions = bind_schema_extensions(ext, ext_schema, after) or { panic(err) }
	assert after.types.len == before.types.len, 'a tenant field must not become a declared type'
	for name, _ in before.types {
		assert name in after.types
		assert after.types[name].attrs.len == before.types[name].attrs.len,
			'a tenant field must not become an attribute OF a declared type — that is the fork AD-6 refuses'
	}
	// …and the extension is nonetheless in force for validation.
	assert 'order' in after.extensions
	assert 'cost-centre' in after.extensions['order']
}

// Open mode was already open; declarations add nothing there. Pinned so the
// mechanism cannot quietly become a new refusal in a mode that never refused.
fn test_open_mode_is_unchanged() {
	open_schema := ext_schema.replace('mode=strict', 'mode=open')
	doc := parse("[order id='1' whatever='x']") or { panic(err) }
	rep := validate(doc, open_schema, ValidateOptions{}) or { panic(err) }
	assert rep.diagnostics.len == 0, 'open mode must stay open: ${rep.diagnostics}'
}

// No declarations supplied means the validator behaves exactly as before —
// the mechanism is opt-in and inert until a tenant uses it.
fn test_absent_declarations_change_nothing() {
	a := ext_codes("[order id='1' total='9']", '')
	assert a.len == 0, 'a clean document must stay clean: ${a}'
}
