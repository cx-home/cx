module code

import cx

// module_fetch — the Phase-2.14 live HTTPS module transport
// (spec code.md §12.1.3 / lockfile.md §5; remediation register R3.12,
// RULED (b) 2026-08-09). Rides the http-client pack by file suffix:
// an engine composed without the pack never compiles this file and
// module_fetch_transport refuses there instead — the on-disk cache and
// pre-registered pinned sources need no network and stay loadable.
//
// TLS verification is ALWAYS on for module fetches: this path passes no
// TLS knob whatsoever (HttpReqOpts defaults verify), the scheme is
// asserted https:// here as defense in depth, and http:// resolvers were
// already refused at parse (CXER0208). The fetch is capability-gated on
// `net` like every other outbound request.
fn module_fetch_https_live(url string) !string {
	if !url.starts_with('https://') {
		return error('MODULE_FETCH_TRANSPORT: refusing non-https module url `${url}` (TLS always on, code.md §12.1.3)')
	}
	// A denied grant is a CAPABILITY refusal (MODULE_CAP_DENIED -> CXER0271,
	// the code a denied path-form read already reads), not a fetch failure;
	// every other way the GET fails is MODULE_FETCH_TRANSPORT -> CXER0219
	// E_LIB_FETCH_FAILED. Both read CXER0210, the import-cycle code, before
	// (https://github.com/cx-home/cx-core-code/issues/357).
	host := url.all_after('https://').all_before('/').all_before('?').all_before('#')
	if _ := cap_guard('net', 'module https fetch ${url}') {
		return error('MODULE_CAP_DENIED: E_CAP_DENIED: net capability required to fetch the library `${url}`; none granted (grant via --allow-net=${host})')
	}
	r := http_do_single('GET', url, [][]string{}, []u8{}, HttpReqOpts{})
	if r.is_element() {
		r_el := r.element()
		if r_el.name == 'err' {
			text := render_canonical(r)
			if err_code_of(r) == cap_denied_code || text.contains('CXER0271') {
				return error('MODULE_CAP_DENIED: E_CAP_DENIED: net to ${host} is not granted — the library `${url}` is fetched from it (grant via --allow-net=${host}): ${text}')
			}
			return error('MODULE_FETCH_TRANSPORT: GET ${url}: ${text}')
		}
		if r_el.name == 'response' {
			status := (r_el.attr('status')).int()
			if status != 200 {
				return error('MODULE_FETCH_TRANSPORT: GET ${url} answered status ${status} (only 200 loads a module)')
			}
			for it in r_el.items {
				if it.is_element() && it.element_head().name == 'body' && it.element().items.len == 1 {
					it_el := it.element()
					b := it_el.items[0]
					if b.is_scalar_node() {
						v := b.scalar_value()
						if v.is_string() {
							// the client answers the body as a bytes value
							// (its `0x…` image, cx-core-code#77): the module's
							// text is its octets, never that image
							// (https://github.com/cx-home/cx-core-code/issues/347)
							return scalar_text(b, v)
						}
					}
				}
			}
			return error('MODULE_FETCH_TRANSPORT: GET ${url}: response carries no body')
		}
	}
	return error('MODULE_FETCH_TRANSPORT: GET ${url}: malformed transport reply')
}
