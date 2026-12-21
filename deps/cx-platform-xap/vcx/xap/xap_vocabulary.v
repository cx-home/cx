module xap

import cx
import code { el_attr_str, mk_attr, mk_elem }

// xap_vocabulary.v — declared key vocabularies (xap_grammar_composition.md
// §4.14; RULED: STREAM-1; cx-private#1199, items 1-3 of #1190).
//
// §4.13 counts a key's registrations and so catches a name spelled two ways.
// It cannot catch one name meaning two things: `order-id` registered by a
// shop as its order number and by a carrier as its consignment number
// composes green, W2 agrees (both text), and the join is between unrelated
// records. Whoever publishes a key vocabulary owns interop, so a vocabulary is
// a document a publisher publishes (a kind=vocabulary package), a `[key]`
// cites it (`from=pkg:<name>[@<version>]`), and a composition handed
// vocabularies (the opt-in, `{vocabularies: …, policy: :warn|:fail}`) holds
// every registration to them. All of it is :w16.

// XapGVocabKey — one declared key: its §4.6 type and the meaning publishers
// agree on.
struct XapGVocabKey {
	typ     string
	meaning string
}

// XapGVocab — one `[vocabulary name= version=]` document, parsed.
struct XapGVocab {
mut:
	name    string
	version string
	keys    map[string]XapGVocabKey
}

// XapGCite — a parsed `from=pkg:<name>[@<version>][#<hash>]` citation. The
// `#` pin is the loader's to verify (distribution spec §6.2, CXER4888);
// compose is pure and compares the name and, when given, the version.
struct XapGCite {
	name    string
	version string
}

fn xap_gc_cite_parse(from string) !XapGCite {
	if !from.starts_with('pkg:') {
		return error('from="${from}" is not a pkg: reference — a key cites its vocabulary as pkg:<vocabulary>[@<version>][#<manifest-hash>] (§4.14 item 2)')
	}
	mut rest := from[4..]
	if i := rest.index('#') {
		rest = rest[..i]
	}
	mut name := rest
	mut version := ''
	if i := rest.index('@') {
		name = rest[..i]
		version = rest[i + 1..]
		if version == '' {
			return error('from="${from}" has an empty @version (§4.14 item 2)')
		}
	}
	if name == '' || name.contains('/') {
		return error('from="${from}" names no single-segment vocabulary (§4.14 items 1-2)')
	}
	return XapGCite{
		name:    name
		version: version
	}
}

// xap_vocab_parse validates one `[vocabulary …]` document (§4.14 item 7) —
// the check compose (CXER4873), seal (CXER4880) and the install gate
// (CXER4884) all run, so the three cannot disagree about what a valid
// vocabulary is.
fn xap_vocab_parse(e cx.Element) !XapGVocab {
	if e.name != 'vocabulary' {
		return error('a declared vocabulary is a [vocabulary …] document, not [${e.name}] (§4.14 item 1)')
	}
	name := el_attr_str(e, 'name')
	version := el_attr_str(e, 'version')
	if name == '' || version == '' {
		return error('[vocabulary] requires name= and version= (§4.14 item 7)')
	}
	if name.contains('/') {
		return error('vocabulary name "${name}" is not a single segment — qualify a publisher with "." (§4.14 item 1, §2)')
	}
	mut v := XapGVocab{
		name:    name
		version: version
	}
	for k in xap_gc_children(e, 'key') {
		kn := el_attr_str(k, 'name')
		kt := el_attr_str(k, 'type')
		if kn == '' || kt == '' {
			return error('vocabulary "${name}": every [key] requires name= and type= (§4.14 item 7)')
		}
		mut meaning := ''
		if me := xap_gc_child(k, 'meaning') {
			meaning = xap_gc_text_item(me).trim_space()
		}
		if meaning == '' {
			return error('vocabulary "${name}": key "${kn}" declares no [meaning] — the meaning is what two publishers agree on (§4.14 item 7)')
		}
		if kn in v.keys {
			return error('vocabulary "${name}": key "${kn}" is declared twice (§4.14 item 7)')
		}
		v.keys[kn] = XapGVocabKey{
			typ:     kt
			meaning: meaning
		}
	}
	if v.keys.len == 0 {
		return error('vocabulary "${name}" declares no [key] (§4.14 item 7)')
	}
	return v
}

