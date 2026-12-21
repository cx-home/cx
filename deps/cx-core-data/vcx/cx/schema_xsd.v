module cx

// schema_xsd.v — XSD → CX schema (`cx schema from-xsd`; cx-private#697 slice 2,
// promoting #288's converter; schema.md §16.6, RULED: STREAM-1).
//
// Ring 0: an XSD document (already read through the xml codec) in, a
// deterministic `.cxs` text out. The mapping is the table schema.md §16.6
// states; every construct outside it is a DECLARED non-goal, never a silent
// drop: it is named in a `[; xsd: … ]` note at the head of the output, and a
// non-goal that would make the result REFUSE what the XSD admits (xs:any,
// mixed content) also turns the schema's mode from `closed` to `open`.

pub struct SchemaXsdOpts {
pub mut:
	root string // the root element ('' = the first global xs:element)
}

struct XsdCtx {
mut:
	prefix    string // the XMLSchema namespace prefix ('' = default namespace)
	elements  map[string]Element
	elem_ord  []string
	ctypes    map[string]Element
	stypes    map[string]Element
	groups    map[string]Element
	agroups   map[string]Element
	out       map[string]string
	out_ord   []string
	notes     []string
	open      bool
	visiting  map[string]bool
}

struct XsdCard {
mut:
	min       int
	max       int // -1 = unbounded
}

pub fn schema_from_xsd(xsd Node, opts SchemaXsdOpts) !string {
	if !xsd.is_element() {
		return error('schema from-xsd: the input is not an XML document with an xs:schema root')
	}
	root_el := xsd.element()
	mut ctx := XsdCtx{}
	ctx.prefix = xsd_schema_prefix(root_el) or {
		return error('schema from-xsd: the root element <${root_el.name}> is not an XML Schema <schema> (namespace http://www.w3.org/2001/XMLSchema)')
	}
	if xsd_local(ctx, root_el) != 'schema' {
		return error('schema from-xsd: the root element <${root_el.name}> is not an XML Schema <schema>')
	}
	for n in root_el.items {
		if !n.is_element() {
			continue
		}
		e := n.element()
		nm := xsd_attr(e, 'name')
		match xsd_local(ctx, e) {
			'element' {
				if nm != '' && nm !in ctx.elements {
					ctx.elements[nm] = *e
					ctx.elem_ord << nm
				}
			}
			'complexType' { ctx.ctypes[nm] = *e }
			'simpleType' { ctx.stypes[nm] = *e }
			'group' { ctx.groups[nm] = *e }
			'attributeGroup' { ctx.agroups[nm] = *e }
			'include', 'import', 'redefine', 'override' {
				ctx.note('xs:${xsd_local(ctx, e)} schemaLocation=${xsd_attr(e, 'schemaLocation')} — external schema documents are not read; convert each document on its own')
			}
			'annotation', 'notation' {}
			'attribute' {
				ctx.note('a global xs:attribute (${nm}) — carried only where an xs:attribute ref= names it')
			}
			else {}
		}
	}
	if ctx.elem_ord.len == 0 {
		return error('schema from-xsd: the schema declares no global xs:element — there is no document root to describe')
	}
	root := if opts.root != '' { opts.root } else { ctx.elem_ord[0] }
	if root !in ctx.elements {
		return error('schema from-xsd: --root=${root} names no global xs:element (declared: ${ctx.elem_ord.join(', ')})')
	}
	for nm in ctx.elem_ord {
		ctx.emit_element(nm, ctx.elements[nm] or { continue })
	}
	mode := if ctx.open { 'open' } else { 'closed' }
	mut sb := []string{}
	sb << '[schema of=${root} mode=${mode}]'
	mut notes := ctx.notes.clone()
	notes.sort()
	for nt in notes {
		sb << '[; xsd: ${nt} ]'
	}
	if d := ctx.out[root] {
		sb << d
	}
	mut names := ctx.out_ord.clone()
	names.sort()
	for nm in names {
		if nm == root {
			continue
		}
		sb << ctx.out[nm] or { continue }
	}
	return sb.join('\n') + '\n'
}

fn (mut ctx XsdCtx) note(s string) {
	t := s.replace(']', ')').replace('[', '(')
	if t !in ctx.notes {
		ctx.notes << t
	}
}

const xsd_ns = 'http://www.w3.org/2001/XMLSchema'

