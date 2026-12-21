module cx

// html_url_codec_test.v — RULED: CR-1 (#1126), the Ring-0 half.
//
// This test binary links `cx` and NOTHING ELSE, which is the whole point: the
// registry answers here come from the BASE codec table, with no Ring-1 init()
// having run. Before the move, html and url reached the registry through the
// runtime overlay `code`'s init() populated (#1115) — so this file could not
// have existed, and the shipped artifacts that do not link `code` (the data
// profile's CLI, libcx-core) answered `unknown source format: html` while
// codec.md §4 listed both as full-contract codecs.

fn test_html_and_url_are_in_the_base_codec_table() {
	for fmt in ['html', 'url'] {
		c := codec_table[fmt] or {
			assert false, '${fmt} is not in the BASE codec table'
			continue
		}
		if _ := c.parse {} else {
			assert false, '${fmt} has no text parse half in the base table'
		}
		if _ := c.emit {} else {
			assert false, '${fmt} has no text emit half in the base table'
		}
		// Neither format has a lossless image (conversions.md §0.2), so the
		// flag must refuse BY NAME rather than being accepted as a no-op.
		assert !c.lossless, '${fmt} must not advertise a lossless image'
	}
	// Nothing shipped rides the runtime-extension seam any more.
	assert codec_overlay.codecs.len == 0,
		'the codec overlay is non-empty in a cx-only binary: ${codec_overlay.codecs.keys()}'
}

fn test_html_and_url_convert_with_only_ring0_linked() {
	html_out := convert_by_name('<p>x</p>', 'html', 'cx', false) or {
		assert false, 'html conversion failed: ${err}'
		return
	}
	assert html_out.contains('[p x]'), 'html→cx lost the element: ${html_out}'
	back := convert_by_name('<p>x</p>', 'html', 'html', false) or {
		assert false, 'html round-trip failed: ${err}'
		return
	}
	assert back == '<p>x</p>', 'html round-trip: ${back}'

	url_out := convert_by_name('https://X.io:443/a', 'url', 'cx', false) or {
		assert false, 'url conversion failed: ${err}'
		return
	}
	assert url_out.contains('[host x.io]'), 'url→cx lost the host: ${url_out}'
	assert url_out.contains("[port '443']"), 'url→cx lost the port: ${url_out}'
	url_back := convert_by_name('https://X.io:443/a', 'url', 'url', false) or {
		assert false, 'url round-trip failed: ${err}'
		return
	}
	// :443 is the https default port — the canonicalizing build drops it (§4.3).
	assert url_back == 'https://x.io/a', 'url round-trip: ${url_back}'
}

fn test_html_and_url_cores_speak_bang_errors_only() {
	// RULED: CR-2 — a Ring-0 core NEVER builds an err element (mk_err fires the
	// §9.6 raise-stage observe hook, evaluator territory). Both cores raise the
	// TF-9 contract shape instead, so the first whitespace-delimited token is
	// the code the Ring-1 boundary splits off.
	if _ := url_parse_impl('https:///a', UrlParseOpts{ model: 'rfc3986' }) {
		assert false, 'an empty-host https URL must refuse'
	} else {
		assert err.msg().starts_with('${url_err_malformed_code} E_URL_MALFORMED: '),
			'url refusal shape: ${err.msg()}'
	}
	if _ := url_build_impl(UrlParts{ has_host: true, host: 'x.io' }, true) {
		assert false, 'an authority without a scheme must refuse'
	} else {
		assert err.msg().starts_with('${url_err_scheme_code} E_URL_SCHEME_REQUIRED: '),
			'url build refusal shape: ${err.msg()}'
	}
	deep := '<div>'.repeat(65) + 'x' + '</div>'.repeat(65)
	if _ := html_parse_roots(deep) {
		assert false, 'html nesting past the shared bound must refuse'
	} else {
		assert err.msg().starts_with('${html_err_parse_code} E_HTML_PARSE_FAILED: '),
			'html refusal shape: ${err.msg()}'
	}
}
