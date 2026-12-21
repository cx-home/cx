module cx

// Contract-evolution classifier for XAP feature documents (#1182,
// RULED: AD-2, ledger/rulings_2026_09_01_adoption_campaign.md).
//
// WHY THIS EXISTS. The asymmetry the report names is real and
// one-directional: a `*.cxs` schema CANNOT ship a reinterpretation — SEA-1
// wired `cx schema compat` into publish and it refuses — while a
// `.feature.cxd` contract can ship anything at all. And the contract is the
// load-bearing artifact: consumers compose against it, not against the
// schema. So the one party who can still fix a reinterpretation (the
// publisher) is the one party who currently learns nothing.
//
// Consumer-side detection was refused as the whole answer (AD-2(b)): the
// composer's re-pin diff is real, but it fires after publication, only for
// utterance rebinding, and only for consumers who re-pin. Warn-never-refuse
// was refused too (AD-2(c)): every other gate on this path is fail-closed,
// and teaching adopters that the contract is the soft half is the opposite
// of true.
//
// WHY IT IS DECIDABLE. The same property that made SEA-1 possible — the
// contract vocabulary is CLOSED. feature.cxs fixes the members and the
// enums: a verb is (name, effect, scope, consequence, [intent], reads,
// writes); a field is (name, type, repeats); a key is (name, via); a rule is
// (name, kind, guardian, verb, when, after, requires). Every change to a
// closed vocabulary lands in one of three classes.
//
// THE CLASS TABLE (AD-2(a)):
//
//   additive        a noun / field / verb / rule / key that did not exist.
//                   Publishes silently — a consumer composing against the
//                   old contract is unaffected by a member it never named.
//
//   narrowing       `consequence` RAISED (none < reversible < irreversible),
//                   `scope` NARROWED (shared -> local), a rule TIGHTENED
//                   (guardian false->true, or gaining a constraint).
//                   Publishes CLASSIFIED: still honours the old contract's
//                   promises, but a consumer may now be refused where it was
//                   not, so the publisher is told what they did.
//
//   reinterpreting  a removal, a field TYPE change (including `repeats`,
//                   because cardinality is part of a type), a `[key]` whose
//                   `via=` moved, a verb whose `[intent]` parameter list
//                   changed, or a declared rename. REFUSES the publish with
//                   CXER4892 naming the missing rule per change, unless an
//                   authored `[contract-lineage]` claim covers the exact
//                   old->new pair.
//
// ON RENAMES: declared, never guessed — the SEA-1 discipline. An undeclared
// rename is indistinguishable from a removal plus an addition, and guessing
// would silently re-point a consumer's binding at a member that merely
// resembles the old one. `--rename=verb/OLD=NEW` makes the claim explicit;
// it is still REINTERPRETING (a rename moves every reference), it is just
// classified as a rename rather than reported as two unrelated changes.
//
// ONE DISCREPANCY WITH THE RULING'S PROSE, recorded rather than papered
// over: AD-2's narrowing list names "`[req]` added". `[req]` is a
// SCHEMA-side marker in feature.cxs (`[attr name::string [req]]`) — a
// `.feature.cxd` carries no `[req]` member, so there is nothing to detect.
// Classified here is what the real vocabulary can express. If a required-ness
// marker is later added to the contract vocabulary, it belongs in the
// narrowing class exactly as the ruling says.

pub struct FeatureCompatOpts {
pub:
	renames map[string]string // 'KIND/OLD' -> 'NEW'  (KIND: verb|noun|rule|key|field)
}

pub struct FeatureChange {
pub:
	class  string // additive | narrowing | rename | remove | reinterpret
	kind   string // verb | noun | field | rule | key | feature
	member string // qualified member name
	detail string // what changed
	prompt string // refusal classes only: the rule that is missing
}

pub struct FeatureCompatReport {
pub mut:
	from_addr string
	to_addr   string
	feature   string
	verdict   string // identical | additive | narrowing | refused
	changes   []FeatureChange
}

// feature_compat_refusal_class reports whether a class stops the publish.
fn feature_compat_refusal_class(class string) bool {
	return class in ['remove', 'reinterpret', 'rename']
}

