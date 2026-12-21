module store

import code { render_canonical }
import cx
import os
import sync

// cx-platform-store#188 (DESIGN-188 step 1, judge's owed pins): the wires with no rig named in
// the READY stay as named. An s3:// mount has no daemon, and its journal never takes the run
// lane, so it holds no entry a wire could fail to name (jrn_run_lane_takes keeps every remote
// mount off the lane); the http store plane is retired, so store_remote_parse refuses an
// http(s):// store url at open. Each pin has a control that reads the other answer, so a pin
// that passes for the wrong reason fails here.

fn sl188p_event() cx.Node {
	return (cx.parse('[ev k=1]') or { panic('parse') }).elements[0]
}

fn sl188p_store(url string, backend string, rb &RemoteBackend) &MemStore {
	return &MemStore{
		url:         url
		backend:     backend
		encoding:    'cxbin'
		compression: 'none'
		is_open:     true
		op_lock:     sync.new_mutex()
		remote:      rb
	}
}

fn test_188_an_s3_mount_journal_takes_the_documents_form() {
	old_lane := g_jrn_run_lane
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = old_lane
	}
	for k, v in {
		'AWS_ACCESS_KEY_ID':     'sl188'
		'AWS_SECRET_ACCESS_KEY': 'sl188'
		'AWS_S3_ENDPOINT':       'http://127.0.0.1:9'
	} {
		os.setenv(k, v, true)
	}
	rb, err, ok := store_remote_parse('s3://sl188-bucket/j/')
	assert ok && rb != unsafe { nil }, 'cx-platform-store#188 pin: s3:// parses to a remote backend: ${render_canonical(err)}'
	j := &Journal{
		hash_algo: 'sha2-256'
	}
	ev := sl188p_event()
	// control: the same journal on a local mem:// store takes the lane
	mem := sl188p_store('mem://sl188-pin', 'mem', unsafe { nil })
	assert jrn_run_lane_takes(j, mem, 'vendor/records', false, ev), 'cx-platform-store#188 pin control: a mem:// journal takes the run lane'
	s3 := sl188p_store('s3://sl188-bucket/j/', 's3', rb)
	for stream in [jrn_default_stream, 'vendor/records'] {
		assert !jrn_run_lane_takes(j, s3, stream, false, ev), 'cx-platform-store#188 pin: an s3:// mount journal (stream ${stream}) takes the documents form, never the run lane'
	}
}

fn test_188_store_remote_parse_refuses_an_http_store_url() {
	for url in ['cx-store+http://127.0.0.1:7/s/', 'cx-store+https://127.0.0.1:7/s/', 'http://127.0.0.1:7/s/'] {
		rb, err, ok := store_remote_parse(url)
		assert !ok && rb == unsafe { nil }, 'cx-platform-store#188 pin: ${url} is refused at open'
		assert render_canonical(err).contains('CXER1100'), 'cx-platform-store#188 pin: ${url} answers CXER1100: ${render_canonical(err)}'
	}
	// control: the XSP store profile url parses
	_, xerr, xok := store_remote_parse('cx-store+xsp://127.0.0.1:7/s/')
	assert xok, 'cx-platform-store#188 pin control: cx-store+xsp:// parses: ${render_canonical(xerr)}'
}
