module code

import cx

// transport_refusal.v — how a DIALING stdlib verb answers a fault it did not
// cause (RULED: 1408-a §1 and §2).
//
// Two rules, and one shape for both:
//
//   §2 A CAPABILITY DENIAL propagates UNCHANGED. `security.md` §2 puts the
//      `CXER0271` raise at the EFFECT POINT, and every module spec that gates
//      a verb on `net` says the verb raises `CXER0271` — `oidc.md` §8/§9,
//      `crypto.md` §7. Wrapping it makes the operator read a token-exchange
//      or a JWKS-fetch failure to learn they were missing `--allow-net`.
//
//   §1 Any OTHER fault gets a REAL message — the module's own `E_…` word, what
//      it was doing, and the cause's own text — with the cause still chained.
//      `mk_err_with_cause` is deliberately NOT used: its `'panic'` message is
//      the §9.2 postfix-panic converter's and is correct only there.
//
// The callers are `cx-stdlib/oidc` (discover, complete, refresh,
// client-credentials, userinfo) and `cx-stdlib/crypto` (jwks-fetch).

// transport_refusal wraps `e` unless `e` is the capability denial, which is
// returned as it came.
fn transport_refusal(err_code string, prefix string, what string, e cx.Node) cx.Node {
	if err_field_str(e, 'code') == cap_denied_code {
		return e
	}
	cause_msg := err_field_str(e, 'message')
	msg := if cause_msg != '' {
		'${prefix}: ${what} — ${cause_msg}'
	} else {
		'${prefix}: ${what}'
	}
	return err_caused(err_code, msg, e)
}

// err_caused builds `[err code=… message=… [cause <cause>]]` — a refusal a
// reader can act on, with the answer that caused it still attached.
fn err_caused(err_code string, message string, cause cx.Node) cx.Node {
	out := cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of(err_code)
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of(message)
			},
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'cause'
				items: [cause]
			}),
		]
	})
	fire_raise_observe(out) // §9.6 raise-stage observe (error_hooks.v)
	return out
}

// err_field_str reads a scalar attribute off an `[err …]`, '' when absent.
fn err_field_str(e cx.Node, name string) string {
	if e.is_element() {
		if sv := e.element().attr_val(name) {
			return cx.scalar_value_str_public(sv)
		}
	}
	return ''
}
