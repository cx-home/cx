module code

import cx
import strings

// render_plain.v — https://github.com/cx-home/cx-core-code/issues/422: render_canonical of a
// large element allocated 12x its text (a 12,000-child index: 22.3 MB for 1.86 MB). Every
// element rendered its own builder and copied it into its parent's, every quoted attribute value
// was a string of its own, every metadata accessor's `none` was an allocation, and the root's
// builder doubled its way past the text and then copied it out.
//
// A PLAIN tree — every element without metadata or a table, with no marker name, and with only
// elements in its body — is written here in one pass into one builder sized to the text before
// it is written, and that builder's bytes become the answer. The bytes are render_element's for
// that shape, piece for piece: `[`, the name, each attribute as render_element writes it (a typed
// one by cx_attr_scalar, any other as name=value with the render lane's quote chooser), a space
// and each child, `]`. Any other node takes render_node, as before.

// render_plain_ok reports whether `e` and every element under it is plain
fn render_plain_ok(e &cx.Element) bool {
	if !isnil(e.meta) || !isnil(e.table) {
		return false
	}
	name := e.name
	if name == '' || name.starts_with('cx:') || name == secret_marker_name
		|| name == meta_marker_name || name == cx_seq_name || name == cx_arr_name
		|| name.starts_with(cx_slot_prefix) {
		return false
	}
	for it in e.items {
		if !it.is_element() || !render_plain_ok(it.element()) {
			return false
		}
	}
	return true
}

// render_plain_size is at least the length of a plain element's rendering when no attribute
// value needs an escape (one that does only grows the builder)
fn render_plain_size(e &cx.Element) int {
	mut z := 2 + e.name.len
	for a in e.attrs {
		z += 2 + a.name.len
		if a.has_dtype || !isnil(a.meta) || a.is_ref {
			z += 24
		}
		z += if a.value.is_string() { a.value.string_value().len + 2 } else { 24 }
	}
	for it in e.items {
		z += 1 + render_plain_size(it.element())
	}
	return z
}

// render_plain_to writes render_element(*e) for a plain `e`
fn render_plain_to(mut b strings.Builder, e &cx.Element) {
	b.write_u8(`[`)
	b.write_string(e.name)
	for a in e.attrs {
		b.write_u8(` `)
		// attr_needs_typed_render asks data_type(), whose `none` is an allocation: an attribute
		// with neither an inline type nor metadata has none and is not typed
		if (a.has_dtype || !isnil(a.meta)) && attr_needs_typed_render(a) {
			b.write_string(cx.cx_attr_scalar(a))
			continue
		}
		b.write_string(a.name)
		b.write_u8(`=`)
		render_plain_attr_value(mut b, a.value)
	}
	for it in e.items {
		b.write_u8(` `)
		render_plain_to(mut b, it.element())
	}
	b.write_u8(`]`)
}

// render_plain_attr_value writes render_attr_value(v), a quoted string in place
fn render_plain_attr_value(mut b strings.Builder, v cx.ScalarValue) {
	if v.kind() == .string_kind {
		s := v.string_value()
		if needs_quoted_attr(s) {
			cx.cx_write_choose_quote_render(s, mut b)
		} else {
			b.write_string(s)
		}
		return
	}
	render_attr_value_to(mut b, v)
}

// render_plain answers render_element(*e) for a plain `e`, the builder's bytes taken as the
// string (the builder is not used again)
fn render_plain(e &cx.Element) string {
	mut b := strings.new_builder(render_plain_size(e) + 1)
	render_plain_to(mut b, e)
	b.write_u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}