// xap_gc_vocabs reads the `vocabularies:` option: one [vocabulary] document,
// a [vocabularies …] element carrying them, or a sequence of either.
fn xap_gc_vocabs(n cx.Node) ![]XapGVocab {
	mut out := []XapGVocab{}
	for it in xap_gc_flatten(n) {
		if !it.is_element() {
			return error('`vocabularies:` carries [vocabulary …] documents only (§4.14 item 4)')
		}
		e := it.element()
		if e.name == 'vocabularies' {
			for c in e.items {
				if c.is_element() {
					out << xap_vocab_parse(*c.element())!
				}
			}
			continue
		}
		out << xap_vocab_parse(*e)!
	}
	return out
}

// xap_gc_key_regs_by_name collects every key registration, by key name.
fn xap_gc_key_regs_by_name(feats []XapGFeature) (map[string][]XapGReg, []string) {
	mut key_regs := map[string][]XapGReg{}
	for f in feats {
		for k in f.keys {
			key_regs[k.name] << xap_gc_key_regs(f, k)
		}
	}
	mut names := key_regs.keys()
	names.sort()
	for kn in names {
		mut regs := key_regs[kn].clone()
		regs.sort(a.sort_key() < b.sort_key())
		key_regs[kn] = regs
	}
	return key_regs, names
}

// xap_gc_cite_conflicts — §4.14 item 3, always on: registrations onto one key
// name that cite a vocabulary cite the same vocabulary NAME. One conflict per
// key, naming every citation.
fn xap_gc_cite_conflicts(feats []XapGFeature) []XapGConflict {
	key_regs, names := xap_gc_key_regs_by_name(feats)
	mut out := []XapGConflict{}
	for kn in names {
		mut cited := map[string][]string{} // vocabulary name -> registrations citing it
		for r in key_regs[kn] {
			if r.from == '' {
				continue
			}
			c := xap_gc_cite_parse(r.from) or { continue }
			cited[c.name] << '${r.noun}#${r.via}'
		}
		if cited.len < 2 {
			continue
		}
		mut vn := cited.keys()
		vn.sort()
		mut parts := []string{}
		for v in vn {
			parts << '${v} (${cited[v].join(', ')})'
		}
		out << XapGConflict{
			code:   ':w16'
			at:     kn
			detail: 'key "${kn}" is cited from ${vn.len} different vocabularies: ${parts.join(' vs ')} — two citations of different vocabularies are two different rulers wearing one name (§4.14 item 3)'
		}
	}
	return out
}

