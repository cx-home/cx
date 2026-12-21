// lanes/abi_vectors_lane.v — cx-binding-v grades itself against the
// published ABI test vectors (RULED: D75a, RS-31, cx-home/cx-private#1591).
//
// The four active bindings left cx-private for their own repositories
// (RULED: RS-12, RS-8); their four-way Layer-1 parity check
// (`test-binding-api-parity`, against cx-private's now-retired
// conformance/binding_api.cxd `[call ...]`/`[out-text ...]` mini syntax)
// retired with them. D75a's ruling: cx PUBLISHES the ABI test vectors
// instead, at conformance/abi.cxd (gradeable by `cx corpus` in the
// DOCUMENT lane, cli.md §3.11; also checked directly against libcx by
// tests/abi/c_abi_test.c in cx-private). Each binding repository grades
// ITSELF against the same file, in its own language, through its own
// wrapper -- this is that lane for the V (native) binding.
//
// This reads deps/cx-core-code/conformance/abi.cxd (fetched by `make deps`
// per the deps.cxd pin) and drives every vector through THIS repository's
// `native` package -- not through cx-private's `cx` module directly --
// so a drift in the binding's own wrapper (not just the engine it wraps)
// fails here.
//
// This is a closed-vocabulary reader for exactly the section spellings
// conformance/abi.cxd uses -- not a CX parser. A section combination
// this lane does not recognize is reported as a FAIL by name, never
// silently skipped. A vector whose libcx entry point the `native`
// package does not (yet) wrap -- csv, data-bin, the table reader,
// all absent from lang/v/native at the time this lane was written -- is
// reported as SKIP by name: a real gap in the binding, not a vector this
// lane got wrong; `cx corpus` and c_abi_test.c already prove those
// vectors against the ABI itself. A skip does not fail the lane, but the
// lane print the running SKIP count so it can never quietly rot to 19.
//
// Run via `make lanes` or `make check` (see the Makefile). Exit 0 iff
// no vector actively DISAGREED with the binding (skips aside).

module main

import os
import native

struct AbiCase {
	id       string
	sections map[string]string
}

const section_names = ['in-cx', 'in-xml', 'in-json', 'in-yaml', 'in-csv', 'in-a', 'in-b',
	'in-data-bin-hex', 'out-cx', 'out-canonical', 'out-hash', 'out-hash-eq', 'out-xml',
	'out-json', 'out-yaml', 'out-toml', 'out-csv', 'out-err', 'out-data-bin-hex',
	'out-data-bin-plain-hex', 'expected-decode-error']

fn find_section(span string, name string) ?string {
	needle := '[${name} [#'
	i := span.index(needle) or { return none }
	body_start := i + needle.len
	rest := span[body_start..]
	close := rest.index('#]]') or { return none }
	return rest[..close].trim_space()
}

fn parse_cases(text string) []AbiCase {
	mut out := []AbiCase{}
	mut idx := 0
	for {
		start := text.index_after('[case id=', idx) or { break }
		id_start := start + '[case id='.len
		mut id_end := id_start
		for id_end < text.len && !text[id_end].is_space() {
			id_end++
		}
		id := text[id_start..id_end]
		next := text.index_after('[case id=', id_end) or { text.len }
		span := text[id_end..next]
		mut sections := map[string]string{}
		for name in section_names {
			if v := find_section(span, name) {
				sections[name] = v
			}
		}
		out << AbiCase{
			id:       id
			sections: sections
		}
		idx = next
		if next >= text.len {
			break
		}
	}
	return out
}

fn norm(s string) string {
	return s.trim_space()
}

fn norm_json(s string) string {
	return s.replace(' ', '').replace('\t', '').replace('\n', '')
}

enum Verdict {
	pass
	fail
	skip
}

