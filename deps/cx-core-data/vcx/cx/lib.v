module cx

// ── High-level public API ─────────────────────────────────────────────────────

// Parse CX source and return a Document.
// For multi-doc input, use parse_stream.
// pub fn parse(src string) !Document  — defined in parser.v

// Convert CX source to compact (single-line) CX output.
pub fn to_cx_compact(src string) !string {
	res := parse_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_compact_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx_compact(doc)
}

// Convert AST JSON (from to_ast) back to canonical CX.
pub fn ast_to_cx(src string) !string {
	doc := parse_ast_json(src)!
	return emit_cx(doc)
}

// Convert CX source to canonical CX output.
pub fn to_cx(src string) !string {
	res := parse_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

// Convert CX source to XML.
pub fn to_xml(src string) !string {
	res := parse_cx(src)!
	refuse_compound_keys_res('xml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_xml_docs(docs)!
	}
	doc := res.single or { return error('no document') }
	return emit_xml(doc)!
}

// Convert CX source to the LOSSLESS XML image (conversions.md §0.2): typed
// scalars carry their type so the XML→CX round-trip recovers every value
// exactly. See emit_xml_lossless.
pub fn to_xml_lossless(src string) !string {
	res := parse_cx(src)!
	refuse_compound_keys_res('xml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_xml_docs_lossless(docs)!
	}
	doc := res.single or { return error('no document') }
	return emit_xml_lossless(doc)!
}

// Convert CX source to AST JSON.
pub fn to_ast(src string) !string {
	// RULED: 1536-a (#1536) — `--ast` ARBITRATES THE TWO READINGS, the way
	// `cx lint` has since #1546 (the #1391-a dispatch). `cx --ast` is the
	// structural projection of a CX document, and it used to be the DATA
	// projection and nothing else: `[$process:run ('sh', '-c', 'x')]` — the
	// ordinary stdlib call shape — was refused by the one tool a writer
	// reaches for to see the tree, while the run, `cx lint` and `cx fmt` all
	// read it. The two READERS still differ and that is a stated property
	// (RULED: TRAP-1, #1529: a call-shaped program document is always refused
	// by the data reader; [L83]-0 lists `[$` as the program-mode call opener).
	// What 1536-a fixes is the TOOL: when the data reading REFUSES and the
	// program reading SUCCEEDS, the program tree is projected, so the four
	// entry points answer one tree for one byte string — the CXF-5 invariant.
	// The data reading still wins whenever it succeeds: nothing that projected
	// before projects differently now.
	res := parse_cx(src) or {
		// RULED: 1536-a, as the integrator applies it (#1568). The program
		// reader is asked only where the data grammar has NO PRODUCTION for
		// the form — a call-shaped document (`[$mod:verb …]`), which RULED:
		// TRAP-1 (#1529) says the data reader always refuses. It is NOT asked
		// where the data grammar HAS the form and is stating its own rule
		// about it: `E210`/`E211` is code.md §6.4.3.3's scalar-only attribute
		// decision (D2), whose `cx:` XML lift is reachable through the XML
		// image and only there (1363-b, "one render path"). Projecting a
		// program here would make this a second route to that lift, and would
		// turn `[m x=[q]]` — a DATA document with a node-valued attribute —
		// into a program because one grammar refused it. There is no
		// "program shape" scan: the discriminator is which refusal, not what
		// the bytes look like.
		if !data_refusal_is_attribute_lift(err.msg()) {
			if prog := parse_program(src) {
				return emit_program_ast_json(prog)
			}
		}
		return err
	}
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_ast_json_docs(docs)
	}
	doc := res.single or { return error('no document') }
	// cx-core-data#51 (cx-core-code#27): since the variable hole (I1 row 9,
	// L78) the data reader no longer refuses a call-shaped document — it
	// reads `[$f 1]` as an Array holding a Hole — so 1536-a's dispatch never
	// reached the program tree. A data reading whose top level holds such an
	// Array is asked of the program reader: when that reads a written call
	// (`[$` is the program-mode call opener, [L83]-0) at the top, the PROGRAM
	// tree is the document's reading and is projected, as ast.md says.
	if doc_top_level_has_hole_headed_array(doc) {
		if prog := parse_program(src) {
			if program_top_level_has_call(prog.body) {
				return emit_program_ast_json(prog)
			}
		}
	}
	return emit_ast_json(doc)
}

