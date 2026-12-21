module cx

// cx-private#2008 slice 3: the codec table installs every codec but cx through
// a fill (codec.v). Outside the link kit the fill is codec_fill_every, so the
// table holds cx and then every codec_fill_names entry, in that order, as it
// always did; codec_fill_symbols, which `cx build` writes into an executable's
// fill, keeps that order and drops a name the fill does not install.
fn test_the_codec_table_holds_cx_then_every_filled_codec_in_order() {
	mut want := ['cx']
	want << codec_fill_names
	assert codec_table.keys() == want
	for n in codec_fill_names {
		c := codec_lookup(n) or { panic('no codec ${n}') }
		assert c.name == n
	}
}

fn test_codec_fill_symbols_keep_the_table_order() {
	assert codec_fill_symbols({
		'ast':      true
		'json':     true
		'data-bin': true
		'cx':       true
		'nope':     true
	}) == ['cx_codec_json', 'cx_codec_data_bin', 'cx_codec_ast']
	assert codec_fill_symbols(map[string]bool{}) == []string{}
}