fn check_case(c AbiCase) (Verdict, string) {
	in_cx := c.sections['in-cx'] or { '' }
	in_xml := c.sections['in-xml'] or { '' }
	in_yaml := c.sections['in-yaml'] or { '' }
	in_json := c.sections['in-json'] or { '' }
	in_a := c.sections['in-a'] or { '' }
	in_b := c.sections['in-b'] or { '' }
	has_in_cx := 'in-cx' in c.sections
	has_in_xml := 'in-xml' in c.sections
	has_in_yaml := 'in-yaml' in c.sections
	has_in_json := 'in-json' in c.sections
	has_in_a := 'in-a' in c.sections
	has_in_b := 'in-b' in c.sections

	out_cx := c.sections['out-cx'] or { '' }
	out_canonical := c.sections['out-canonical'] or { '' }
	out_hash := c.sections['out-hash'] or { '' }
	out_hash_eq := c.sections['out-hash-eq'] or { '' }
	out_xml := c.sections['out-xml'] or { '' }
	out_json := c.sections['out-json'] or { '' }
	out_yaml := c.sections['out-yaml'] or { '' }
	out_toml := c.sections['out-toml'] or { '' }
	out_err := c.sections['out-err'] or { '' }
	has_out_cx := 'out-cx' in c.sections
	has_out_canonical := 'out-canonical' in c.sections
	has_out_hash := 'out-hash' in c.sections
	has_out_hash_eq := 'out-hash-eq' in c.sections
	has_out_xml := 'out-xml' in c.sections
	has_out_json := 'out-json' in c.sections
	has_out_yaml := 'out-yaml' in c.sections
	has_out_toml := 'out-toml' in c.sections
	has_out_err := 'out-err' in c.sections
	has_out_csv := 'out-csv' in c.sections
	has_in_csv := 'in-csv' in c.sections
	has_data_bin := 'out-data-bin-hex' in c.sections || 'out-data-bin-plain-hex' in c.sections
		|| 'in-data-bin-hex' in c.sections

	if has_data_bin {
		return Verdict.skip, 'lang/v/native wraps no data-bin / table-reader entry point yet (no cx_to_data_bin*/cx_from_data_bin*/cx_table_reader_* in native.v or code.v) -- graded directly by cx corpus and tests/abi/c_abi_test.c instead'
	}
	if has_out_csv || has_in_csv {
		return Verdict.skip, 'lang/v/native wraps no cx_to_csv/cx_from_csv entry point yet -- graded directly by cx corpus and tests/abi/c_abi_test.c instead'
	}

	if has_in_a && has_in_b && has_out_hash_eq {
		da := native.parse_doc(in_a) or { return Verdict.fail, 'parse in-a: ${err}' }
		db := native.parse_doc(in_b) or { return Verdict.fail, 'parse in-b: ${err}' }
		got := da.equals(db) or { return Verdict.fail, 'equals: ${err}' }
		want := norm(out_hash_eq) == 'true'
		if got != want {
			return Verdict.fail, 'equals mismatch: expected ${want}, got ${got}'
		}
		return Verdict.pass, ''
	} else if has_in_yaml && has_out_err {
		native.yaml_to_cx(in_yaml) or {
			if err.msg().contains(norm(out_err)) {
				return Verdict.pass, ''
			}
			return Verdict.fail, 'yaml_to_cx: error did not contain expected text: ${err}'
		}
		return Verdict.fail, 'yaml_to_cx: expected an error, parse succeeded'
	} else if has_in_xml && has_out_err {
		native.xml_to_cx(in_xml) or {
			if err.msg().contains(norm(out_err)) {
				return Verdict.pass, ''
			}
			return Verdict.fail, 'xml_to_cx: error did not contain expected text: ${err}'
		}
		return Verdict.fail, 'xml_to_cx: expected an error, parse succeeded'
	} else if has_in_xml && has_out_cx {
		got := native.xml_to_cx(in_xml) or { return Verdict.fail, 'xml_to_cx: ${err}' }
		if norm(got) != norm(out_cx) {
			return Verdict.fail, 'xml_to_cx mismatch\n  got:  ${got}\n  want: ${out_cx}'
		}
		return Verdict.pass, ''
	} else if has_in_json && has_out_cx {
		got := native.json_to_cx(in_json) or { return Verdict.fail, 'json_to_cx: ${err}' }
		if norm(got) != norm(out_cx) {
			return Verdict.fail, 'json_to_cx mismatch\n  got:  ${got}\n  want: ${out_cx}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_xml {
		got := native.to_xml(in_cx) or { return Verdict.fail, 'to_xml: ${err}' }
		if norm(got) != norm(out_xml) {
			return Verdict.fail, 'to_xml mismatch\n  got:  ${got}\n  want: ${out_xml}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_json {
		got := native.to_json(in_cx) or { return Verdict.fail, 'to_json: ${err}' }
		if norm_json(got) != norm_json(out_json) {
			return Verdict.fail, 'to_json mismatch\n  got:  ${got}\n  want: ${out_json}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_yaml {
		got := native.to_yaml(in_cx) or { return Verdict.fail, 'to_yaml: ${err}' }
		if norm(got) != norm(out_yaml) {
			return Verdict.fail, 'to_yaml mismatch\n  got:  ${got}\n  want: ${out_yaml}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_toml {
		got := native.to_toml(in_cx) or { return Verdict.fail, 'to_toml: ${err}' }
		if norm(got) != norm(out_toml) {
			return Verdict.fail, 'to_toml mismatch\n  got:  ${got}\n  want: ${out_toml}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_canonical {
		d := native.parse_doc(in_cx) or { return Verdict.fail, 'parse: ${err}' }
		got := d.bytes()
		if norm(got) != norm(out_canonical) {
			return Verdict.fail, 'bytes() (strict canonical) mismatch\n  got:  ${got}\n  want: ${out_canonical}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_hash {
		d := native.parse_doc(in_cx) or { return Verdict.fail, 'parse: ${err}' }
		got := d.hash() or { return Verdict.fail, 'hash: ${err}' }
		if norm(got) != norm(out_hash) {
			return Verdict.fail, 'hash mismatch\n  got:  ${got}\n  want: ${out_hash}'
		}
		return Verdict.pass, ''
	} else if has_in_cx && has_out_cx {
		got := native.to_cx(in_cx) or { return Verdict.fail, 'to_cx: ${err}' }
		if norm(got) != norm(out_cx) {
			return Verdict.fail, 'to_cx (fmt) mismatch\n  got:  ${got}\n  want: ${out_cx}'
		}
		return Verdict.pass, ''
	}
	return Verdict.fail, "no native entry point recognized for this case's section combination -- this lane's vocabulary needs a new arm"
}

fn main() {
	candidates := ['deps/cx-core-code/conformance/abi.cxd']
	mut path := ''
	for c in candidates {
		if os.exists(c) {
			path = c
			break
		}
	}
	if path == '' {
		eprintln('abi_vectors_lane: conformance/abi.cxd not found under deps/cx-core-code -- run `make deps` first (see deps.cxd)')
		exit(2)
	}
	text := os.read_file(path) or {
		eprintln('abi_vectors_lane: cannot read ${path}: ${err}')
		exit(2)
	}
	cases := parse_cases(text)
	if cases.len == 0 {
		eprintln("abi_vectors_lane: parsed zero [case id=...] elements out of ${path} -- the reader's markers no longer match the file")
		exit(2)
	}
	mut n_pass := 0
	mut n_fail := 0
	mut n_skip := 0
	for c in cases {
		verdict, msg := check_case(c)
		match verdict {
			.pass {
				n_pass++
				println('ok   abi-vector ${c.id}')
			}
			.skip {
				n_skip++
				println('SKIP abi-vector ${c.id} (${msg})')
			}
			.fail {
				n_fail++
				eprintln('FAIL ${c.id}: ${msg}')
			}
		}
	}
	println('abi vectors: ${n_pass}/${cases.len} passed, ${n_skip} skipped, ${n_fail} failed (${path}, RULED: D75a, RS-31)')
	if n_fail > 0 {
		exit(1)
	}
}
