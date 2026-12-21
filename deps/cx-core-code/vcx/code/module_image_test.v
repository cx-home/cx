module code

import cx

// module_image_test.v — cx-private#2051: a module's heads image
// (module_heads_image) decodes to what the heads-only load parses from the
// text — every bundled stdlib module, lib by lib, const by const, head by
// head, lazy field by lazy field — so a built executable that loads from the
// image loads the module the text would have given it.

fn image_heads(name string, src string) ModuleHeads {
	img := module_heads_image(name, src)
	assert img.len > 0, '${name}: the text gives an image'
	return module_heads_from_image(name, src, module_source_digest(src), img) or {
		assert false, '${name}: the image decodes: ${err}'
		ModuleHeads{}
	}
}

fn same_specs(name string, dn string, a []ParamSpec, b []ParamSpec) {
	assert a.len == b.len, '${name}:${dn}: the parameter specs'
	for i, p in a {
		q := b[i]
		assert p.name == q.name && p.is_named == q.is_named && p.is_rest == q.is_rest
			&& p.default_src == q.default_src && p.type_src == q.type_src
			&& p.default_bad == q.default_bad && p.pattern_err == q.pattern_err, '${name}:${dn}: parameter ${p.name}'
	}
}

fn same_heads(name string, parsed map[string]&DefHead, decoded map[string]&DefHead) {
	assert parsed.len == decoded.len, '${name}: ${parsed.len} heads parsed, ${decoded.len} decoded'
	for dn, p in parsed {
		d := decoded[dn] or {
			assert false, '${name}: ${dn} missing from the image'
			continue
		}
		assert (p.scope or { '' }) == (d.scope or { '' }) && p.purity == d.purity
			&& p.has_effects == d.has_effects && p.is_idempotent == d.is_idempotent
			&& p.compensates == d.compensates, '${name}:${dn}: the head'
		assert p.source == d.source, '${name}:${dn}: the def text'
		assert p.self_forward == d.self_forward, '${name}:${dn}: self-forward'
		assert p.start == d.start, '${name}:${dn}: the span start ${p.start} vs ${d.start}'
		// cx-private#2068: a decoded lazy head stays in the image until it is
		// read (lazy_pending); lazy_head decodes it
		pl := p.lazy_head(dn)
		dl := d.lazy_head(dn)
		assert isnil(pl) == isnil(dl), '${name}:${dn}: lazy'
		assert d.lazy_pending() == !isnil(dl), '${name}:${dn}: a decoded lazy head is pending'
		if isnil(pl) {
			continue
		}
		assert pl.params == dl.params && pl.is_variadic == dl.is_variadic
			&& pl.returns_type == dl.returns_type && pl.has_effects == dl.has_effects
			&& pl.declared_impure == dl.declared_impure && pl.is_memo == dl.is_memo, '${name}:${dn}: the lazy head'
		same_specs(name, dn, pl.param_specs, dl.param_specs)
		assert isnil(pl.ext) == isnil(dl.ext), '${name}:${dn}: the ext'
		if !isnil(pl.ext) {
			assert pl.ext.effects_caps == dl.ext.effects_caps, '${name}:${dn}: the effect caps'
		}
	}
}

fn test_every_bundled_module_decodes_to_its_heads_only_load() {
	mut n := 0
	for name in bundled_stdlib_names() {
		src := bundled_stdlib_source(name) or { continue }
		mut table := new_program_module_table()
		mod := load_module(src, name, mut table) or {
			assert false, '${name}: loads: ${err}'
			continue
		}
		if !mod.compact {
			continue
		}
		h := image_heads(name, src)
		assert h.libs.len == mod.libs.len, '${name}: the libs'
		for i, l in mod.libs {
			assert l.resolver_source == h.libs[i].resolver_source && (l.alias or { '' }) == (h.libs[i].alias or {
				''
			}), '${name}: lib ${l.resolver_source}'
		}
		assert h.consts.len == mod.consts.len, '${name}: the consts'
		for cn, c in mod.consts {
			d := h.consts[cn] or {
				assert false, '${name}: const ${cn} missing'
				continue
			}
			assert c.value_source == d.value_source && (c.scope or { '' }) == (d.scope or { '' }), '${name}: const ${cn}'
		}
		same_heads(name, module_sort_heads(mod), h.heads)
		n++
	}
	assert n > 10, 'the bundled stdlib was read (${n} modules)'
}

fn test_an_image_of_another_text_is_refused() {
	src := bundled_stdlib_source('cx-stdlib/map') or {
		assert false, 'cx-stdlib/map is bundled'
		return
	}
	img := module_heads_image('cx-stdlib/map', src)
	assert img.len > 0
	other := src + '\n'
	module_heads_from_image('cx-stdlib/map', other, module_source_digest(other), img) or {
		assert err.msg().contains('not this text'), err.msg()
		return
	}
	assert false, 'an image of another text decoded'
}

fn test_a_text_that_does_not_parse_has_no_image() {
	assert module_heads_image('x', '[?def broken (').len == 0
	assert module_heads_image('x', '[?def a () 1]\n[?def a () 2]').len == 0, 'a name declared twice'
}
