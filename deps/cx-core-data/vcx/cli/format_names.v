module cli

import cx

// format_names.v — the ONE registry-derived answer to "which formats can this
// binary read / write", shared by every profile's CLI.
//
// RULED: CR-3 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1130). This
// function lived in vcx/cmd/main.v, so only the MONOLITH had a registry-derived
// format list; the data profile's `--help` carried a hand-written prose
// sentence instead ("reads and writes CX (and XML/JSON/YAML/TOML/MD/CSV/TSV/
// PSV)"). That sentence was measurably false for months: the data artifact
// could not read json at all (#1126), while its help advertised it — and it
// could not name html/url, which the monolith's derived list DID print,
// because their cores reached the registry through a `code`-populated overlay.
// Prose cannot drift from the registry if there is no prose: both binaries now
// print the same derived lists, and the extraction gate's CLI lane compares
// them across the two artifacts on every run.
//
// The lists are DERIVED, never enumerated: a codec appears under `--from`
// exactly when it has a text parse half and under `--to` exactly when it has a
// text emit half, so the help matches the accepted set by construction. Binary
// codecs (ast/cxcol/data-bin) are absent from both by the same rule — they are
// reached through the projection shorthands, not `--from=`.
pub fn convert_text_format_names(kind string) []string {
	// A preferred display order for the formats a reader expects first; any
	// future codec lands sorted at the end rather than needing an edit here.
	preferred := ['cx', 'xml', 'json', 'yaml', 'toml', 'md', 'csv', 'tsv', 'psv']
	mut avail := []string{}
	for n in cx.codec_names() {
		c := cx.codec_lookup(n) or { continue }
		if kind == 'from' {
			if _ := c.parse {
				avail << n
			}
		} else {
			if _ := c.emit {
				avail << n
			}
		}
	}
	mut out := []string{}
	for p in preferred {
		if p in avail {
			out << p
		}
	}
	mut rest := avail.filter(it !in preferred)
	rest.sort()
	out << rest
	return out
}
