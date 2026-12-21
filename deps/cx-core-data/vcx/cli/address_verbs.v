module cli

import os
import cx

// cx address — the content-address stability drill (governance.md §9.5b,
// RULED: AD-3, issue #1183).
//
// WHY THIS EXISTS. §9.5b promises Tier-1 content addresses are stable across
// PATCH versions, and that through 1.0 a MINOR may move them only as a
// DECLARED canonicalization repair. The promise alone is not enough to act
// on, because of the failure shape the report named: a stale `of=` refuses
// with `CXER4879`, which is the pin mechanism working correctly, so an
// address that MOVED under a repair is indistinguishable from a pin that is
// legitimately stale. Both look like one refusal during an upgrade, and an
// adopter cannot tell which drill to run.
//
// `recheck` is the half that tells them apart. Given an adopter's stored
// pins and the tree those pins point into, every pin lands in exactly one of
// three states:
//
//   resolved          the address is present in the tree — nothing to do
//   moved to=<addr>   the pinned DOCUMENT is still there and its address is
//                     now different — a canonicalization repair moved it,
//                     and the new address is named so the pin can be updated
//   unresolved        neither the address nor the document is in the tree —
//                     a genuinely stale pin, which is a different problem
//
// Exit 0 when every pin resolves, 1 when any moved or is unresolved, 2 on
// usage/load failure — the `cx schema compat` convention (§9.5b names it).
//
// ON THE PIN FORMAT. §9.5b rules the command and its three answers but not
// how pins are supplied, so this is the one open choice. Pins are a CX
// DOCUMENT rather than a bare address list, for the reason AD-3 itself gives
// for `[address-migration]`: naming things as DATA is what lets an adopter
// test a corpus instead of reasoning about prose. A pins document is
// diffable, pinnable, and generable by whatever holds the references.
//
//   [pins
//     [pin address='sha2-256:…' path=orders/order.cxd]
//     [pin address='sha2-256:…']]
//
// `path` is OPTIONAL and it is what makes `moved` decidable at all. An
// address is a hash: from the address alone, a document that moved and a
// document that was deleted are the same observation — absence. `path` is
// the correspondence that separates them. A pin without one still answers
// resolved/unresolved honestly; it just cannot report `moved`, and the
// report says so per pin rather than guessing.

// AddressPin is one stored reference: the address as pinned, and optionally
// the tree-relative path it was taken from.
struct AddressPin {
	address string
	path    string
}

// AddressPinResult pairs a pin with its verdict.
struct AddressPinResult {
	pin      AddressPin
	state    string // 'resolved' | 'moved' | 'unresolved'
	now      string // new address, when state == 'moved'
	note     string // why `moved` was not decidable, when relevant
}

pub fn run_address(args []string) {
	if args.len == 0 {
		eprintln('Usage: cx address recheck [--tree=DIR] PINS.cx')
		eprintln('Sub-verbs: recheck (re-derive stored pins against a tree and report each as')
		eprintln('                    resolved / moved to=<new address> / unresolved —')
		eprintln('                    governance.md §9.5b, RULED: AD-3)')
		exit(2)
	}
	match args[0] {
		'recheck' { run_address_recheck(args[1..]) }
		else {
			eprintln("cx address: unknown sub-verb '${args[0]}' (expected: recheck)")
			exit(2)
		}
	}
}

fn run_address_recheck(args []string) {
	mut tree := '.'
	mut files := []string{}
	for arg in args {
		if arg.starts_with('--tree=') {
			tree = arg.all_after('--tree=')
		} else if arg.starts_with('-') {
			eprintln("cx address recheck: unknown flag '${arg}'")
			exit(2)
		} else {
			files << arg
		}
	}
	if files.len != 1 {
		eprintln('Usage: cx address recheck [--tree=DIR] PINS.cx')
		exit(2)
	}
	if !os.is_dir(tree) {
		eprintln('cx address recheck: not a directory: ${tree}')
		exit(2)
	}
	pins_text := os.read_file(files[0]) or {
		eprintln('cx address recheck: ${err}')
		exit(2)
	}
	pins := parse_address_pins(pins_text) or {
		eprintln('cx address recheck: ${err}')
		exit(2)
	}
	if pins.len == 0 {
		// A run that checked nothing has proved nothing, and must not report
		// success (the PYE-6 rule, applied here).
		eprintln('cx address recheck: ${files[0]} declares no [pin …] — nothing to re-derive')
		exit(2)
	}
	by_address, by_path := index_tree_addresses(tree)
	mut results := []AddressPinResult{cap: pins.len}
	for p in pins {
		results << classify_address_pin(p, by_address, by_path)
	}
	print(address_recheck_report_text(tree, results))
	flush_stdout()
	for r in results {
		if r.state != 'resolved' {
			exit(1)
		}
	}
}

