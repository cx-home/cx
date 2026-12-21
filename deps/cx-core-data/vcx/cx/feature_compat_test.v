module cx

// The AD-2 contract classifier (#1182). Each position in the class table gets
// a positive AND a negative case, because the failure mode of a classifier is
// not a crash — it is a change landing in the WRONG class, which looks
// exactly like working software until a consumer breaks.

const fc_base = "[feature name=orders version='1' [summary 'Orders.']
 [keys [key name=order-id via=oid]]
 [nouns [noun name=order [field name=oid type=text] [field name=total type=decimal]]]
 [rules [rule name=has-total kind=validity nouns=order]]
 [verbs [verb name=place effect=act scope=shared consequence=reversible [intent [do :place [oid]]] [writes order]]]
 [requirements [requirement kind=functional as=user traces=place [want 'to order'] [so 'ordered']]]]
"

fn fc_verdict(new_text string) string {
	rep := feature_compat(fc_base, new_text, FeatureCompatOpts{}) or {
		panic('classify failed: ${err}')
	}
	return rep.verdict
}

fn fc_verdict_renamed(new_text string, renames map[string]string) string {
	rep := feature_compat(fc_base, new_text, FeatureCompatOpts{ renames: renames }) or {
		panic('classify failed: ${err}')
	}
	return rep.verdict
}

fn test_identical_contract() {
	assert fc_verdict(fc_base) == 'identical'
}

// A document can differ in BYTES without differing in the contract. A reworded
// summary is not a contract change, and classifying it as one would train
// publishers to ignore the classifier.
fn test_non_contract_text_change_is_identical() {
	changed := fc_base.replace("[summary 'Orders.']", "[summary 'Customer orders.']")
	assert changed != fc_base
	assert fc_verdict(changed) == 'identical'
}

fn test_additive_members_publish_silently() {
	field := fc_base.replace('[field name=total type=decimal]', '[field name=total type=decimal] [field name=note type=text]')
	assert fc_verdict(field) == 'additive'
	verb := fc_base.replace('[verbs ', '[verbs [verb name=cancel effect=act [intent [do :cancel [oid]]] [writes order]] ')
	assert fc_verdict(verb) == 'additive'
	key := fc_base.replace('[key name=order-id via=oid]', '[key name=order-id via=oid] [key name=sku via=total]')
	assert fc_verdict(key) == 'additive'
}

fn test_consequence_raised_is_narrowing_and_lowered_is_reinterpreting() {
	// Raising is narrowing: the old promise still holds — the caller was told
	// this was reversible and it is now MORE guarded, never less.
	raised := fc_base.replace('consequence=reversible', 'consequence=irreversible')
	assert fc_verdict(raised) == 'narrowing'
	// Lowering REINTERPRETS: it tells consumers an action is safer than the
	// contract promised, which is the direction that loses data.
	lowered := fc_base.replace('consequence=reversible', 'consequence=none')
	assert fc_verdict(lowered) == 'refused'
}

fn test_scope_narrowed_is_narrowing() {
	assert fc_verdict(fc_base.replace('scope=shared', 'scope=local')) == 'narrowing'
}

fn test_rule_tightened_is_narrowing_but_loosened_reinterprets() {
	tightened := fc_base.replace('[rule name=has-total kind=validity nouns=order]', '[rule name=has-total kind=validity nouns=order guardian=true]')
	assert fc_verdict(tightened) == 'narrowing'
	removed := fc_base.replace('[rules [rule name=has-total kind=validity nouns=order]]', '[rules [rule name=other kind=validity nouns=order]]')
	// has-total removed (refused) even though `other` was added.
	assert fc_verdict(removed) == 'refused'
}

fn test_removals_reinterpret() {
	no_field := fc_base.replace(' [field name=total type=decimal]', '')
	assert fc_verdict(no_field) == 'refused'
	no_verb := fc_base.replace('[verb name=place effect=act scope=shared consequence=reversible [intent [do :place [oid]]] [writes order]]', '[verb name=other effect=act [intent [do :other]] [writes order]]')
	assert fc_verdict(no_verb) == 'refused'
}

fn test_field_type_and_cardinality_changes_reinterpret() {
	typed := fc_base.replace('[field name=total type=decimal]', '[field name=total type=text]')
	assert fc_verdict(typed) == 'refused'
	// Cardinality IS part of the type: one value and many are different shapes
	// to every reader, and a key registering onto a repeating field means
	// something else entirely.
	repeats := fc_base.replace('[field name=total type=decimal]', '[field name=total type=decimal repeats=true]')
	assert fc_verdict(repeats) == 'refused'
}

fn test_key_via_move_reinterprets() {
	moved := fc_base.replace('[key name=order-id via=oid]', '[key name=order-id via=total]')
	assert fc_verdict(moved) == 'refused'
	rep := feature_compat(fc_base, moved, FeatureCompatOpts{}) or { panic(err) }
	mut found := false
	for c in rep.changes {
		if c.kind == 'key' && c.class == 'reinterpret' {
			assert c.prompt != '', 'a refusal class must name the missing rule'
			found = true
		}
	}
	assert found, 'the moved key must be classified: ${rep.changes}'
}

fn test_intent_parameter_list_change_reinterprets() {
	// The [intent] parameter list is what a caller utters. Changing it
	// re-points every existing utterance.
	changed := fc_base.replace('[intent [do :place [oid]]]', '[intent [do :place [oid] [total]]]')
	assert fc_verdict(changed) == 'refused'
}

// Renames are DECLARED, never guessed. Undeclared, a rename is a removal plus
// an addition and is refused as such; declared, it is still refused (a rename
// moves every reference a consumer holds) but classified as what it is, so
// the claim the publisher must author names the right pair.
fn test_rename_is_declared_not_guessed() {
	renamed := fc_base.replace('name=place', 'name=submit').replace('traces=place', 'traces=submit')
	assert fc_verdict(renamed) == 'refused'
	assert fc_verdict_renamed(renamed, { 'verb/place': 'submit' }) == 'refused'
	rep := feature_compat(fc_base, renamed, FeatureCompatOpts{ renames: { 'verb/place': 'submit' } }) or {
		panic(err)
	}
	mut classes := []string{}
	for c in rep.changes {
		classes << c.class
	}
	assert 'rename' in classes, 'a declared rename must classify as a rename, got ${classes}'
	assert 'remove' !in classes, 'a declared rename must not also report a removal: ${classes}'
}

fn test_report_text_names_the_verdict_and_the_missing_rule() {
	moved := fc_base.replace('[key name=order-id via=oid]', '[key name=order-id via=total]')
	rep := feature_compat(fc_base, moved, FeatureCompatOpts{}) or { panic(err) }
	txt := feature_compat_report_text(rep)
	assert txt.contains('verdict: refused'), txt
	assert txt.contains('missing rule:'), txt
	assert txt.contains('CXER4892'), 'the report must name the code the publish would raise: ${txt}'
}

fn test_a_non_feature_document_is_a_load_error() {
	// Asserted POSITIVELY rather than as an empty `if _ := …` body: that shape
	// reports "NO asserts" and would pass just as happily if the call started
	// succeeding, which is the vacuity this file exists to avoid elsewhere.
	mut errored := false
	feature_compat('[not-a-feature]', fc_base, FeatureCompatOpts{}) or { errored = true }
	assert errored, 'a non-feature document must not classify'
}
