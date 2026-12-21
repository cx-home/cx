module store

import code { mk_err }
import cx

// store_locations_144.v — the places a cx store does NOT live (the operator's
// decisions of 2026-12-05, cx-platform-store#144; store.md §2). Each scheme
// below answers ONE refusal at open, before any capability, dial or build
// check: nothing is reached, so nothing needs a grant, and the answer is the
// same in every build. A FILE at one of these places is read, written and
// updated through cx-stdlib/io (cx-private#2125); a store lives on mem://,
// file:// or s3://, or behind the store service (cx-store://).
const store_retired_locations = {
	'http+dav':  'WebDAV'
	'https+dav': 'WebDAV'
	'ftps':      'ftps'
	'sftp':      'sftp'
	'ftp':       'ftp'
	'http':      'http(s)'
	'https':     'http(s)'
	'sqlite':    'sqlite'
	'postgres':  'postgres'
	'mysql':     'mysql'
}

// store_location_refusal answers the refusal for a scheme a store does not
// live on, or none. The URL it prints never carries a userinfo password.
fn store_location_refusal(scheme string, url string) ?cx.Node {
	where := store_retired_locations[scheme] or { return none }
	return mk_err('cx-err:CXER1100',
		'E_STORE_UNRESOLVED_BACKEND: a cx store does not live on ${where} (${scheme}://, cx-platform-store#144) — read and write files there with cx-stdlib/io; a store lives on mem://, file:// or s3://, or behind cx-store:// (${store_url_redact_userinfo(url)})')
}
