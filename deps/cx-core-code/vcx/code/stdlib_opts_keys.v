module code

import cx

// stdlib_opts_keys.v — cx-private#1812 section 1 (RULED: GAPS-1): an options
// map's key set is CLOSED. Every stdlib verb that takes an options map refuses
// a key it does not read BY NAME, naming the verb, the unknown key and the
// keys the verb takes — deny-unknown, as an unknown flag is refused
// (spec/03-approved/stdlib/README.md §"Options maps"; cases gap-172 / gap-173).
// A verb whose map is OPEN by its spec (a pass-through map — request headers,
// user metadata, template arguments) never calls these helpers.
//
// ONE reading of the key set serves both spellings a module accepts: the
// `{…}` map value (every entry, a declaration-only entry included — a declared
// key the verb does not take is as unknown as a valued one) and the `[map …]`
// element spelling (its attributes, then its child elements' names).

// opts_keys lists an options value's keys in source order; a value that is
// neither a `{…}` map nor a `[map …]` element has no keys.
fn opts_keys(opts cx.Node) []string {
	mut out := []string{}
	if opts.is_map_node() {
		for e in opts.map_entries() {
			out << e.key_str()
		}
		return out
	}
	if opts.is_element() {
		el := opts.element()
		if el.name == 'map' {
			for a in el.attrs {
				out << a.name
			}
			for it in el.items {
				if it.is_element() {
					out << it.element_head().name
				}
			}
		}
	}
	return out
}

// opts_unknown_key answers the FIRST key of `opts` that is not in `allowed`,
// or none when every key is one the verb takes.
fn opts_unknown_key(opts cx.Node, allowed []string) ?string {
	for k in opts_keys(opts) {
		if k !in allowed {
			return k
		}
	}
	return none
}

// opts_unknown_msg is the one message shape: the verb as written, the unknown
// key, and the keys the verb takes (`by:, order:, dir:`).
fn opts_unknown_msg(verb string, key string, allowed []string) string {
	takes := if allowed.len == 0 {
		'no option keys'
	} else {
		allowed.map(it + ':').join(', ')
	}
	return '${verb}: unknown option key `${key}:` — the options map takes ${takes}'
}

// opts_refuse_unknown answers the [err] (under `ecode`, the module's own
// options-error code, CXER0100 where the module has none) for the first
// unknown key of `opts`, or none when the key set is admitted.
fn opts_refuse_unknown(verb string, ecode string, opts cx.Node, allowed []string) ?cx.Node {
	if m := opts_not_a_map_msg(verb, opts, allowed) {
		return mk_err(ecode, m)
	}
	k := opts_unknown_key(opts, allowed) or { return none }
	return mk_err(ecode, opts_unknown_msg(verb, k, allowed))
}

// opts_not_a_map_msg — REFUTE-1 on the union: an options argument that is a
// SCALAR (`[$json:emit-with-opts 1 "zzz"]`) has no keys, so the closed-set
// check alone passed it and the verb ignored it. A scalar is never an options
// map; it is refused by the same rule, naming the keys the verb takes.
//
// cx-private#1816 item 2: an ELEMENT other than the `[map …]` spelling (a
// `[opts zzz=1]`, an `[x …]`) and a non-empty sequence are no options map
// either — their attributes were never read as keys, so the check passed them
// and the verb ignored them. They are refused by the same rule. Absence (the
// empty sequence) is no argument and passes.
fn opts_not_a_map_msg(verb string, opts cx.Node, allowed []string) ?string {
	if opts.is_map_node() || is_absence_node(opts) {
		return none
	}
	if opts.is_element() && opts.element_head().name == 'map' {
		return none
	}
	takes := if allowed.len == 0 { 'no option keys' } else { allowed.map(it + ':').join(', ') }
	return '${verb}: the options argument must be a map, got ${operand_kind_label(opts)} — write {key: value}; the options map takes ${takes}'
}

// opts_refuse_unknown_map_only is opts_refuse_unknown for a verb whose module
// reads ONLY the `{…}` map value (json, re, url, graphql — cx-private#1816
// item 2): the `[map …]` element spelling would pass the key check and then
// be ignored, so it is refused by name, pointing at the spelling to write.
fn opts_refuse_unknown_map_only(verb string, ecode string, opts cx.Node, allowed []string) ?cx.Node {
	if opts.is_element() && opts.element_head().name == 'map' {
		takes := if allowed.len == 0 { 'no option keys' } else { allowed.map(it + ':').join(', ') }
		return mk_err(ecode, '${verb}: the options argument is read as a {…} map only — the [map …] element spelling is not read here; write {key: value}; the options map takes ${takes}')
	}
	return opts_refuse_unknown(verb, ecode, opts, allowed)
}

// opts_refuse_unknown_named is opts_refuse_unknown for a module whose refusal
// messages open with the code's symbolic name (`E_FORMAT_INVALID_OPT: …`).
fn opts_refuse_unknown_named(verb string, ecode string, ename string, opts cx.Node, allowed []string) ?cx.Node {
	if m := opts_not_a_map_msg(verb, opts, allowed) {
		return mk_err(ecode, '${ename}: ${m}')
	}
	k := opts_unknown_key(opts, allowed) or { return none }
	return mk_err(ecode, '${ename}: ${opts_unknown_msg(verb, k, allowed)}')
}