fn xsd_schema_prefix(e Element) ?string {
	for a in e.attrs {
		v := scalar_value_str(a.value)
		if v == xsd_ns {
			if a.name == 'xmlns' {
				return ''
			}
			if a.name.starts_with('xmlns:') {
				return a.name.all_after('xmlns:')
			}
		}
	}
	return none
}

fn xsd_local(ctx XsdCtx, e &Element) string {
	if ctx.prefix == '' {
		return if e.name.contains(':') { '' } else { e.name }
	}
	p := ctx.prefix + ':'
	if e.name.starts_with(p) {
		return e.name[p.len..]
	}
	return ''
}

fn xsd_attr(e &Element, name string) string {
	for a in e.attrs {
		if a.name == name {
			return scalar_value_str(a.value)
		}
	}
	return ''
}

fn xsd_strip_prefix(ref string) string {
	return if i := ref.index(':') { ref[i + 1..] } else { ref }
}

// xsd_builtin answers the CX kind and clauses for an XSD built-in type
// (schema.md §16.6 rule X4), or none for a user type.
fn (mut ctx XsdCtx) xsd_builtin(ref string) ?(string, []string) {
	mut local := ref
	if i := ref.index(':') {
		if ref[..i] != ctx.prefix {
			return none
		}
		local = ref[i + 1..]
	} else if ctx.prefix != '' {
		return none
	}
	return match local {
		'string', 'normalizedString', 'token', 'Name', 'NCName', 'NMTOKEN', 'ID', 'IDREF',
		'ENTITY', 'anyURI', 'QName', 'language', 'hexBinary' {
			'string', []string{}
		}
		'boolean' { 'bool', []string{} }
		'decimal' { 'decimal', []string{} }
		'integer' { 'int', []string{} }
		'long' { 'i64', []string{} }
		'int' { 'i32', []string{} }
		'short' { 'i16', []string{} }
		'byte' { 'i8', []string{} }
		'unsignedLong' { 'u64', []string{} }
		'unsignedInt' { 'u32', []string{} }
		'unsignedShort' { 'u16', []string{} }
		'unsignedByte' { 'u8', []string{} }
		'nonNegativeInteger' { 'int', ['[min 0]'] }
		'positiveInteger' { 'int', ['[min 1]'] }
		'nonPositiveInteger' { 'int', ['[max 0]'] }
		'negativeInteger' { 'int', ['[max -1]'] }
		'float' { 'f32', []string{} }
		'double' { 'float', []string{} }
		'date' { 'date', []string{} }
		'dateTime' { 'datetime', []string{} }
		// cx-private#1876: xs:time is the `time` kind (an xs:time's optional
		// zone has no CX form; a zoned value fails the kind's check).
		'time' { 'time', []string{} }
		'base64Binary' { 'bytes', []string{} }
		'anySimpleType' { 'scalar', []string{} }
		'duration', 'gYear', 'gYearMonth', 'gMonth', 'gMonthDay', 'gDay', 'NMTOKENS', 'IDREFS',
		'ENTITIES', 'NOTATION' {
			ctx.note('xs:${local} has no CX kind — read as string')
			'string', []string{}
		}
		else { none }
	}
}

// simple_type answers (kind, clauses) for a type reference or an inline
// xs:simpleType element (rule X5).
fn (mut ctx XsdCtx) simple_type_ref(ref string) (string, []string) {
	if ref == '' {
		return 'string', []string{}
	}
	if k, cl := ctx.xsd_builtin(ref) {
		return k, cl
	}
	nm := xsd_strip_prefix(ref)
	st := ctx.stypes[nm] or {
		ctx.note('type ${ref} is not declared in this document — read as any')
		return 'any', []string{}
	}
	if ctx.visiting[nm] {
		ctx.note('simple type ${nm} refers to itself — read as string')
		return 'string', []string{}
	}
	ctx.visiting[nm] = true
	k, cl := ctx.simple_type_el(st)
	ctx.visiting.delete(nm)
	return k, cl
}

