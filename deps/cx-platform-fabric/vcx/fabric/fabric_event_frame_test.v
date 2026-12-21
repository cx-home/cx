module fabric

import cx
import code { bus_attr, bus_attr_int, bus_str, xsp_text_frame_bytes }

// cx-platform-fabric#11 (fabric.md §6, the transient plane's fan-out-now):
// an emit encodes its event frame once per distinct payload and gives each
// live subscriber that frame with the subscriber's own stream id — the bytes
// each subscriber receives are the frame xsp_text_frame_bytes builds for its
// stream (xsp.md §2: version, type, the 8-byte stream id, flags, principal,
// payload). A profile of the 100-subscriber rows had the publisher's reader
// thread 77 % in xsp_text_frame_bytes, once per subscriber.

fn ef_payload(label string, dropped i64) cx.Node {
	mut attrs := [bus_attr('channel', label)]
	if dropped > 0 {
		attrs << bus_attr_int('dropped', dropped)
	}
	return cx.mk_element(cx.Element{
		name:  'channel-value'
		attrs: attrs
		items: [bus_str('a value')]
	})
}

fn test_a_frame_given_another_stream_is_the_frame_encoded_for_it() {
	for label in ['prices', 'tenant/a.b'] {
		for dropped in [i64(0), 1, 70000] {
			p := ef_payload(label, dropped)
			first := xsp_text_frame_bytes('event', 3, p) or { panic('encode') }
			for sid in [i64(0), 1, 2, 3, 255, 256, 65535, 1 << 31, (i64(1) << 56) + 7, 9223372036854775807] {
				want := xsp_text_frame_bytes('event', sid, p) or { panic('encode') }
				got := fs_frame_for_stream(first, sid)
				assert got == want, 'label ${label} dropped ${dropped} stream ${sid}'
			}
			// the cached frame itself is left as it was
			assert first == xsp_text_frame_bytes('event', 3, p) or { panic('encode') }
		}
	}
}

fn test_an_emit_frames_each_distinct_payload_once() {
	mut cache := FsFrameCache{
		val: FsVal{
			has:  true
			node: bus_str('a value')
		}
	}
	subs := [['prices', '0'], ['prices', '0'], ['other', '0'], ['prices', '2'], ['prices', '0']]
	for i, s in subs {
		sid := i64(10 + i)
		b := cache.frame(s[0], s[1].i64(), sid) or { panic('encode') }
		want := xsp_text_frame_bytes('event', sid, ef_payload(s[0], s[1].i64())) or { panic('encode') }
		assert b == want, 'subscriber ${i}'
	}
	assert cache.encoded == 3, 'encoded ${cache.encoded} frames for 3 distinct payloads'
}