fn doc_top_level_has_hole_headed_array(doc Document) bool {
	for n in doc.elements {
		if n.is_array_node() {
			items := n.array_node().items
			if items.len > 0 && items[0].is_hole_node() {
				return true
			}
		}
	}
	return false
}

fn program_top_level_has_call(n ProgramNode) bool {
	match n {
		ProgramCall {
			return n.explicit_call()
		}
		ProgramLiteral {
			if n.kind == .block {
				for it in n.items() {
					if program_top_level_has_call(it) {
						return true
					}
				}
			}
		}
		else {}
	}
	return false
}

// Convert CX source to semantic JSON.
pub fn to_json(src string) !string {
	res := parse_cx(src)!
	refuse_compound_keys_res('json', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_semantic_json_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_semantic_json(doc)
}

// Convert CX source to YAML.
pub fn to_yaml(src string) !string {
	res := parse_cx(src)!
	refuse_compound_keys_res('yaml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_yaml_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_yaml(doc)
}

// Convert CX source to TOML.
pub fn to_toml(src string) !string {
	res := parse_cx(src)!
	refuse_compound_keys_res('toml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_toml_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_toml(doc)
}

// Convert CX source to Markdown.
pub fn to_md(src string) !string {
	res := parse_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_md_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_md(doc)
}

// Convert Markdown source to CX.
pub fn from_md(src string) !string {
	res := parse_md_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

// Convert XML source to CX.
pub fn from_xml(src string) !string {
	res := parse_xml_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

// Convert JSON source to CX. Routes through the registry (the canonical json
// parser is the strict, lossless one registered by `code` at init) so JSON → CX
// yields the CXDM value model (maps/arrays/scalars), not synthesised elements.
pub fn json_to_cx(src string) !string {
	return convert_by_name(src, 'json', 'cx', false)
}

// Convert YAML source to CX.
pub fn yaml_to_cx(src string) !string {
	res := parse_yaml_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

// Convert TOML source to CX.
pub fn toml_to_cx(src string) !string {
	res := parse_toml_cx(src)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

// Convert any format to any other format.
pub fn convert(src string, from Format, to Format) !string {
	return convert_opts(src, from, to, false)
}

// convert_opts is convert with a lossless flag. When lossless is true and the
// target is XML, typed scalars carry their type per conversions.md §0.2
// (emit_xml_lossless); the cx target is inherently lossless. Any OTHER
// target REJECTS lossless=true with an error (#416) — the JSON sidecar /
// YAML tag modes of §0.2 are specified but not implemented, and a silently
// ignored flag is worse than an error.
//
// Both axes route through the codec registry (codec.md §6): convert_opts is a
// registry lookup + compose, never a per-pair branch. The Format enum maps to
// the registry's string keys via format_name.
pub fn convert_opts(src string, from Format, to Format, lossless bool) !string {
	return convert_by_name(src, format_name(from), format_name(to), lossless)
}

// format_name maps the public Format enum to its codec-registry key.
fn format_name(f Format) string {
	return match f {
		.cx { 'cx' }
		.xml { 'xml' }
		.json { 'json' }
		.yaml { 'yaml' }
		.toml { 'toml' }
		.md { 'md' }
	}
}

// data_refusal_is_attribute_lift reports whether a data-reading refusal is the
// §6.4.3.3 scalar-only ATTRIBUTE decision (D2) — `E210` / `E211`, the codes
// whose `cx:` lift lives in the XML image. Those refusals are the data grammar
// applying a rule to a form it HAS, so they are the document's answer and not a
// gap another reader should fill (#1568).
fn data_refusal_is_attribute_lift(msg string) bool {
	return msg.contains('cx-err:E211') || msg.contains('cx-err:E210')
}
