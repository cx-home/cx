// text_hash_doc_test.v — cx-core-data#70: cx_text_hash_doc answers the
// cx_text_hash address and the input's parse from one parse. The address is
// byte-identical to cx_text_hash for every input, and the Document emits as a
// fresh parse of the input does — for an already-canonical input (the one-parse
// path) and for every other shape (the second-parse path), so a canonical pass
// that rewrites a shared node in place never reaches the caller's tree.
module cx

const thd_inputs = [
	// already strict-canonical: the one-parse path
	"[doc id=1 [title 'a'] [n 3]]\n",
	"[doc id=1 [title 'a'] [n 3]]",
	'[put [doc name=alpha [tags (a b c)] [m {a: 1 b: 2}]]]',
	// not canonical: a comment, an unsorted map, an offset datetime, an anchor
	"[doc [# a comment #] [n 3]]\n",
	'[doc ; note\n [n 3]]\n',
	'[doc [m {b: 2 a: 1}]]',
	'[doc [at 2026-10-10T08:00:00+02:00]]',
	'[doc [base &b x=1] [use *b y=2]]',
	'[doc [n::int 3]]',
	// render_canonical's spelling (cx-platform-store#17): quoted where strict
	// canonical is bare — not canonical, but no pass touches its parse
	"[like w='1' i='5' body='reaction-payload-5']",
	"[like w='1' [p 'x' 3] [q]]",
	// not canonical and a pass writes through the parse's own nodes
	"[like at='2026-10-10T08:00:00+02:00']",
	"[like at='08:00:00.500']",
	"[doc [base #b] [use r=@b]]",
	"[doc xmlns:h='urn:h' [h:p 'x']]",
	"[doc [s (b a)] [m {b: 2 a: 1}]]",
	// several documents: the stream's address, the first parse's error or tree
	'[a 1]\n---\n[b 2]\n',
]

fn test_the_address_is_cx_text_hash_and_the_tree_is_the_inputs_parse() {
	for src in thd_inputs {
		want := cx_text_hash(src) or {
			// an input cx_text_hash refuses is refused alike
			if _, _ := cx_text_hash_doc(src) {
				assert false, 'cx_text_hash refuses ${src} and cx_text_hash_doc answered'
			}
			continue
		}
		got_hash, got_doc := cx_text_hash_doc(src) or {
			// a multi-document stream hashes but does not parse as one document
			if _ := parse(src) {
				assert false, 'cx_text_hash_doc refused ${src}: ${err}'
			}
			continue
		}
		assert got_hash == want, 'address differs for ${src}: ${got_hash} vs ${want}'
		fresh := parse(src) or { panic(err) }
		assert emit_cx(got_doc) == emit_cx(fresh), 'tree differs from a fresh parse for ${src}:\n${emit_cx(got_doc)}\nvs\n${emit_cx(fresh)}'
	}
}

fn test_a_canonical_input_is_parsed_once() {
	// the input equals its strict-canonical text, so the returned tree is the
	// parse that fed the hash: hashing it again must not move the address
	raw := "[doc id=1 [title 'a'] [m {b: 2 a: 1}] [# note #]]"
	src := (cx_text_canonical(raw) or { panic(err) }).trim_right('\n')
	canon := cx_text_canonical(src) or { panic(err) }
	assert canon.trim_right('\n') == src, 'strict canonical is a fixed point'
	h, d := cx_text_hash_doc(src) or { panic(err) }
	assert h == cx_text_hash(emit_cx(d)) or { panic(err) }
}

// cx-platform-store#17: which parsed shapes the strict-canonical passes leave
// untouched (the one-parse path for a text that is not its own canonical form)
fn test_the_passes_leave_a_plain_record_untouched() {
	for src in ["[like w='1' i='5' body='reaction-payload-5']", "[like w='1' [p 'x' 3] [q]]",
		'[a [b [c 1 2.5 true]]]', '[doc x::int=3]', '[doc n=3 b=true]', '[doc n=-7 m=0]',
		"[entry seq=1 tenant=acme ts='1970-01-01T00:00:01Z' payload='sha2-256:1c28']"] {
		d := parse(src) or { panic(err) }
		assert canonical_passes_leave_parse(d), src
	}
	for src in ["[like at='2026-10-10T08:00:00+02:00']", "[like at='08:00:00.500']",
		'[doc [base #b] [use r=@b]]', "[doc xmlns:h='urn:h' [h:p 'x']]",
		'[doc [m {b: 2 a: 1}]]', '[doc [base &b x=1] [use *b y=2]]', '[doc [n::int 3]]',
		'[doc [# raw #]]', '[doc f=2.5]'] {
		d := parse(src) or { panic(err) }
		assert !canonical_passes_leave_parse(d), src
	}
}
