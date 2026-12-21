module cxnet

import encoding.base64

// webpush_test.v — cx-platform-xap#21: RFC 8291's own example (§5, Appendix A)
// byte for byte, the user agent's decrypt, the RFC 8292 VAPID value, and the
// refusals.

const wp_rfc_plain = 'V2hlbiBJIGdyb3cgdXAsIEkgd2FudCB0byBiZSBhIHdhdGVybWVsb24'
const wp_rfc_as_private = 'yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw'
const wp_rfc_as_public = 'BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8'
const wp_rfc_ua_private = 'q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94'
const wp_rfc_ua_public = 'BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4'
const wp_rfc_salt = 'DGv6ra1nlYgDCS1FRnbzlw'
const wp_rfc_auth = 'BTBZMqHH6r4Tts7J_aSIgg'
const wp_rfc_body = 'DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN'

fn b64u(s string) []u8 {
	return base64.url_decode(s)
}

fn test_the_rfc_8291_example_encrypts_byte_for_byte() {
	assert webpush_public_of(b64u(wp_rfc_as_private))! == b64u(wp_rfc_as_public)
	assert webpush_public_of(b64u(wp_rfc_ua_private))! == b64u(wp_rfc_ua_public)
	body := webpush_encrypt(b64u(wp_rfc_ua_public), b64u(wp_rfc_auth), b64u(wp_rfc_plain),
		WebPushKey{ d: b64u(wp_rfc_as_private) }, b64u(wp_rfc_salt), 4096)!
	assert base64.url_encode(body) == wp_rfc_body
}

fn test_the_user_agent_decrypts_the_rfc_example_and_a_fresh_message() {
	plain := webpush_decrypt(b64u(wp_rfc_ua_private), b64u(wp_rfc_ua_public), b64u(wp_rfc_auth),
		b64u(wp_rfc_body))!
	assert plain.bytestr() == 'When I grow up, I want to be a watermelon'
	ua := webpush_keypair()!
	auth := [u8(1), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
	a := webpush_encrypt(ua.q, auth, 'goal scored'.bytes(), WebPushKey{}, []u8{}, 4096)!
	b := webpush_encrypt(ua.q, auth, 'goal scored'.bytes(), WebPushKey{}, []u8{}, 4096)!
	assert a[..16] != b[..16], 'a fresh salt per message'
	assert a[21..86] != b[21..86], 'a fresh sender key per message (RFC 8291 §4)'
	assert webpush_decrypt(ua.d, ua.q, auth, a)!.bytestr() == 'goal scored'
	mut bad := auth.clone()
	bad[0] = 99
	webpush_decrypt(ua.d, ua.q, bad, a) or {
		assert err.msg().contains('does not authenticate')
		return
	}
	assert false, 'a wrong auth secret must not decrypt'
}

fn test_the_refusals() {
	ua := webpush_keypair()!
	auth := []u8{len: 16, init: 7}
	webpush_encrypt(ua.q, auth, []u8{len: 4080}, WebPushKey{}, []u8{}, 4096) or {
		assert err.msg().contains('does not fit one 4096-byte record')
		mut off := ua.q.clone()
		off[64] ^= 1
		webpush_encrypt(off, auth, 'x'.bytes(), WebPushKey{}, []u8{}, 4096) or {
			assert err.msg().contains('not a point on the curve')
			webpush_encrypt(ua.q, auth[..8], 'x'.bytes(), WebPushKey{}, []u8{}, 4096) or {
				assert err.msg().contains('auth secret is 16 bytes')
				return
			}
		}
	}
	assert false, 'each malformed input refuses'
}

fn test_a_vapid_value_verifies_against_its_own_key() {
	k := webpush_keypair()!
	v := webpush_vapid('https://push.example.net', 'mailto:ops@example.com', 1760000000, k)!
	assert v.starts_with('vapid t=')
	assert v.contains(', k=${base64.url_encode(k.q)}')
	claims := webpush_vapid_verify(v)!
	assert claims == '{"aud":"https://push.example.net","exp":1760000000,"sub":"mailto:ops@example.com"}'
	other := webpush_keypair()!
	forged := v.all_before(', k=') + ', k=' + base64.url_encode(other.q)
	webpush_vapid_verify(forged) or {
		assert err.msg().contains('does not verify')
		return
	}
	assert false, 'a value under another key must not verify'
}
