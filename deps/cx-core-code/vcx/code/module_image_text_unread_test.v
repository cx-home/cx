module code

// module_image_text_unread_test.v — https://github.com/cx-home/cx-core-code/issues/456
// (connector 61's peak: the cx binary's own text made resident): a module
// scope filled from its image parsed each [?lib] and [?const] from its span
// of the module text (module_heads_from_image), so the six 16 KB pages of the
// connector and audit texts that hold them stayed resident in every run. The
// image carries those forms' own few bytes now: a fill from the image answers
// the libs and consts the text declares without reading the text. The row: a
// text whose [?lib] and [?const] bytes differ (same length, same digest
// handed in) still fills the libs and consts of the text the image was made of.

fn test_a_fill_from_the_image_reads_no_lib_or_const_text() {
	name := 'cx-test/zzq-unread'
	src := "[?lib 'cx-stdlib/strings' as=sa]\n[?const k 41]\n[?def f () [+ \$k 1]]\n"
	img := module_heads_image(name, src)
	assert img.len > 0, 'the text has an image'
	digest := module_source_digest(src)
	want := module_heads_from_image(name, src, digest, img) or { panic(err) }
	assert want.libs.len == 1 && want.consts.len == 1
	// the same text with its [?lib] alias and [?const] value changed in place
	other := src.replace('as=sa]', 'as=sb]').replace('[?const k 41]', '[?const k 97]')
	assert other.len == src.len && other != src
	got := module_heads_from_image(name, other, digest, img) or { panic(err) }
	assert got.libs.str() == want.libs.str(), 'the [?lib] was parsed from the text: ${got.libs} / ${want.libs}'
	gk := got.consts['k'] or { panic('no const k') }
	wk := want.consts['k'] or { panic('no const k') }
	assert gk.value_source == wk.value_source, 'the [?const] was parsed from the text: ${gk.value_source} / ${wk.value_source}'
	assert gk.name == 'k' && wk.value_source == '41'
	// the def heads still come from the image as before
	assert 'f' in got.heads
}
