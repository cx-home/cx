module fabric

import code { bus_attr, bus_null, bus_str, xsp_text_frame_bytes }
import cx

// cx-platform-fabric#11 (the transient rows' messages per second): a reply or
// event frame the fabric sends is built as octets from its canonical payload
// text (fs_text_frame_bytes: xsp_frame_octets, the layout xsp_encode_one
// answers), byte for byte the frame xsp_text_frame_bytes builds — which
// encodes it as a bytes value imaged in hex and decodes the hex back for the
// socket. On box-p (release d8c7b15a3, a 200k-event 1 KB rate pass) that
// round trip was ~23 % of the publisher's reader thread, the one thread the
// rate rows are bound by (macOS sample, state/f11c/r5x/prof-M.txt).

fn test_a_text_frame_is_the_octets_xsp_text_frame_bytes_encodes() {
	payloads := [bus_null(), bus_str('value-1'), bus_str('x'.repeat(1024)),
		cx.mk_element(cx.Element{
			name:  'channel-value'
			attrs: [bus_attr('channel', 'coord/f')]
			items: [bus_str('v "quoted" \\ é')]
		})]
	for ftype in ['reply', 'event', 'error'] {
		for stream in [i64(0), 1, 9, 1000000001, 9223372036854775807] {
			for p in payloads {
				want := xsp_text_frame_bytes(ftype, stream, p) or { panic('no frame') }
				got := fs_text_frame_bytes(ftype, stream, p) or { panic('no octets') }
				assert got == want, '${ftype} stream ${stream}: ${got.len} bytes vs ${want.len}'
			}
		}
	}
}