// xap_gc_vocab_checks — §4.14 items 5-6, the opt-in: every registration held
// to the supplied vocabularies. Returns the :w16 conflicts and, under policy
// :warn, the :undeclared-key notes.
fn xap_gc_vocab_checks(feats []XapGFeature, o XapGOpts) ([]XapGConflict, []XapGConflict) {
	mut confs := []XapGConflict{}
	mut notes := []XapGConflict{}
	// 5e — a released key is immutable across one vocabulary's versions.
	mut by_name := map[string][]XapGVocab{}
	for v in o.vocabs {
		by_name[v.name] << v
	}
	mut vnames := by_name.keys()
	vnames.sort()
	for vn in vnames {
		vs := by_name[vn]
		if vs.len < 2 {
			continue
		}
		mut seen := map[string]XapGVocabKey{}
		mut seen_at := map[string]string{}
		mut reported := map[string]bool{}
		for v in vs {
			mut kns := v.keys.keys()
			kns.sort()
			for kn in kns {
				k := v.keys[kn]
				if prev := seen[kn] {
					if (prev.typ != k.typ || prev.meaning != k.meaning) && kn !in reported {
						reported[kn] = true
						confs << XapGConflict{
							code:   ':w16'
							at:     '${vn}#${kn}'
							detail: 'vocabulary "${vn}" declares key "${kn}" differently at ${seen_at[kn]} and ${v.version} — a released key is immutable: a version may add keys, never re-mean one (§4.14 item 5e)'
						}
					}
				} else {
					seen[kn] = k
					seen_at[kn] = v.version
				}
			}
		}
	}
	key_regs, names := xap_gc_key_regs_by_name(feats)
	for kn in names {
		// the supplied vocabularies (by distinct name) declaring this key
		mut declaring := []string{}
		mut decl := map[string]XapGVocabKey{}
		for vn in vnames {
			for v in by_name[vn] {
				if k := v.keys[kn] {
					if vn !in declaring {
						declaring << vn
						decl[vn] = k
					}
				}
			}
		}
		for r in key_regs[kn] {
			at := '${r.noun}#${r.via}'
			mut governing := ''
			mut dk := XapGVocabKey{}
			if r.from != '' {
				c := xap_gc_cite_parse(r.from) or { continue }
				// 5a — the citation names a supplied vocabulary (at its version)
				mut matched := []XapGVocab{}
				for v in by_name[c.name] {
					if c.version == '' || v.version == c.version {
						matched << v
					}
				}
				if matched.len == 0 {
					confs << XapGConflict{
						code:   ':w16'
						at:     at
						detail: 'key "${kn}" cites ${r.from}, and no supplied vocabulary is ${c.name}${if c.version != '' {
							'@' + c.version
						} else {
							''
						}} — a citation the composition was not handed cannot be held to (§4.14 item 5a)'
					}
					continue
				}
				// 5b — the cited vocabulary declares the key
				mut mk := XapGVocabKey{}
				mut found := false
				for v in matched {
					if k := v.keys[kn] {
						mk = k
						found = true
						break
					}
				}
				if !found {
					confs << XapGConflict{
						code:   ':w16'
						at:     at
						detail: 'key "${kn}" cites ${r.from}, which declares no key "${kn}" (§4.14 item 5b)'
					}
					continue
				}
				governing = c.name
				dk = mk
			} else {
				if declaring.len == 0 {
					// 6 — an undeclared key, by policy
					d := 'key "${kn}" is declared by none of the supplied vocabularies (${vnames.join(', ')}) — declare it, cite the vocabulary that does, or rename the field (§4.14 item 6)'
					if o.fail {
						confs << XapGConflict{
							code:   ':w16'
							at:     at
							detail: d
						}
					} else {
						notes << XapGConflict{
							code:   ':undeclared-key'
							at:     at
							detail: d
							key:    kn
						}
					}
					continue
				}
				if declaring.len > 1 {
					// 5d — the name means two things here; the registration must say which
					confs << XapGConflict{
						code:   ':w16'
						at:     at
						detail: 'key "${kn}" is declared by ${declaring.len} supplied vocabularies (${declaring.join(', ')}) and this registration cites none — cite the one it means with from=pkg:<vocabulary> (§4.14 item 5d)'
					}
					continue
				}
				governing = declaring[0]
				dk = decl[governing] or { continue }
			}
			// 5c — the registration's type is the declared type
			if r.typ != dk.typ {
				confs << XapGConflict{
					code:   ':w16'
					at:     at
					detail: 'key "${kn}" is declared ${dk.typ} by vocabulary "${governing}", and ${at} is ${r.typ} (§4.14 item 5c)'
				}
			}
		}
	}
	return confs, notes
}

// ── kind=vocabulary packages (distribution spec §1.1, §2; RULED: STREAM-1) ───

// xap_pkg_vocab_docs — every `[vocabulary …]` document the tree carries at a
// `*.vocab.cxd` entry (text payload parsed, element payload taken as is).
fn xap_pkg_vocab_docs(tree cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for it in tree.items {
		if !it.is_element() || it.element().name != 'entry'
			|| !el_attr_str(it.element(), 'path').ends_with('.vocab.cxd') {
			continue
		}
		ent := it.element()
		mut got := false
		for c in ent.items {
			if c.is_element() && c.element().name == 'vocabulary' {
				out << *c.element()
				got = true
				break
			}
		}
		if got {
			continue
		}
		doc := cx.parse(xd_text_content(ent)) or { continue }
		for n in doc.elements {
			if n.is_element() && n.element().name == 'vocabulary' {
				out << *n.element()
				break
			}
		}
	}
	return out
}

// xap_pkg_vocab_of_tree — the ONE valid vocabulary a kind=vocabulary package
// seals, named and versioned as the package is (the citation
// `pkg:<name>@<version>` names both at once).
fn xap_pkg_vocab_of_tree(tree cx.Element, m cx.Element) !(XapGVocab, cx.Element) {
	docs := xap_pkg_vocab_docs(tree)
	if docs.len != 1 {
		return error('a kind=vocabulary package carries exactly one <name>.vocab.cxd [vocabulary] document, and this tree carries ${docs.len} (§1.1; composition spec §4.14)')
	}
	v := xap_vocab_parse(docs[0])!
	if v.name != el_attr_str(m, 'name') || v.version != el_attr_str(m, 'version') {
		return error('the vocabulary is ${v.name}@${v.version} and the package is ${el_attr_str(m,
			'name')}@${el_attr_str(m, 'version')} — a vocabulary package is named and versioned as its document, so pkg:<name>@<version> cites both (§4.14 item 1)')
	}
	return v, docs[0]
}