// consequence_rank / scope_rank order the two graded enums so "raised" and
// "narrowed" are comparisons rather than special cases.
fn consequence_rank(v string) int {
	return match v {
		'none' { 0 }
		'reversible' { 1 }
		'irreversible' { 2 }
		else { 0 } // the schema default
	}
}

fn scope_rank(v string) int {
	return match v {
		'shared' { 1 }
		'local' { 0 }
		else { 0 } // the schema default
	}
}

struct FcVerb {
	name        string
	effect      string
	scope       string
	consequence string
	intent      string // canonical text of [intent], the parameter list included
}

struct FcField {
	name    string
	typ     string
	repeats string
}

struct FcRule {
	name     string
	kind     string
	guardian string
	verb     string
	when     string
	after    string
	requires string
}

struct FcContract {
mut:
	feature string
	verbs   map[string]FcVerb
	nouns   map[string]map[string]FcField // noun -> field name -> field
	rules   map[string]FcRule
	keys    map[string]string // key name -> via
}

fn fc_attr(e Element, name string) string {
	for a in e.attrs {
		if a.name == name {
			return a.value.str()
		}
	}
	return ''
}

fn fc_child(e Element, name string) ?Element {
	for it in e.items {
		if it.is_element() && it.element_head().name == name {
			return *it.element()
		}
	}
	return none
}

fn fc_children(e Element, name string) []Element {
	mut out := []Element{}
	for it in e.items {
		if it.is_element() && it.element_head().name == name {
			out << *it.element()
		}
	}
	return out
}

// fc_load reads a `[feature …]` document into the closed-vocabulary view the
// classifier compares. Anything outside that vocabulary is deliberately not
// read: a classifier that guessed at open-mode extensions would refuse or
// admit on evidence the ruling never closed over.
fn fc_load(text string) !FcContract {
	doc := parse(text) or { return error('feature document does not parse: ${err}') }
	mut root := ?Element(none)
	for n in doc.elements {
		if n.is_element() && n.element_head().name == 'feature' {
			root = *n.element()
			break
		}
	}
	f := root or { return error('not a [feature …] document') }
	mut c := FcContract{
		feature: fc_attr(f, 'name')
		verbs:   map[string]FcVerb{}
		nouns:   map[string]map[string]FcField{}
		rules:   map[string]FcRule{}
		keys:    map[string]string{}
	}
	if vs := fc_child(f, 'verbs') {
		for v in fc_children(vs, 'verb') {
			mut intent := ''
			if ie := fc_child(v, 'intent') {
				intent = cx_text_canonical(emit_cx_compact(Document{ elements: [mk_element(ie)] })) or { emit_cx_compact(Document{ elements: [mk_element(ie)] }) }
			}
			c.verbs[fc_attr(v, 'name')] = FcVerb{
				name:        fc_attr(v, 'name')
				effect:      fc_attr(v, 'effect')
				scope:       fc_attr(v, 'scope')
				consequence: fc_attr(v, 'consequence')
				intent:      intent
			}
		}
	}
	if ns := fc_child(f, 'nouns') {
		for n in fc_children(ns, 'noun') {
			nname := fc_attr(n, 'name')
			mut fields := map[string]FcField{}
			for fe in fc_children(n, 'field') {
				fields[fc_attr(fe, 'name')] = FcField{
					name:    fc_attr(fe, 'name')
					typ:     fc_attr(fe, 'type')
					repeats: fc_attr(fe, 'repeats')
				}
			}
			c.nouns[nname] = fields.clone()
		}
	}
	if rs := fc_child(f, 'rules') {
		for r in fc_children(rs, 'rule') {
			c.rules[fc_attr(r, 'name')] = FcRule{
				name:     fc_attr(r, 'name')
				kind:     fc_attr(r, 'kind')
				guardian: fc_attr(r, 'guardian')
				verb:     fc_attr(r, 'verb')
				when:     fc_attr(r, 'when')
				after:    fc_attr(r, 'after')
				requires: fc_attr(r, 'requires')
			}
		}
	}
	if ks := fc_child(f, 'keys') {
		for k in fc_children(ks, 'key') {
			c.keys[fc_attr(k, 'name')] = fc_attr(k, 'via')
		}
	}
	return c
}

