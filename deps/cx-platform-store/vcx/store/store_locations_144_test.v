module store

import code
import cx

// store_locations_144_test.v — cx-platform-store#144 (the operator's decisions
// of 2026-12-05): a store does not live on these schemes. Each open answers
// CXER1100 naming #144, with NO grant at all (the refusal comes before the net
// gate, so an ungranted caller gets the same answer as a granted one), and a
// password in the URL never reaches the message. The places a store does live
// are not refused here.

const loc144_refused = ['http+dav', 'https+dav', 'ftps', 'sftp', 'ftp', 'http', 'https', 'sqlite', 'postgres', 'mysql']

const loc144_kept = ['mem', 'file', 's3', 'cx-store', 'cx-store+xsp', 'cx-store+grpc']

fn loc144_attr(n cx.Node, name string) string {
	if n.is_element() && n.element().name == 'err' {
		for a in n.element().attrs {
			if a.name == name {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

fn test_every_refused_location_answers_1100_naming_144_without_a_grant() {
	code.caps_set_empty()
	defer {
		code.caps_set_all()
	}
	for s in loc144_refused {
		assert s in store_retired_locations, '${s}:// must be in store_retired_locations'
		for prefix in ['', 'document+'] {
			url := '${prefix}${s}://cx:hunter2@h.example.invalid/dir/'
			r := store_open_impl(url, '', '', false, true, map[string]string{})
			assert loc144_attr(r, 'code') == 'cx-err:CXER1100', '${url}: got ${loc144_attr(r, 'code')}'
			msg := loc144_attr(r, 'message')
			assert msg.contains('cx-platform-store#144'), '${url}: ${msg}'
			assert !msg.contains('hunter2'), '${url}: the password reached the message: ${msg}'
		}
	}
	assert store_retired_locations.len == loc144_refused.len, 'store_retired_locations holds a scheme this test does not name'
}

fn test_the_places_a_store_lives_are_not_refused() {
	for s in loc144_kept {
		if _ := store_location_refusal(s, '${s}://h/dir/') {
			assert false, '${s}:// is a store location and must not be refused'
		}
	}
}
