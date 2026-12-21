module code

// ── cx-stdlib/openpgp natives (cx-core-code#158) ─────────────────────────────
//
// The `openpgp-` primitives stdlib/openpgp.cx bottoms out in
// (spec/03-approved/stdlib/openpgp.md). This file holds the ASCII armor of
// RFC 4880 §6: the CRC-24 (§6.1), the armor writer (§6.2) and the reader, whose
// CRC line RFC 9580 §6.1 makes optional. The band (governance.md §9.6):
// CXER7700 E_OPENPGP_MALFORMED … CXER7706 E_OPENPGP_BAD_SIGNATURE (openpgp.md §6).
import cx
import encoding.base64

const openpgp_e_malformed = 'cx-err:CXER7700'

const openpgp_armor_kinds = {
	'message':     'MESSAGE'
	'public-key':  'PUBLIC KEY BLOCK'
	'private-key': 'PRIVATE KEY BLOCK'
	'signature':   'SIGNATURE'
}

// openpgp_crc24 is RFC 4880 §6.1's CRC-24: init 0xB704CE, polynomial 0x1864CFB.
fn openpgp_crc24(data []u8) u32 {
	mut crc := u32(0xB704CE)
	for b in data {
		crc ^= u32(b) << 16
		for _ in 0 .. 8 {
			crc <<= 1
			if crc & 0x1000000 != 0 {
				crc ^= 0x1864CFB
			}
		}
	}
	return crc & 0xFFFFFF
}

fn openpgp_crc_line(data []u8) string {
	c := openpgp_crc24(data)
	return '=' + base64.encode([u8(c >> 16), u8(c >> 8), u8(c)])
}

fn openpgp_err(ecode string, text string) cx.Node {
	name := match ecode {
		openpgp_e_malformed { 'E_OPENPGP_MALFORMED' }
		else { 'E_OPENPGP_OPTION' }
	}
	return mk_err(ecode, '${name}: ${text}')
}

// openpgp_armor writes RFC 4880 §6.2's armor: the header line, an empty line, the base64 body in
// lines of 64 characters, the CRC line and the tail line.
fn openpgp_armor(args []cx.Node) cx.Node {
	data := crypto_arg_bytes(args[0]) or {
		return mk_err('cx-err:CXER0100', '[\$openpgp:armor] data must be bytes')
	}
	k := meta_unwrap(args[1])
	kind := if k.is_scalar_node() && k.scalar_kind() == .atom_type {
		cx.scalar_value_str_public(k.scalar_value())
	} else {
		''
	}
	label := openpgp_armor_kinds[kind] or {
		return mk_err('cx-err:CXER0100', '[\$openpgp:armor] kind must be :message, :public-key, :private-key or :signature')
	}
	body := base64.encode(data)
	mut sb := []string{}
	sb << '-----BEGIN PGP ${label}-----'
	sb << ''
	mut i := 0
	for i < body.len {
		end := if i + 64 < body.len { i + 64 } else { body.len }
		sb << body[i..end]
		i = end
	}
	sb << openpgp_crc_line(data)
	sb << '-----END PGP ${label}-----'
	return cx.mk_string(sb.join('\n') + '\n')
}

// openpgp_dearmor reads an armor: {kind:, headers:, data:}. A CRC line, when present, must match.
fn openpgp_dearmor(args []cx.Node) cx.Node {
	t := meta_unwrap(args[0])
	if !(t.is_scalar_node() && t.scalar_kind() == .string_type) {
		return mk_err('cx-err:CXER0100', '[\$openpgp:dearmor] the armor must be a string')
	}
	text := cx.scalar_value_str_public(t.scalar_value())
	lines := text.replace('\r\n', '\n').split('\n')
	mut at := 0
	for at < lines.len && !lines[at].starts_with('-----BEGIN PGP ') {
		at++
	}
	if at >= lines.len || !lines[at].trim_right(' \t').ends_with('-----') {
		return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] no armor header line (-----BEGIN PGP …-----)')
	}
	label := lines[at].trim_right(' \t').all_after('-----BEGIN PGP ').all_before_last('-----')
	mut kind := ''
	for k, v in openpgp_armor_kinds {
		if v == label {
			kind = k
		}
	}
	if kind == '' {
		return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] unknown armor kind ${label}')
	}
	at++
	mut headers := []MapNativeEntry{}
	for at < lines.len && lines[at].trim_space() != '' {
		line := lines[at]
		if !line.contains(': ') {
			return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] armor header line ${at + 1} is not "Key: value"')
		}
		headers << MapNativeEntry{
			kind:  'string'
			image: line.all_before(': ')
			value: cx.mk_string(line.all_after(': '))
		}
		at++
	}
	at++
	tail := '-----END PGP ${label}-----'
	mut body := []string{}
	mut crc := ''
	mut ended := false
	for at < lines.len {
		line := lines[at].trim_space()
		at++
		if line == tail {
			ended = true
			break
		}
		if line.starts_with('=') && line.len == 5 {
			crc = line
			continue
		}
		body << line
	}
	if !ended {
		return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] no armor tail line (${tail})')
	}
	joined := body.join('')
	data := base64.decode(joined)
	if base64.encode(data).trim_right('=') != joined.trim_right('=') {
		return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] the armor body is not base64')
	}
	if crc != '' && crc != openpgp_crc_line(data) {
		return openpgp_err(openpgp_e_malformed, '[\$openpgp:dearmor] the CRC-24 ${crc} does not match the body (${openpgp_crc_line(data)})')
	}
	atom := cx.mk_atom(kind) or { cx.mk_string(kind) }
	return map_native_rebuild([
		MapNativeEntry{
			kind:  'string'
			image: 'kind'
			value: atom
		},
		MapNativeEntry{
			kind:  'string'
			image: 'headers'
			value: map_native_rebuild(headers)
		},
		MapNativeEntry{
			kind:  'string'
			image: 'data'
			value: crypto_bytes_node(data)
		},
	])
}

// openpgp_gated is each verb's capability (openpgp.md §8): keys, verify and decrypt read the
// clock (a key's and a signature's expiry), encrypt draws its session key and CFB prefix, sign
// reads the clock (the signature's creation time; a v6 salt charges `random` where it is drawn).
// The single row capability_gated_prims() carries; encrypt charges `clock` too, below.
const openpgp_gated = {
	'openpgp-keys':    'clock'
	'openpgp-verify':  'clock'
	'openpgp-decrypt': 'clock'
	'openpgp-encrypt': 'random'
	'openpgp-sign':    'clock'
}

fn openpgp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// the dispatcher offers every builtin name here: a name that is not this module's leaves at
	// once, before any table is read (a per-call map lookup costs every other builtin)
	if !name.starts_with('openpgp-') {
		return none
	}
	if cap := openpgp_gated[name] {
		if d := cap_guard(cap, name) {
			return d
		}
	}
	if name == 'openpgp-encrypt' {
		// the recipients' keys are chosen by their expiry, and a signed message carries its time
		if d := cap_guard('clock', name) {
			return d
		}
	}
	return match name {
		'openpgp-armor' { openpgp_armor(args) }
		'openpgp-dearmor' { openpgp_dearmor(args) }
		'openpgp-keys' { openpgp_keys(args) }
		'openpgp-verify' { openpgp_verify(args) }
		'openpgp-decrypt' { openpgp_decrypt(args) }
		'openpgp-encrypt' { openpgp_encrypt(args) }
		'openpgp-sign' { openpgp_sign(args) }
		else { none }
	}
}