// feature_compat classifies old->new over the closed contract vocabulary.
pub fn feature_compat(old_text string, new_text string, opts FeatureCompatOpts) !FeatureCompatReport {
	old_c := fc_load(old_text)!
	new_c := fc_load(new_text)!
	old_hash := cx_text_hash(old_text) or { return error('old contract does not hash: ${err}') }
	new_hash := cx_text_hash(new_text) or { return error('new contract does not hash: ${err}') }
	mut rep := FeatureCompatReport{
		from_addr: old_hash
		to_addr:   new_hash
		feature:   new_c.feature
	}
	if rep.from_addr == rep.to_addr {
		rep.verdict = 'identical'
		return rep
	}
	mut ch := []FeatureChange{}
	fc_diff_verbs(old_c, new_c, opts, mut ch)
	fc_diff_nouns(old_c, new_c, opts, mut ch)
	fc_diff_rules(old_c, new_c, opts, mut ch)
	fc_diff_keys(old_c, new_c, opts, mut ch)
	rep.changes = ch
	mut refused := false
	mut narrowing := false
	for c in ch {
		if feature_compat_refusal_class(c.class) {
			refused = true
		} else if c.class == 'narrowing' {
			narrowing = true
		}
	}
	rep.verdict = if refused {
		'refused'
	} else if narrowing {
		'narrowing'
	} else if ch.len > 0 {
		'additive'
	} else {
		// The documents differ in bytes but in nothing the contract
		// vocabulary names — a summary reworded, whitespace, an open-mode
		// extension. That is not a contract change.
		'identical'
	}
	return rep
}

fn fc_renamed(opts FeatureCompatOpts, kind string, old_name string) string {
	return opts.renames['${kind}/${old_name}'] or { '' }
}

fn fc_sorted(m_keys []string) []string {
	mut ks := m_keys.clone()
	ks.sort()
	return ks
}

fn fc_diff_verbs(o FcContract, n FcContract, opts FeatureCompatOpts, mut ch []FeatureChange) {
	for name in fc_sorted(o.verbs.keys()) {
		ov := o.verbs[name]
		if to := opts.renames['verb/${name}'] {
			ch << FeatureChange{
				class:  'rename'
				kind:   'verb'
				member: name
				detail: 'verb renamed: ${name} -> ${to}'
				prompt: 'a rename moves every reference a consumer holds — author a [contract-lineage] claim carrying the ${name} -> ${to} pair'
			}
			continue
		}
		nv := n.verbs[name] or {
			ch << FeatureChange{
				class:  'remove'
				kind:   'verb'
				member: name
				detail: 'verb removed: ${name}'
				prompt: 'a consumer composing against this contract can still name `${name}` — author a [contract-lineage] claim, or keep the verb and withdraw it with [not-offered why=…]'
			}
			continue
		}
		if ov.intent != nv.intent {
			ch << FeatureChange{
				class:  'reinterpret'
				kind:   'verb'
				member: name
				detail: 'intent changed: ${ov.intent} -> ${nv.intent}'
				prompt: 'the [intent] parameter list is what a caller utters — changing it re-points every existing utterance; author a [contract-lineage] claim'
			}
		}
		if ov.effect != nv.effect {
			ch << FeatureChange{
				class:  'reinterpret'
				kind:   'verb'
				member: name
				detail: 'effect changed: ${ov.effect} -> ${nv.effect}'
				prompt: 'effect decides which surface may offer the verb at all — author a [contract-lineage] claim'
			}
		}
		if consequence_rank(nv.consequence) > consequence_rank(ov.consequence) {
			ch << FeatureChange{
				class:  'narrowing'
				kind:   'verb'
				member: name
				detail: 'consequence raised: ${ov.consequence} -> ${nv.consequence}'
			}
		} else if consequence_rank(nv.consequence) < consequence_rank(ov.consequence) {
			ch << FeatureChange{
				class:  'reinterpret'
				kind:   'verb'
				member: name
				detail: 'consequence LOWERED: ${ov.consequence} -> ${nv.consequence}'
				prompt: 'lowering consequence tells consumers an action is safer than the contract promised — author a [contract-lineage] claim'
			}
		}
		if scope_rank(nv.scope) < scope_rank(ov.scope) {
			ch << FeatureChange{
				class:  'narrowing'
				kind:   'verb'
				member: name
				detail: 'scope narrowed: ${ov.scope} -> ${nv.scope}'
			}
		}
	}
	for name in fc_sorted(n.verbs.keys()) {
		if name in o.verbs {
			continue
		}
		if fc_is_rename_target(opts, 'verb', name) {
			continue
		}
		ch << FeatureChange{
			class:  'additive'
			kind:   'verb'
			member: name
			detail: 'verb added: ${name}'
		}
	}
}

