module code

// err_boundary.v — RULED: CO-2 (#975, ledger/rulings_2026_08_25_0170_closeout.md).
//
// Refusals refuse at the EFFECT boundary. In-process, an [err] element is a
// VALUE like any other — collection literals carry it (measured cells,
// confirmed by CO-2), channels transit it (stdlib/supervise's
// `([sup-note …], $err)` pair depends on that), pure functions format it
// (rendering an error to log it is legitimate). What an [err] must never do
// is leave the program SILENTLY: an effect that externalizes a document —
// a file write, a store document write, an http response — refuses when the
// document contains an [err] at any depth, naming the first one's code and
// path, unless the effect names the permission explicitly (`errs=:permit`,
// one spelling across every effect family). This closes the class where a
// generator reports success while its output carries refusals as data, and
// where a web client renders [err] into HTML — at the only honest place,
// the boundary. Blob/bytes writes are exempt by construction (bytes are
// opaque; there is no [err] in them to find).

import cx

// ErrAtRest names the first [err] found inside a value headed for an
// externalizing effect: its code attribute (may be empty — an [err] without
// a code is still an [err]) and a element-name path to it.
pub struct ErrAtRest {
pub:
	code string
	path string
}

// find_err_at_rest walks `n` depth-first and returns the FIRST [err]
// element encountered, with a readable path. Marker elements (sequence,
// array, map, document wrappers) contribute positional segments instead of
// their internal names. Attributes cannot carry elements, so only items are
// walked; early exit on the first hit keeps the common (err-free) case one
// pass with no allocation beyond the path scratch.
//
// RULED: 1239-a (cx-core-data#45) — the walk is O(1) on the common err-free
// value: the contains-err bit (cx.Node.has_err, set at construction by every
// constructor, reader and decoder) answers whether there is anything to find,
// and a subtree whose bit is clear is never entered. The walk runs only to
// NAME the path on a hit. A data-read sequence or array node is walked too
// (its items) — CO-2's "at any depth" — as the bit covers it.
pub fn find_err_at_rest(n cx.Node) ?ErrAtRest {
	if !n.has_err() {
		return none
	}
	return find_err_at_rest_walk(n, '')
}

fn find_err_at_rest_walk(n cx.Node, path string) ?ErrAtRest {
	if !n.has_err() {
		return none
	}
	if n.is_sequence_node() || n.is_array_node() {
		items := if n.is_sequence_node() { n.sequence_node().items } else { n.array_items() }
		for i, it in items {
			if hit := find_err_at_rest_walk(it, '${path}[${i + 1}]') {
				return hit
			}
		}
		return none
	}
	// RULED: RP-3 — a map is its own carrier. Its entries contribute the
	// KEY as the path segment (the envelope's entry elements did the same by
	// carrying the key as their name), and the map itself contributes none.
	if n.is_map_node() {
		for e in n.map_node().entries() {
			if hit := find_err_at_rest_walk(e.value, '${path}/${e.key_str()}') {
				return hit
			}
		}
		return none
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == 'err' {
			mut ecode := ''
			for a in n_el.attrs {
				if a.name == 'code' {
					v := a.value
					if v.is_string() {
						ecode = v.string_value()
					}
				}
			}
			p := if path == '' { '/err' } else { '${path}/err' }
			return ErrAtRest{
				code: ecode
				path: p
			}
		}
		seg := match n_el.name {
			seq_marker_name, '__cx_arr__', '__cx_document__' { path }
			else { '${path}/${n_el.name}' }
		}
		for i, it in n_el.items {
			sub := if n_el.name == seq_marker_name || n_el.name == '__cx_arr__' {
				'${seg}[${i + 1}]'
			} else {
				seg
			}
			if hit := find_err_at_rest_walk(it, sub) {
				return hit
			}
		}
	}
	return none
}

// err_walk_has reports whether the CO-2 walk finds an [err] under `n` — the
// full walk the contains-err bit replaced, never consulting the bit.
fn err_walk_has(n cx.Node) bool {
	if n.is_sequence_node() || n.is_array_node() {
		items := if n.is_sequence_node() { n.sequence_node().items } else { n.array_items() }
		for it in items {
			if err_walk_has(it) {
				return true
			}
		}
		return false
	}
	if n.is_map_node() {
		for e in n.map_node().entries() {
			if err_walk_has(e.value) {
				return true
			}
		}
		return false
	}
	if n.is_element() {
		el := n.element()
		if el.name == 'err' {
			return true
		}
		for it in el.items {
			if err_walk_has(it) {
				return true
			}
		}
	}
	return false
}

// err_bit_disagreement answers the path of the first node under `n` whose
// contains-err bit is not the full walk's answer (RULED: 1239-a), or none —
// the invariant the fixture runners assert over every evaluated result.
pub fn err_bit_disagreement(n cx.Node) ?string {
	return err_bit_disagreement_at(n, '/')
}

