module cx

// json_parse_bytes_test.v — the bytes one strict JSON parse allocates
// (cx-core-data#91, cx-private#1923's json-codec 1 KB row): the 1,122-byte
// customer page (5 customers of 9 keys, each with a 3-key address and a tags
// array, in a 3-key page) parsed warm, so its shapes are the pooled scratch's
// already. The collector's monotone allocated-bytes count (requested bytes, every
// thread's) is read around 2,000 parses; the least of three rounds is taken.
//
// The bar is the slim shaped record's (ShapedMap 16 B where a record was a whole
// 88-byte MapNode): 11 records on the page.
// Measured (V 6323f0d, -gc e, least of 3 x 2000): 4,366 B a parse before it, 3,442 after.
const json_parse_bytes_bar = 3700.0

const json_bytes_page = '{"count":5,"items":[{"active":false,"address":{"city":"Lagos","postcode":"AB13 1CD","street":"8 High Street"},"balance":7919,"email":"c1@example.com","id":1,"name":"Customer 1","score":9.25,"tags":["tag-1","tag-2"],"tier":"silver"},{"active":false,"address":{"city":"Lima","postcode":"AB26 2CD","street":"15 High Street"},"balance":15838,"email":"c2@example.com","id":2,"name":"Customer 2","score":18.5,"tags":["tag-2","tag-4","tag-6"],"tier":"gold"},{"active":true,"address":{"city":"Lyon","postcode":"AB39 3CD","street":"22 High Street"},"balance":23757,"email":"c3@example.com","id":3,"name":"Customer 3","score":27.75,"tags":["tag-3"],"tier":"platinum"},{"active":false,"address":{"city":"Leeds","postcode":"AB52 4CD","street":"29 High Street"},"balance":31676,"email":"c4@example.com","id":4,"name":"Customer 4","score":37.0,"tags":["tag-4","tag-8"],"tier":"bronze"},{"active":false,"address":{"city":"Lisbon","postcode":"AB65 5CD","street":"36 High Street"},"balance":39595,"email":"c5@example.com","id":5,"name":"Customer 5","score":46.25,"tags":["tag-5","tag-10","tag-15"],"tier":"silver"}],"kind":"customer-page"}'

fn json_page_parse_bytes() f64 {
	n := 2000
	mut least := f64(-1)
	for _ in 0 .. 3 {
		before := gc_total_allocated()
		for _ in 0 .. n {
			_ = json_parse_strict_value(json_bytes_page, JsonParseOpts{}) or { panic(err.msg()) }
		}
		per := f64(gc_total_allocated() - before) / f64(n)
		if least < 0 || per < least {
			least = per
		}
	}
	return least
}

fn test_a_parse_of_the_1kb_page_allocates_under_the_slim_record_bar() {
	assert gc_total_allocated() > 0, 'no collector meters allocation'
	assert json_bytes_page.len == 1122
	// warm: the page's shapes made once, on the pooled scratch
	for _ in 0 .. 3 {
		_ = json_parse_strict_value(json_bytes_page, JsonParseOpts{}) or { panic(err.msg()) }
	}
	per := json_page_parse_bytes()
	eprintln('json_parse_bytes: ${per:.1f} B a parse of the 1,122-byte page')
	assert per <= json_parse_bytes_bar, 'a parse of the 1 KB page allocated ${per:.1f} B (bar ${json_parse_bytes_bar})'
}

// json_shaped_records is every shape-shared record on the parsed page: the
// items that share the customer shape and the addresses that share theirs.
fn json_shaped_records(v Node) []Node {
	mut out := []Node{}
	items_v := v.map_get('items') or { panic('items') }
	items := if items_v.is_array_node() { items_v.array_node().items } else { items_v.element().items }
	for it in items {
		if it.map_is_shaped() {
			out << it
		}
		a := it.map_get('address') or { panic('address') }
		if a.map_is_shaped() {
			out << a
		}
	}
	return out
}

// cx-core-data#91: reading a shaped record's values allocates nothing — the
// answer is a view of the record's own storage. The JSON writer reads every
// record this way, so a byte here is a byte per record per emit (core's emit of
// the 1 KB page went 1,205 -> 1,277 B at D2, 9 B for each of its eight shared
// records).
fn test_reading_a_shaped_records_values_allocates_nothing() {
	v := json_parse_strict_value(json_bytes_page, JsonParseOpts{}) or { panic(err.msg()) }
	recs := json_shaped_records(v)
	eprintln('json_shaped_records: ${recs.len} shared records on the page')
	assert recs.len >= 4, '${recs.len} shared records on the page'
	mut want := 0
	for r in recs {
		want += r.map_len()
	}
	mut seen := 0
	before := gc_total_allocated()
	for _ in 0 .. 1000 {
		for r in recs {
			seen += r.map_shaped_vals().len
		}
	}
	got := gc_total_allocated() - before
	assert seen == 1000 * want
	assert got == 0, 'reading ${recs.len} records\' values 1,000 times allocated ${got} B'
}
