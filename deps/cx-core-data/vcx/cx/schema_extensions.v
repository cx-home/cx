module cx

// Tenant extension fields (#1186, RULED: AD-6).
//
// THE PROBLEM. "We need one more field on this thing" arrives in every
// multi-tenant deployment, and CX had no sanctioned mechanism for it. The two
// that could be bent to it both cost something real:
//
//   - a per-tenant BINDING that adds a field (`[add on=<noun> [field …]]`)
//     works and is gate-checked, but it changes the FEATURE document — so
//     each tenant with an added field composes a DIFFERENT grammar. At N
//     tenants that is N bases to reason about on every release, and it puts
//     tenant material in the vendor-document layer, which contradicts
//     [P0-119]'s own taxonomy. Worse, [P0-120] adopt-base derives its power
//     from replaying tenant customizations against a candidate base and
//     classifying them; a field added through a binding is not data in that
//     sense — it IS a different base — so the most common customization of
//     all sits outside the mechanism that exists to make fleet upgrades safe.
//   - a private per-feature blob has no interop, no validation, no
//     projection, and every feature invents its own.
//
// WHERE THIS LIVES, and why. The schema layer, not the XAP layer (AD-6's
// folded sub-question, ruled at execution): "one more field on this thing" is
// not XAP-specific, and a second mechanism later would be the blob outcome by
// another route.
//
// THE FOUR LOAD-BEARING PROPERTIES ARE ENFORCED, NOT PROMISED — which is the
// whole argument for a platform mechanism over an adopter convention:
//
//   1. VALIDATED ON WRITE. An UNdeclared field still refuses exactly as today
//      (S012); a declared one is accepted and checked against its DECLARED
//      type. Extensions only ADD acceptance — they never invent a new refusal
//      for a case the schema already covers.
//   2. CANNOT INVENT A SHAPE. The type vocabulary is closed, and `ref`
//      REQUIRES a `ref-to` naming a type the schema already declares. A
//      tenant field may point at an existing noun; it may not describe a new
//      one.
//   3. CANNOT ENTER AN INVARIANT — by CONSTRUCTION, not by rule. These
//      declarations are a TENANT document. They are never a feature document,
//      so they never reach the composed grammar, so a fold's conservation
//      rule can never read one. That firewall is what keeps an upgrade a pin
//      move no matter how many tenant fields exist.
//   4. READ-OPEN, WRITE-CLOSED OVER HISTORY follows from (3): because
//      extension fields are inert to folds, a field retired from the
//      declarations cannot break a fold replaying historical entries — and
//      the journal never migrates.
//
// THE PIN IS LOAD-BEARING, as everywhere else in CX: `of=` must be the
// address of the schema the declarations are being applied to. Declarations
// authored against a different schema REFUSE rather than silently applying to
// whatever is in front of them.

// ExtensionField is one tenant-declared field on a record type.
pub struct ExtensionField {
pub:
	on     string // the record type it extends
	name   string // the field name
	label  string // what the three faces render
	typ    string // from the closed vocabulary below
	ref_to string // for `ref`: the existing type it points at
}

// extension_types is the CLOSED type vocabulary. Closed is the point: an open
// one is the untyped blob with extra steps.
const extension_types = ['text', 'int', 'decimal', 'bool', 'date', 'datetime', 'ref']

// SchemaExtensions is a parsed `[extensions of=… …]` document.
pub struct SchemaExtensions {
pub:
	of     string // the schema address these declarations are written against
	fields []ExtensionField
}

