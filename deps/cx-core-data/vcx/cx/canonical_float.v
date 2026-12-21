module cx

// canonical_float.v — §1.3 enforcement for non-finite floats (I1 identity
// epoch, stream 12, W-3): NaN and ±Inf have NO canonical form — `[a 1e400]`
// used to canonicalize to `[a +inf.0]`, bytes that cannot re-parse. The
// canonical/hash lane now REFUSES such a document instead of emitting it;
// display rendering (the program result lane) may still spell non-finite
// values, but they can never acquire a Tier-1 address.

// reject_nonfinite_floats errors if any float scalar in the document —
// element bodies, attribute values, collection items, map keys/values,
// table cells — is NaN or ±Inf.
fn reject_nonfinite_floats(doc Document) ! {
	reject_nonfinite_nodes(doc.prolog)!
	reject_nonfinite_nodes(doc.elements)!
}

fn reject_nonfinite_nodes(nodes []Node) ! {
	for n in nodes {
		match n.kind() {
			.element {
				e := n.element()
				for a in e.attrs {
					v := a.value
					if v.is_float() {
						if !cx_f64_is_finite(v.float_value()) {
							return nonfinite_err(e.name, a.name)
						}
					}
				}
				reject_nonfinite_nodes(e.items)!
				if td := e.table_opt() {
					for row in td.rows {
						for cell in row {
							if cell is f64 {
								if !cx_f64_is_finite(cell) {
									return nonfinite_err(e.name, '')
								}
							}
						}
					}
				}
			}
			.scalar_node {
				s := n.scalar_node()
				if s.data_type == .float_type {
					v := s.value
					if v.is_float() {
						if !cx_f64_is_finite(v.float_value()) {
							return nonfinite_err('', '')
						}
					}
				}
			}
			.sequence_node {
				reject_nonfinite_nodes(n.sequence_node().items)!
			}
			.array_node {
				reject_nonfinite_nodes(n.array_node().items)!
			}
			.map_node {
				for entry in n.map_node().entries() {
					kv := entry.key_value
					if kv.is_float() {
						if !cx_f64_is_finite(kv.float_value()) {
							return nonfinite_err('', '')
						}
					}
					reject_nonfinite_nodes([entry.value])!
				}
			}
			else {}
		}
	}
	return
}

fn nonfinite_err(elem string, attr string) IError {
	mut loc := ''
	if elem.len > 0 && attr.len > 0 {
		loc = ' (element `${elem}`, attribute `${attr}`)'
	} else if elem.len > 0 {
		loc = ' (element `${elem}`)'
	}
	return error('non-finite float (NaN/±Inf) has no canonical form — canonical.md §1.3/§2.5${loc} (cx-err:CXER0109)')
}