fn err_bit_disagreement_at(n cx.Node, path string) ?string {
	w := err_walk_has(n)
	if n.has_err() != w {
		return '${path} (bit ${n.has_err()}, walk ${w})'
	}
	if !w {
		return none
	}
	if n.is_sequence_node() || n.is_array_node() {
		items := if n.is_sequence_node() { n.sequence_node().items } else { n.array_items() }
		for i, it in items {
			if d := err_bit_disagreement_at(it, '${path}(${i + 1})') {
				return d
			}
		}
	} else if n.is_map_node() {
		for e in n.map_node().entries() {
			if d := err_bit_disagreement_at(e.value, '${path}{${e.key_str()}}') {
				return d
			}
		}
	} else if n.is_element() {
		el := n.element()
		for i, it in el.items {
			if d := err_bit_disagreement_at(it, '${path}${el.name}[${i + 1}]/') {
				return d
			}
		}
	}
	return none
}

// first_err_node answers the FIRST [err] element inside `n` (depth-first,
// the order find_err_at_rest walks), the node itself so a caller can
// propagate it unchanged.
pub fn first_err_node(n cx.Node) ?cx.Node {
	if !n.has_err() {
		return none
	}
	if n.is_sequence_node() || n.is_array_node() {
		items := if n.is_sequence_node() { n.sequence_node().items } else { n.array_items() }
		for it in items {
			if hit := first_err_node(it) {
				return hit
			}
		}
		return none
	}
	if n.is_map_node() {
		if n.map_is_shaped() {
			// a shape-shared map read in place: its values (cx-private#1925)
			for v in n.map_shaped_vals() {
				if hit := first_err_node(v) {
					return hit
				}
			}
			return none
		}
		for e in n.map_node().entries() {
			if hit := first_err_node(e.value) {
				return hit
			}
		}
		return none
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == 'err' {
			return n
		}
		for it in n_el.items {
			if hit := first_err_node(it) {
				return hit
			}
		}
	}
	return none
}

// propagate_err_at_emit — cx-private#1789 (RULED: STREAM-1). An interchange
// codec's emit (json, yaml, toml, csv, md, html, url …) of a value that holds
// an [err] at any depth answers that err, as the top-level case always did:
// the emitted text would carry the refusal as plain data (JSON's `$tag`
// envelope, YAML with the tag lost), invisible to every boundary after it —
// the conduit prototype sent one in a 200 body. The CX images (cx, xml and the
// CX-native binary encodings) re-read an [err] as an [err], and format:* and
// cx:canonical render one for a log; those are not interchange emits.
fn propagate_err_at_emit(n cx.Node) ?cx.Node {
	return first_err_node(n)
}

// err_carrier_codecs — the registry codecs whose image re-reads an [err]
// element as an [err] (no #1789 propagation at their emit).
const err_carrier_codecs = ['cx', 'xml', 'cxcol', 'data-bin', 'ast']

// errs_permitted_node reports whether an effect's opts value — a CX map
// literal, or a bare element's attributes / child elements (both shapes
// collected, mirroring the store-open-opts lesson) — carries
// `errs: :permit` / `errs=:permit`. One word, one value, every effect
// family (CO-2's one-spelling rule).
pub fn errs_permitted_node(opts cx.Node) bool {
	if v := opts.map_get('errs') {
		if v.is_scalar_node() && scalar_permits(v.scalar_value()) {
			return true
		}
	}
	if opts.is_element() {
		opts_el := opts.element()
		for a in opts_el.attrs {
			if a.name == 'errs' && scalar_permits(a.value) {
				return true
			}
		}
		for it in opts_el.items {
			if it.is_element() {
				it_el := it.element()
				if it_el.name == 'errs' && it_el.items.len == 1 {
					inner := it_el.items[0]
					if inner.is_scalar_node() {
						if scalar_permits(inner.scalar_value()) {
							return true
						}
					}
				}
			}
		}
	}
	return false
}

// scalar_permits — true for the atom :permit however the carrier spells it
// (atom-typed scalars carry the bare word; a quoted spelling keeps the colon).
fn scalar_permits(v cx.ScalarValue) bool {
	if v.is_string() {
		s := v.string_value()
		return s == 'permit' || s == ':permit'
	}
	return false
}

// err_boundary_refusal builds the typed CXER0275 refusal for `family`
// ('file write' / 'store write' / 'http response') over the first found
// [err]. The message names what was found, where, and the permission
// spelling — the operator reading this at 2 a.m. gets the whole story.
pub fn err_boundary_refusal(family string, hit ErrAtRest) cx.Node {
	code_part := if hit.code == '' { 'an [err] with no code' } else { hit.code }
	return cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of('cx-err:CXER0275')
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of('E_ERR_AT_BOUNDARY: refusing the ${family} — the document contains ${code_part} at ${hit.path}; a refusal must not leave the program as silent data (pass errs=:permit on the effect to externalize it deliberately)')
			},
			cx.Attribute{
				name:  'err-path'
				value: cx.sv_of(hit.path)
			},
			cx.Attribute{
				name:  'err-code'
				value: cx.sv_of(hit.code)
			},
		]
	})
}
