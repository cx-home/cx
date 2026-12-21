module cxnet

import cx
import code {
	IoAddr,
	IoBinding,
	IoCond,
	IoEntry,
	cap_guard,
	io_addr_parse,
	io_binding_for,
	io_fail_err,
	mk_err,
	scalar_octets,
	scalar_text,
}

// stdlib_s3_notd_wasm32_emcc.v — the natives beneath cx-platform/s3
// (stdlib/s3.cx; DESIGN-2125 §3.1, piece P4). Each takes the session's root
// (`s3://bucket[/prefix]`) and a path under it, and runs io's s3 carrier
// (io_carrier_s3_notd_wasm32_emcc.v) — one implementation for the module and
// for io's s3:// addresses. The credential is the binding io:bind holds for
// the address (else the AWS_* chain); a refusal carries io's code of its
// situation (§3.5) with the peer's code as cause=.
//
//   s3-list   root path            -> [listing path= complete=true [entry …]…]
//   s3-stat   root path            -> [entry name= kind= size= modified= version=]
//   s3-get    root path            -> [transfer path= size= <octets>]
//   s3-put    root path octets     -> [transfer path= size= version=]  (never replaces: §3.4 F-7)
//   s3-rename root from to         -> [entry …] of the target
//   s3-delete root path            -> null
//   s3-mkdir  root path            -> CXER3412 (s3 has no directories)

pub fn s3_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('s3-') || name !in s3_gated_prims {
		return none
	}
	root := if args.len > 0 { s3_arg_text(args[0]) } else { '' }
	if d := cap_guard('net', '${name} ${root}') {
		return d
	}
	need := if name in ['s3-put', 's3-rename'] { 3 } else { 2 }
	if args.len < need {
		return mk_err('cx-err:CXER0100', 'E_ARG: ${name} expects ${need} arguments')
	}
	path := s3_arg_text(args[1])
	a, b := s3_addr_of(root, path) or { return io_fail_err(name, root, err) }
	c := new_s3_io_carrier()
	where := 's3://${a.host}${a.path}'
	match name {
		's3-list' {
			es := c.list(a, b) or { return io_fail_err('list', where, err) }
			return cx.mk_element(cx.Element{
				name:  'listing'
				attrs: [s3_attr('path', a.path), cx.Attribute{
					name:  'complete'
					value: cx.sv_bool(true)
				}]
				items: es.map(s3_entry_node(it))
			})
		}
		's3-stat' {
			e := c.stat(a, b) or { return io_fail_err('stat', where, err) }
			return s3_entry_node(e)
		}
		's3-get' {
			d := c.read(a, b, 0, -1) or { return io_fail_err('get', where, err) }
			return cx.mk_element(cx.Element{
				name:  'transfer'
				attrs: [s3_attr('path', a.path), s3_attr_int('size', d.len)]
				items: [
					cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_octets(d.bytestr()) }),
				]
			})
		}
		's3-put' {
			d := s3_arg_octets(args[2])
			e := c.write(a, b, d, IoCond{ kind: 'must-not-exist' }) or {
				return io_fail_err('put', where, err)
			}
			return cx.mk_element(cx.Element{
				name:  'transfer'
				attrs: [s3_attr('path', a.path), s3_attr_int('size', d.len),
					s3_attr('version', e.version)]
			})
		}
		's3-rename' {
			to, _ := s3_addr_of(root, s3_arg_text(args[2])) or {
				return io_fail_err('rename', root, err)
			}
			c.rename(a, to, b) or { return io_fail_err('rename', where, err) }
			e := c.stat(to, b) or { return io_fail_err('rename', where, err) }
			return s3_entry_node(e)
		}
		's3-delete' {
			c.remove(a, b) or { return io_fail_err('delete', where, err) }
			return cx.mk_null()
		}
		's3-mkdir' {
			c.mkdir(a, b) or { return io_fail_err('mkdir', where, err) }
			return cx.mk_null()
		}
		else {
			return none
		}
	}
}

// s3_addr_of — the address of `path` under the session root, and the binding
// io:bind holds for it (none: the AWS_* chain). A path climbing out of the
// root is the class 'escape' (file_surface.md §2.1).
fn s3_addr_of(root string, path string) !(IoAddr, IoBinding) {
	if !root.starts_with('s3://') {
		return io_fail('unsupported', 's3', '${root} is not an s3:// root')
	}
	full := root.trim_right('/') + '/' + path.trim_left('/')
	a, _ := io_addr_parse(full)!
	mut b := io_binding_for(full) or { IoBinding{} }
	if b.prefix == '' {
		// no io:bind for it: the session root is the bound root
		b = IoBinding{
			prefix: root.trim_right('/') + '/'
		}
	}
	return a, b
}

fn s3_arg_text(n cx.Node) string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	return ''
}

fn s3_arg_octets(n cx.Node) []u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	return []u8{}
}

fn s3_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_string(v)
	}
}

fn s3_attr_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_int(v)
	}
}

fn s3_entry_node(e IoEntry) cx.Node {
	mut attrs := [s3_attr('name', e.name), cx.Attribute{
		name:      'kind'
		value:     cx.sv_string(if e.kind == 'directory' { 'dir' } else { e.kind })
		has_dtype: true
		dtype:     .atom_type
	}]
	if e.kind == 'file' {
		attrs << s3_attr_int('size', e.size)
	}
	if e.modified != '' {
		attrs << s3_attr('modified', e.modified)
	}
	if e.version != '' {
		attrs << s3_attr('version', e.version)
	}
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
	})
}