fn (mut ctx XsdCtx) simple_type_el(st Element) (string, []string) {
	for n in st.items {
		if !n.is_element() {
			continue
		}
		e := n.element()
		match xsd_local(ctx, e) {
			'restriction' {
				mut base_kind, base_cl := ctx.simple_type_ref(xsd_attr(e, 'base'))
				for c in e.items {
					if c.is_element() && xsd_local(ctx, c.element()) == 'simpleType' {
						base_kind, _ = ctx.simple_type_el(*c.element())
					}
				}
				mut cl := base_cl.clone()
				mut enums := []string{}
				mut mn := ''
				mut mx := ''
				mut lmin := ''
				mut lmax := ''
				for c in e.items {
					if !c.is_element() {
						continue
					}
					f := c.element()
					v := xsd_attr(f, 'value')
					match xsd_local(ctx, f) {
						'enumeration' { enums << v }
						'pattern' {
							if v.contains('\\i') || v.contains('\\c') || v.contains('-[') {
								ctx.note('pattern ${v} uses XSD-only regex syntax (\\i, \\c or class subtraction) — not carried')
							} else {
								cl << '[pattern ${xsd_quote(v)}]'
							}
						}
						'minInclusive' { mn = v }
						'maxInclusive' { mx = v }
						'minExclusive' {
							if base_kind in xsd_int_kinds {
								mn = (v.i64() + 1).str()
							} else {
								ctx.note('minExclusive on ${base_kind} — not carried (CX ranges are inclusive)')
							}
						}
						'maxExclusive' {
							if base_kind in xsd_int_kinds {
								mx = (v.i64() - 1).str()
							} else {
								ctx.note('maxExclusive on ${base_kind} — not carried (CX ranges are inclusive)')
							}
						}
						'length' {
							lmin = v
							lmax = v
						}
						'minLength' { lmin = v }
						'maxLength' { lmax = v }
						'whiteSpace', 'annotation' {}
						'totalDigits', 'fractionDigits' {
							ctx.note('xs:${xsd_local(ctx, f)} — not carried')
						}
						else {}
					}
				}
				if mn != '' || mx != '' {
					cl = cl.filter(!it.starts_with('[min ') && !it.starts_with('[max '))
					if mn != '' {
						cl << '[min ${mn}]'
					}
					if mx != '' {
						cl << '[max ${mx}]'
					}
				}
				if lmin != '' || lmax != '' {
					if lmin != '' {
						cl << '[min-length ${lmin}]'
					}
					if lmax != '' {
						cl << '[max-length ${lmax}]'
					}
				}
				if enums.len > 0 {
					spelled := enums.map(xsd_member(it, base_kind))
					cl << '[enum ${spelled.join(' ')}]'
				}
				return base_kind, cl
			}
			'union' {
				mut ms := []string{}
				for t in xsd_attr(e, 'memberTypes').split(' ') {
					if t.trim_space() == '' {
						continue
					}
					k, _ := ctx.simple_type_ref(t.trim_space())
					if k !in ms {
						ms << k
					}
				}
				for c in e.items {
					if c.is_element() && xsd_local(ctx, c.element()) == 'simpleType' {
						k, _ := ctx.simple_type_el(*c.element())
						if k !in ms {
							ms << k
						}
					}
				}
				ms.sort()
				if ms.len == 1 {
					return ms[0], []string{}
				}
				return '[or ${ms.join(' ')}]', []string{}
			}
			'list' {
				ctx.note('xs:list (a whitespace-separated value) — read as string')
				return 'string', []string{}
			}
			else {}
		}
	}
	return 'string', []string{}
}