// xap_pkg_vocab_listing — the manifest's `[keys [declared name= type=]+]`,
// projected from the document, ordered by key name.
fn xap_pkg_vocab_listing(v XapGVocab) cx.Node {
	mut kns := v.keys.keys()
	kns.sort()
	mut items := []cx.Node{}
	for kn in kns {
		items << mk_elem('declared', [mk_attr('name', kn), mk_attr('type', v.keys[kn].typ)],
			[])
	}
	return mk_elem('keys', [], items)
}

// xap_pkg_vocab_listing_of — a manifest's `[keys]` listing as name -> type.
fn xap_pkg_vocab_listing_of(m cx.Element) map[string]string {
	mut out := map[string]string{}
	if ke := xap_gc_child(m, 'keys') {
		for d in xap_gc_children(ke, 'declared') {
			out[el_attr_str(d, 'name')] = el_attr_str(d, 'type')
		}
	}
	return out
}

// xap_pkg_seal_vocabulary — seal's projection for a kind=vocabulary draft:
// the [keys] listing is COMPUTED from the tree, a hand-authored one is
// overwritten (like hash=).
fn xap_pkg_seal_vocabulary(tree cx.Element, draft cx.Element) !cx.Element {
	v, _ := xap_pkg_vocab_of_tree(tree, draft)!
	base := xd_without_child(draft, 'keys')
	mut items := base.items.clone()
	items << xap_pkg_vocab_listing(v)
	return cx.Element{
		name:  base.name
		attrs: base.attrs
		items: items
	}
}

// xap_pkg_gate_vocabulary — the install gate (§1.1): the tree's one valid
// vocabulary, its (name, type) pairs equal to the manifest's listing.
fn xap_pkg_gate_vocabulary(store_node cx.Node, m cx.Element) ?cx.Node {
	tree := xap_pkg_tree_of(store_node, m) or {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent',
			[], [])
	}
	v, _ := xap_pkg_vocab_of_tree(tree, m) or {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: ${err.msg()}',
			[mk_attr('stage', 'vocabulary')], [])
	}
	listed := xap_pkg_vocab_listing_of(m)
	mut same := listed.len == v.keys.len
	if same {
		for kn, k in v.keys {
			if listed[kn] or { '' } != k.typ {
				same = false
				break
			}
		}
	}
	if !same {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: the manifest\'s [keys] listing is not the (name, type) pairs of the vocabulary it seals — the listing is projected at seal, never hand-maintained (§2)',
			[mk_attr('stage', 'vocabulary')], [])
	}
	return none
}

// xap_pkg_xdoc_vocab_opts — the `vocabularies:` / `policy:` entries of the
// compose options map for a deployment document's INSTALLED [vocabularies]
// rows, each tree read through `get` (a tree hash -> its [package-tree]);
// empty when the document installs no vocabulary, so a deployment that opts
// in to nothing composes exactly as before (§4.14 item 4).
fn xap_pkg_xdoc_vocab_opts(xdoc cx.Element, get fn (string) ?cx.Element) ![]cx.Node {
	sec := xap_gc_child(xdoc, 'vocabularies') or { return []cx.Node{} }
	rows := xap_gc_children(sec, 'vocabulary')
	if rows.len == 0 {
		return []cx.Node{}
	}
	mut docs := []cx.Node{}
	for row in rows {
		th := el_attr_str(row, 'hash')
		if th == '' || el_attr_str(row, 'manifest') == '' || el_attr_str(row, 'version') == '' {
			return error('[vocabulary] row "${el_attr_str(row, 'name')}" is in the AUTHORED form — install it first: `[\$xap:pkg-install <xap> <store> "<name>@<version>"]` writes its pins (distribution spec §6.3)')
		}
		tree := get(th) or {
			return error('[vocabulary] row "${el_attr_str(row, 'name')}": pinned content tree ${th} absent')
		}
		vd := xap_pkg_vocab_docs(tree)
		if vd.len != 1 {
			return error('[vocabulary] row "${el_attr_str(row, 'name')}": the pinned tree carries ${vd.len} vocabulary documents, not one')
		}
		docs << cx.mk_element(vd[0])
	}
	pol := el_attr_str(sec, 'policy')
	mut opt_items := [mk_elem('vocabularies', [], [mk_elem('vocabularies', [], docs)])]
	if pol != '' {
		opt_items << mk_elem('policy', [], [xap_str(pol)])
	}
	return opt_items
}