// parse_schema_extensions reads an `[extensions …]` document. Malformity is
// S026 and is reported as an error string; the caller surfaces it the way
// schema-load failures are surfaced, so an adopter treats a broken
// declaration exactly like a broken schema rather than as a silent no-op.
pub fn parse_schema_extensions(text string) !SchemaExtensions {
	doc := parse(text) or { return error('S026: extensions document does not parse: ${err}') }
	mut root := ?Element(none)
	for n in doc.elements {
		if n.is_element() && n.element_head().name == 'extensions' {
			root = *n.element()
			break
		}
	}
	r := root or { return error('S026: not an [extensions …] document') }
	mut fields := []ExtensionField{}
	for it in r.items {
		if !it.is_element() {
			continue
		}
		e := it.element()
		if e.name != 'extension' {
			return error('S026: [extensions] carries a [${e.name}] — only [extension …] children are declarations')
		}
		on := fc_attr(e, 'on')
		name := fc_attr(e, 'name')
		typ := fc_attr(e, 'type')
		ref_to := fc_attr(e, 'ref-to')
		if on == '' || name == '' {
			return error('S026: [extension …] requires on= (the record type) and name= (the field)')
		}
		if typ !in extension_types {
			return error('S026: [extension ${on}.${name}] type="${typ}" is outside the closed vocabulary (${extension_types.join(', ')})')
		}
		if typ == 'ref' && ref_to == '' {
			return error('S026: [extension ${on}.${name}] type=ref requires ref-to= naming an existing type — a tenant field may POINT at a noun the schema declares, never invent one')
		}
		if typ != 'ref' && ref_to != '' {
			return error('S026: [extension ${on}.${name}] carries ref-to= but type="${typ}" — ref-to is meaningful only for type=ref')
		}
		fields << ExtensionField{
			on:     on
			name:   name
			label:  fc_attr(e, 'label')
			typ:    typ
			ref_to: ref_to
		}
	}
	return SchemaExtensions{
		of:     fc_attr(r, 'of')
		fields: fields
	}
}

// bind_schema_extensions resolves declarations against the schema they claim
// to extend. Two checks, both fail-closed:
//
//   - the `of=` pin must be the address of THIS schema. A tenant's
//     declarations written against a different (or an older) schema are not
//     silently applied to whatever happens to be loaded.
//   - a `ref` must resolve to a type the schema declares.
//
// Returns record-type -> field name -> declaration.
pub fn bind_schema_extensions(ext SchemaExtensions, schema_text string, sm SchemaModel) !map[string]map[string]ExtensionField {
	if ext.of != '' {
		addr := cx_text_hash(schema_text) or {
			return error('S026: cannot address the schema to check the extensions pin: ${err}')
		}
		if ext.of != addr {
			return error('S026: [extensions of="${ext.of}"] does not name this schema (${addr}) — declarations are pinned to the schema they were written against')
		}
	}
	mut out := map[string]map[string]ExtensionField{}
	for f in ext.fields {
		if f.typ == 'ref' && f.ref_to !in sm.types {
			return error('S026: [extension ${f.on}.${f.name}] ref-to="${f.ref_to}" names no type this schema declares')
		}
		mut per_type := if f.on in out { out[f.on].clone() } else { map[string]ExtensionField{} }
		if f.name in per_type {
			return error('S026: [extension ${f.on}.${f.name}] is declared twice')
		}
		per_type[f.name] = f
		out[f.on] = per_type.clone()
	}
	return out
}

// extension_type_ok checks a value against a declared extension type. A
// declared field is CHECKED, not merely tolerated — that is the difference
// between this and an untyped map.
fn extension_type_ok(f ExtensionField, v ScalarValue) bool {
	s := v.str()
	return match f.typ {
		'text' { true }
		'bool' { s in ['true', 'false'] }
		'int' { s.i64().str() == s }
		'decimal' { s.f64() != 0.0 || s.trim_left('-0.') == '' || s == '0' }
		'date' { s.len == 10 && s[4] == `-` && s[7] == `-` }
		'datetime' { s.contains('T') }
		// A ref carries the referent's id as text; the SHAPE it points at is
		// checked at declaration time (ref-to must resolve), which is what
		// stops a tenant inventing one.
		'ref' { true }
		else { false }
	}
}