fn fc_is_rename_target(opts FeatureCompatOpts, kind string, name string) bool {
	for k, v in opts.renames {
		if k.starts_with('${kind}/') && v == name {
			return true
		}
	}
	return false
}

fn fc_diff_nouns(o FcContract, n FcContract, opts FeatureCompatOpts, mut ch []FeatureChange) {
	for nn in fc_sorted(o.nouns.keys()) {
		of := o.nouns[nn].clone()
		nf := (n.nouns[nn] or {
			ch << FeatureChange{
				class:  'remove'
				kind:   'noun'
				member: nn
				detail: 'noun removed: ${nn}'
				prompt: 'a consumer reads this noun — author a [contract-lineage] claim'
			}
			continue
		}).clone()
		for fname in fc_sorted(of.keys()) {
			ofld := of[fname]
			if to := opts.renames['field/${nn}.${fname}'] {
				ch << FeatureChange{
					class:  'rename'
					kind:   'field'
					member: '${nn}.${fname}'
					detail: 'field renamed: ${nn}.${fname} -> ${nn}.${to}'
					prompt: 'author a [contract-lineage] claim carrying the ${fname} -> ${to} pair'
				}
				continue
			}
			nfld := nf[fname] or {
				ch << FeatureChange{
					class:  'remove'
					kind:   'field'
					member: '${nn}.${fname}'
					detail: 'field removed: ${nn}.${fname}'
					prompt: 'a consumer reads this field, and a [key] may register onto it — author a [contract-lineage] claim'
				}
				continue
			}
			if ofld.typ != nfld.typ {
				ch << FeatureChange{
					class:  'reinterpret'
					kind:   'field'
					member: '${nn}.${fname}'
					detail: 'field type changed: ${ofld.typ} -> ${nfld.typ}'
					prompt: 'the values a consumer already stored were written under the old type — author a [contract-lineage] claim'
				}
			}
			// `repeats` is part of the TYPE: one value and many values are
			// different shapes to every reader, and a key registering onto a
			// repeating field means something else entirely.
			if ofld.repeats != nfld.repeats {
				ch << FeatureChange{
					class:  'reinterpret'
					kind:   'field'
					member: '${nn}.${fname}'
					detail: 'field cardinality changed: repeats=${ofld.repeats} -> repeats=${nfld.repeats}'
					prompt: 'cardinality is part of the type — one value and many are different shapes; author a [contract-lineage] claim'
				}
			}
		}
		for fname in fc_sorted(nf.keys()) {
			if fname in of {
				continue
			}
			if fc_is_rename_target(opts, 'field', '${nn}.${fname}') {
				continue
			}
			ch << FeatureChange{
				class:  'additive'
				kind:   'field'
				member: '${nn}.${fname}'
				detail: 'field added: ${nn}.${fname}'
			}
		}
	}
	for nn in fc_sorted(n.nouns.keys()) {
		if nn in o.nouns {
			continue
		}
		ch << FeatureChange{
			class:  'additive'
			kind:   'noun'
			member: nn
			detail: 'noun added: ${nn}'
		}
	}
}