// parse_address_pins reads `[pins [pin address=… path=…]…]`. A `[pin]`
// without an `address` is a malformed document, not a silently skipped row.
fn parse_address_pins(text string) ![]AddressPin {
	doc := cx.parse(text) or { return error('pins document does not parse: ${err}') }
	mut out := []AddressPin{}
	for node in doc.elements {
		collect_address_pins(node, mut out)!
	}
	return out
}

fn collect_address_pins(node cx.Node, mut out []AddressPin) ! {
	if !node.is_element() {
		return
	}
	el := node.element()
	if el.name == 'pin' {
		mut address := ''
		mut path := ''
		for a in el.attrs {
			if a.name == 'address' {
				address = a.value.str()
			} else if a.name == 'path' {
				path = a.value.str()
			}
		}
		if address == '' {
			return error('a [pin …] carries no address=')
		}
		out << AddressPin{ address: address, path: path }
		return
	}
	for child in el.items {
		collect_address_pins(child, mut out)!
	}
}

// index_tree_addresses walks `tree` and derives the Tier-1 address of every
// CX document in it. Returns address→paths and path→address. A file that
// does not parse is skipped rather than fatal: a tree legitimately holds
// non-document files, and refusing the whole drill because one of them is
// unreadable would make the command useless exactly when it is needed.
fn index_tree_addresses(tree string) (map[string][]string, map[string]string) {
	mut by_address := map[string][]string{}
	mut by_path := map[string]string{}
	for abs in walk_cx_documents(tree) {
		text := os.read_file(abs) or { continue }
		addr := cx.cx_text_hash(text) or { continue }
		rel := tree_relative(tree, abs)
		by_address[addr] << rel
		by_path[rel] = addr
	}
	for _, mut paths in by_address {
		paths.sort()
	}
	return by_address, by_path
}

fn walk_cx_documents(root string) []string {
	mut out := []string{}
	mut stack := [root]
	for stack.len > 0 {
		dir := stack.pop()
		entries := os.ls(dir) or { continue }
		for e in entries {
			p := os.join_path(dir, e)
			if os.is_dir(p) {
				stack << p
			} else if e.ends_with('.cx') || e.ends_with('.cxd') || e.ends_with('.cxs') {
				out << p
			}
		}
	}
	out.sort()
	return out
}

fn tree_relative(tree string, abs string) string {
	prefix := if tree.ends_with('/') { tree } else { tree + '/' }
	if abs.starts_with(prefix) {
		return abs[prefix.len..]
	}
	return abs
}

fn classify_address_pin(p AddressPin, by_address map[string][]string, by_path map[string]string) AddressPinResult {
	if p.address in by_address {
		return AddressPinResult{ pin: p, state: 'resolved' }
	}
	if p.path == '' {
		// Honest about the limit rather than guessing: with no path, a moved
		// document and a deleted one are the same observation.
		return AddressPinResult{
			pin:   p
			state: 'unresolved'
			note:  'no path= on the pin, so a move cannot be told from a deletion'
		}
	}
	if now := by_path[p.path] {
		return AddressPinResult{ pin: p, state: 'moved', now: now }
	}
	return AddressPinResult{ pin: p, state: 'unresolved' }
}

// address_recheck_report_text renders the per-pin verdicts deterministically,
// in the order the pins were declared, then a summary line.
fn address_recheck_report_text(tree string, results []AddressPinResult) string {
	mut b := []string{}
	b << 'cx address recheck — ${results.len} pin(s) against ${tree}'
	mut resolved := 0
	mut moved := 0
	mut unresolved := 0
	for r in results {
		who := if r.pin.path != '' { r.pin.path } else { r.pin.address }
		match r.state {
			'resolved' {
				resolved++
				b << '  resolved    ${who}'
			}
			'moved' {
				moved++
				b << '  moved       ${who}'
				b << '              was ${r.pin.address}'
				b << '              now ${r.now}'
			}
			else {
				unresolved++
				mut line := '  unresolved  ${who}'
				if r.note != '' {
					line += ' — ${r.note}'
				}
				b << line
			}
		}
	}
	b << ''
	b << 'resolved: ${resolved}  moved: ${moved}  unresolved: ${unresolved}'
	if moved > 0 {
		b << 'A moved pin is a DECLARED canonicalization repair (§9.5b) — check the'
		b << 'release artifact\'s [address-migration …] for the class it belongs to.'
	}
	return b.join('\n') + '\n'
}