const xsd_int_kinds = ['int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'bigint']

fn xsd_member(v string, kind string) string {
	if kind in xsd_int_kinds || kind in ['float', 'f32', 'decimal'] {
		return v
	}
	return infer_spell_member(v)
}

fn xsd_quote(v string) string {
	if v.contains("'") {
		return '"' + v + '"'
	}
	return "'" + v + "'"
}

// emit_element declares element `nm` (rules X1-X3): its type is the inline
// complex/simple type, the named type=, or anyType when neither is written.
fn (mut ctx XsdCtx) emit_element(nm string, el Element) {
	if nm in ctx.out || ctx.visiting['elem:' + nm] {
		return
	}
	ctx.visiting['elem:' + nm] = true
	defer {
		ctx.visiting.delete('elem:' + nm)
	}
	if xsd_attr(el, 'substitutionGroup') != '' || xsd_attr(el, 'abstract') == 'true' {
		ctx.note('element ${nm}: substitution groups / abstract elements are not carried')
	}
	if xsd_attr(el, 'nillable') == 'true' {
		ctx.note('element ${nm}: nillable is not carried')
	}
	for n in el.items {
		if !n.is_element() {
			continue
		}
		c := n.element()
		match xsd_local(ctx, c) {
			'complexType' {
				ctx.emit_complex(nm, *c)
				return
			}
			'simpleType' {
				k, cl := ctx.simple_type_el(*c)
				ctx.put(nm, xsd_simple_decl(nm, k, cl))
				return
			}
			'key', 'keyref', 'unique' {
				ctx.note('element ${nm}: identity constraint xs:${xsd_local(ctx, c)} is not carried')
			}
			else {}
		}
	}
	t := xsd_attr(el, 'type')
	if t == '' {
		ctx.note('element ${nm} declares no type (anyType) — its content is unconstrained')
		ctx.open = true
		ctx.put(nm, '[${nm}]')
		return
	}
	if _, _ := ctx.xsd_builtin(t) {
		k, cl := ctx.simple_type_ref(t)
		ctx.put(nm, xsd_simple_decl(nm, k, cl))
		return
	}
	tn := xsd_strip_prefix(t)
	if ct := ctx.ctypes[tn] {
		ctx.emit_complex(nm, ct)
		return
	}
	k, cl := ctx.simple_type_ref(t)
	ctx.put(nm, xsd_simple_decl(nm, k, cl))
}

fn xsd_simple_decl(nm string, kind string, cl []string) string {
	c := if cl.len > 0 { ' ' + cl.join(' ') } else { '' }
	return '[type ${nm}::${kind}${c}]'
}

fn (mut ctx XsdCtx) put(nm string, decl string) {
	if old := ctx.out[nm] {
		if old != decl {
			ctx.note('element ${nm} is declared with two different types — the first is kept')
		}
		return
	}
	ctx.out[nm] = decl
	ctx.out_ord << nm
}

struct XsdComplex {
mut:
	attrs  map[string]string
	elems  []string
	cards  map[string]XsdCard
	body   string
	strict bool
	kids   []XsdKid
}

struct XsdKid {
	name string
	el   Element
	ref  bool
}

// emit_complex declares element `nm` with complex type `ct` (rules X2, X3,
// X6-X8).
fn (mut ctx XsdCtx) emit_complex(nm string, ct Element) {
	mut cx_ := XsdComplex{}
	ctx.collect_complex(ct, mut cx_)
	mut parts := []string{}
	mut an := cx_.attrs.keys()
	an.sort()
	for a in an {
		parts << ' ' + cx_.attrs[a]
	}
	for e in cx_.elems {
		cd := cx_.cards[e] or { XsdCard{1, 1} }
		mx := if cd.max < 0 { '*' } else { cd.max.str() }
		parts << ' [elem ${e} [card "${cd.min}..${mx}"]]'
	}
	if cx_.body != '' {
		parts << ' [body ${cx_.body} [req]]'
	}
	if cx_.strict && cx_.elems.len > 1 {
		parts << ' [check ordering=strict]'
	}
	decl := if parts.len == 0 { '[${nm}]' } else { '[${nm}\n' + parts.join('\n') + ']' }
	ctx.put(nm, decl)
	for k in cx_.kids {
		if k.ref {
			if g := ctx.elements[k.name] {
				ctx.emit_element(k.name, g)
			} else {
				ctx.note('xs:element ref=${k.name} names no global element')
			}
		} else {
			ctx.emit_element(k.name, k.el)
		}
	}
}

fn (mut ctx XsdCtx) collect_complex(ct Element, mut out XsdComplex) {
	if xsd_attr(ct, 'mixed') == 'true' {
		ctx.note('mixed content (${xsd_attr(ct, 'name')}) — text between children is not described')
		ctx.open = true
	}
	for n in ct.items {
		if !n.is_element() {
			continue
		}
		c := n.element()
		match xsd_local(ctx, c) {
			'sequence', 'choice', 'all' {
				only := ct.items.filter(it.is_element() && xsd_local(ctx, it.element()) in ['sequence', 'choice', 'all', 'group']).len == 1
				out.strict = only && xsd_local(ctx, c) == 'sequence' && !xsd_has_nested_group(ctx, *c)
				ctx.collect_particles(*c, 1, 1, false, mut out)
			}
			'group' {
				ctx.collect_group_ref(*c, 1, 1, false, mut out)
			}
			'attribute' {
				ctx.collect_attr(*c, mut out)
			}
			'attributeGroup' {
				ctx.collect_agroup(*c, mut out)
			}
			'anyAttribute' {
				ctx.note('xs:anyAttribute — attributes beyond the declared ones are admitted')
				ctx.open = true
			}
			'simpleContent' {
				for d in c.items {
					if !d.is_element() {
						continue
					}
					x := d.element()
					lx := xsd_local(ctx, x)
					if lx == 'extension' || lx == 'restriction' {
						k, cl := ctx.simple_type_ref(xsd_attr(x, 'base'))
						out.body = if cl.len > 0 { '${k} ${cl.join(' ')}' } else { k }
						ctx.collect_complex(*x, mut out)
					}
				}
			}
			'complexContent' {
				for d in c.items {
					if !d.is_element() {
						continue
					}
					x := d.element()
					lx := xsd_local(ctx, x)
					if lx == 'extension' {
						base := xsd_strip_prefix(xsd_attr(x, 'base'))
						if bt := ctx.ctypes[base] {
							if !ctx.visiting['ct:' + base] {
								ctx.visiting['ct:' + base] = true
								ctx.collect_complex(bt, mut out)
								ctx.visiting.delete('ct:' + base)
							}
						} else if xsd_strip_prefix(xsd_attr(x, 'base')) != 'anyType' {
							ctx.note('complexContent base ${base} is not declared in this document')
						}
						ctx.collect_complex(*x, mut out)
						out.strict = false
					} else if lx == 'restriction' {
						ctx.note('complexContent restriction (${xsd_attr(x, 'base')}) — the restricting content model is read on its own')
						ctx.collect_complex(*x, mut out)
					}
				}
			}
			'annotation' {}
			else {}
		}
	}
}

fn xsd_has_nested_group(ctx XsdCtx, e Element) bool {
	for n in e.items {
		if n.is_element() && xsd_local(ctx, n.element()) in ['sequence', 'choice', 'all', 'group', 'any'] {
			return true
		}
	}
	return false
}

fn xsd_occurs(e &Element, name string) int {
	v := xsd_attr(e, name)
	if v == '' {
		return 1
	}
	if v == 'unbounded' {
		return -1
	}
	return v.int()
}

fn xsd_mul(a int, b int) int {
	if a < 0 || b < 0 {
		return -1
	}
	return a * b
}

// collect_particles walks a sequence / choice / all (rule X2): each child
// element's card is its own occurs times its groups'; under a choice every
// alternative's minimum is 0 (the exclusivity is not carried).
fn (mut ctx XsdCtx) collect_particles(g Element, gmin int, gmax int, in_choice bool, mut out XsdComplex) {
	lg := xsd_local(ctx, g)
	choice := in_choice || lg == 'choice'
	mn := xsd_occurs(g, 'minOccurs') * gmin
	mx := xsd_mul(xsd_occurs(g, 'maxOccurs'), gmax)
	if lg == 'choice' {
		ctx.note('xs:choice — each alternative is optional; that exactly one is chosen is not carried')
	}
	for n in g.items {
		if !n.is_element() {
			continue
		}
		c := n.element()
		match xsd_local(ctx, c) {
			'element' {
				ref := xsd_attr(c, 'ref')
				name := if ref != '' { xsd_strip_prefix(ref) } else { xsd_attr(c, 'name') }
				if name == '' {
					continue
				}
				emin := if choice { 0 } else { xsd_occurs(c, 'minOccurs') * mn }
				emax := xsd_mul(xsd_occurs(c, 'maxOccurs'), mx)
				if name in out.cards {
					mut cd := out.cards[name] or { XsdCard{} }
					cd.min += emin
					cd.max = if cd.max < 0 || emax < 0 { -1 } else { cd.max + emax }
					out.cards[name] = cd
					out.strict = false
				} else {
					out.cards[name] = XsdCard{emin, emax}
					out.elems << name
				}
				out.kids << XsdKid{
					name: name
					el:   *c
					ref:  ref != ''
				}
			}
			'sequence', 'choice', 'all' {
				ctx.collect_particles(*c, if choice { 0 } else { mn }, mx, choice, mut out)
			}
			'group' {
				ctx.collect_group_ref(*c, if choice { 0 } else { mn }, mx, choice, mut out)
			}
			'any' {
				ctx.note('xs:any — elements beyond the declared ones are admitted')
				ctx.open = true
			}
			else {}
		}
	}
}

fn (mut ctx XsdCtx) collect_group_ref(c Element, gmin int, gmax int, in_choice bool, mut out XsdComplex) {
	ref := xsd_strip_prefix(xsd_attr(c, 'ref'))
	g := ctx.groups[ref] or {
		ctx.note('xs:group ref=${ref} names no group')
		return
	}
	if ctx.visiting['grp:' + ref] {
		return
	}
	ctx.visiting['grp:' + ref] = true
	defer {
		ctx.visiting.delete('grp:' + ref)
	}
	mn := xsd_occurs(c, 'minOccurs') * gmin
	mx := xsd_mul(xsd_occurs(c, 'maxOccurs'), gmax)
	for n in g.items {
		if n.is_element() && xsd_local(ctx, n.element()) in ['sequence', 'choice', 'all'] {
			ctx.collect_particles(*n.element(), mn, mx, in_choice, mut out)
		}
	}
}

// collect_attr declares one attribute (rule X3).
fn (mut ctx XsdCtx) collect_attr(a Element, mut out XsdComplex) {
	mut el := a
	ref := xsd_attr(a, 'ref')
	mut name := xsd_attr(a, 'name')
	if ref != '' {
		name = xsd_strip_prefix(ref)
		if name.starts_with('xml:') || ref.starts_with('xml:') {
			name = ref
		}
		ctx.note('xs:attribute ref=${ref} — read as a string attribute ${name}')
		out.attrs[name] = '[attr ${name}::string [opt]]'
		return
	}
	if name == '' || xsd_attr(a, 'use') == 'prohibited' {
		return
	}
	mut kind := ''
	mut cl := []string{}
	for n in el.items {
		if n.is_element() && xsd_local(ctx, n.element()) == 'simpleType' {
			kind, cl = ctx.simple_type_el(*n.element())
		}
	}
	if kind == '' {
		kind, cl = ctx.simple_type_ref(xsd_attr(a, 'type'))
	}
	if kind.starts_with('[') && !kind.starts_with('[or') {
		kind = 'string'
	}
	fixed := xsd_attr(a, 'fixed')
	def := xsd_attr(a, 'default')
	if fixed != '' {
		cl << '[enum ${xsd_member(fixed, kind)}]'
		cl << '[default ${xsd_member(fixed, kind)}]'
	} else if def != '' {
		cl << '[default ${xsd_member(def, kind)}]'
	}
	req := if xsd_attr(a, 'use') == 'required' { '[req]' } else { '[opt]' }
	c := if cl.len > 0 { ' ' + cl.join(' ') } else { '' }
	out.attrs[name] = '[attr ${name}::${kind}${c} ${req}]'
}

fn (mut ctx XsdCtx) collect_agroup(c Element, mut out XsdComplex) {
	ref := xsd_strip_prefix(xsd_attr(c, 'ref'))
	g := ctx.agroups[ref] or {
		ctx.note('xs:attributeGroup ref=${ref} names no attribute group')
		return
	}
	if ctx.visiting['ag:' + ref] {
		return
	}
	ctx.visiting['ag:' + ref] = true
	defer {
		ctx.visiting.delete('ag:' + ref)
	}
	for n in g.items {
		if !n.is_element() {
			continue
		}
		e := n.element()
		match xsd_local(ctx, e) {
			'attribute' { ctx.collect_attr(*e, mut out) }
			'attributeGroup' { ctx.collect_agroup(*e, mut out) }
			'anyAttribute' {
				ctx.note('xs:anyAttribute — attributes beyond the declared ones are admitted')
				ctx.open = true
			}
			else {}
		}
	}
}

// schema_from_xsd_text reads XSD source text (the xml codec) and converts it.
pub fn schema_from_xsd_text(src string, opts SchemaXsdOpts) !string {
	c := codec_lookup('xml') or { return error('schema from-xsd: no xml codec') }
	pf := c.parse or { return error('schema from-xsd: the xml codec has no parser') }
	res := pf(src)!
	doc := res.single or { return error('schema from-xsd: a multi-document input') }
	for n in doc.elements {
		if n.is_element() {
			return schema_from_xsd(n, opts)
		}
	}
	return error('schema from-xsd: the input has no root element')
}