fn fc_diff_rules(o FcContract, n FcContract, opts FeatureCompatOpts, mut ch []FeatureChange) {
	for name in fc_sorted(o.rules.keys()) {
		orl := o.rules[name]
		nrl := n.rules[name] or {
			ch << FeatureChange{
				class:  'remove'
				kind:   'rule'
				member: name
				detail: 'rule removed: ${name}'
				prompt: 'a removed rule LOOSENS the contract — a consumer trusted it to hold; author a [contract-lineage] claim'
			}
			continue
		}
		if orl.kind != nrl.kind {
			ch << FeatureChange{
				class:  'reinterpret'
				kind:   'rule'
				member: name
				detail: 'rule kind changed: ${orl.kind} -> ${nrl.kind}'
				prompt: 'a rule of a different kind constrains something else — author a [contract-lineage] claim'
			}
		}
		if orl.guardian != 'true' && nrl.guardian == 'true' {
			ch << FeatureChange{
				class:  'narrowing'
				kind:   'rule'
				member: name
				detail: 'rule promoted to guardian: ${name}'
			}
		}
		for f, label in {
			'when':     nrl.when
			'after':    nrl.after
			'requires': nrl.requires
		} {
			was := match f {
				'when' { orl.when }
				'after' { orl.after }
				else { orl.requires }
			}
			if was == '' && label != '' {
				ch << FeatureChange{
					class:  'narrowing'
					kind:   'rule'
					member: name
					detail: 'rule tightened: ${f}=${label} added'
				}
			} else if was != '' && label == '' {
				ch << FeatureChange{
					class:  'reinterpret'
					kind:   'rule'
					member: name
					detail: 'rule loosened: ${f}=${was} dropped'
					prompt: 'dropping a constraint changes what the rule promises — author a [contract-lineage] claim'
				}
			}
		}
	}
	for name in fc_sorted(n.rules.keys()) {
		if name in o.rules {
			continue
		}
		ch << FeatureChange{
			class:  'additive'
			kind:   'rule'
			member: name
			detail: 'rule added: ${name}'
		}
	}
}

fn fc_diff_keys(o FcContract, n FcContract, opts FeatureCompatOpts, mut ch []FeatureChange) {
	for name in fc_sorted(o.keys.keys()) {
		ovia := o.keys[name]
		nvia := n.keys[name] or {
			ch << FeatureChange{
				class:  'remove'
				kind:   'key'
				member: name
				detail: 'key registration removed: ${name}'
				prompt: 'other features join on this ruler — dropping the registration silently unjoins them; author a [contract-lineage] claim'
			}
			continue
		}
		if ovia != nvia {
			ch << FeatureChange{
				class:  'reinterpret'
				kind:   'key'
				member: name
				detail: 'key via moved: ${name} via=${ovia} -> via=${nvia}'
				prompt: 'the ruler now reads a different field, so rows that used to join no longer do — author a [contract-lineage] claim'
			}
		}
	}
	for name in fc_sorted(n.keys.keys()) {
		if name in o.keys {
			continue
		}
		ch << FeatureChange{
			class:  'additive'
			kind:   'key'
			member: name
			detail: 'key registration added: ${name}'
		}
	}
}

// feature_compat_report_text renders the classification deterministically.
pub fn feature_compat_report_text(rep FeatureCompatReport) string {
	mut b := []string{}
	b << 'cx xap compat — feature "${rep.feature}"'
	b << '  from ${rep.from_addr}'
	b << '  to   ${rep.to_addr}'
	b << '  verdict: ${rep.verdict}'
	if rep.changes.len > 0 {
		b << ''
		for c in rep.changes {
			b << '  [${c.class}] ${c.kind} ${c.member}: ${c.detail}'
			if c.prompt != '' {
				b << '      missing rule: ${c.prompt}'
			}
		}
	}
	b << ''
	match rep.verdict {
		'identical' {
			b << 'No contract-vocabulary change.'
		}
		'additive' {
			b << 'Additive only — publishes silently.'
		}
		'narrowing' {
			b << 'Narrowing — publishes CLASSIFIED. The old contract\'s promises still'
			b << 'hold, but a consumer may now be refused where it was not.'
		}
		else {
			b << 'REINTERPRETING — the publish refuses (cx-err:CXER4892) unless an'
			b << 'authored [contract-lineage] claim covers each pair named above.'
		}
	}
	return b.join('\n') + '\n'
}
