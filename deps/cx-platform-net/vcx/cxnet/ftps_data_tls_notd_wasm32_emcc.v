module cxnet

import net
import net.mbedtls

// ftps_data_tls_notd_wasm32_emcc.v — one FTPS session across the control
// and data channels, for both ftps clients here: cx-platform/ftp's natives
// (stdlib_ftp_notd_wasm32_emcc.v) and io's ftps carrier
// (io_carrier_ftp_notd_wasm32_emcc.v)
// (https://github.com/cx-home/cx-platform-net/issues/30, DESIGN-30 §4 / S2).
//
// A server under vsftpd's default require_ssl_reuse=YES accepts a data
// channel only when its TLS handshake RESUMES the control channel's session
// ("522 SSL connection failed: session reuse required" otherwise). So the
// control channel is built with keep_session (TLS 1.2: the negotiated
// session; TLS 1.3: the newest ticket the server sent), and every data
// dial offers a copy of it. A server that gave no session (reuse off, no
// tickets) gets a fresh handshake, as before.

// ftps_control_tls — the control channel's client handshake, keeping its
// session for the data channels.
fn ftps_control_tls(cfg mbedtls.SSLConnectConfig, name string, mut tcp net.TcpConn) !&mbedtls.SSLConn {
	mut ssl := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		...cfg
		keep_session: true
	})!
	ssl.connect(mut tcp, name)!
	return ssl
}

// ftps_data_tls — a data channel's client handshake on `tcp`, offering the
// control channel's session when it has one.
fn ftps_data_tls(control &mbedtls.SSLConn, cfg mbedtls.SSLConnectConfig, name string, mut tcp net.TcpConn) !&mbedtls.SSLConn {
	mut offered := &mbedtls.SSLSession(unsafe { nil })
	if !isnil(control) {
		mut ctl := unsafe { control }
		offered = ctl.session() or { &mbedtls.SSLSession(unsafe { nil }) }
	}
	defer {
		if !isnil(offered) {
			offered.free()
		}
	}
	mut ssl := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		...cfg
		keep_session: false
		resume:       offered
	})!
	ssl.connect(mut tcp, name)!
	return ssl
}

// ftps_reuse_refusal — the message of a 522 on a data channel (CXER6801)
fn ftps_reuse_refusal(path string, reply string) string {
	return '${path}: the peer requires the data channel to resume the control channel\'s TLS session (session reuse; vsftpd require_ssl_reuse) and refused it: ${reply}'
}
