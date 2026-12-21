module cxnet

import time

@[heap]
struct RefusalLog {
mut:
	recs []InboundRefusal
}

fn refusal_log_sink(r InboundRefusal, arg voidptr) {
	mut log := unsafe { &RefusalLog(arg) }
	log.recs << r
}

// http.md §14.4 (cx-platform-xap#22 slice 4): a refusal flood is journaled as one
// episode per bucket — its first refusal, then its end with the count — never a
// record per refused request; buckets are kept apart per owner.
fn test_refusals_are_reported_once_per_bucket_episode() {
	mut l := new_inbound_limiter([
		InboundLimit{
			key:    'ip'
			rate:   1
			per_ns: 300 * time.millisecond
			burst:  1
		},
	])
	mut log := &RefusalLog{}
	l.set_refusal_sink(refusal_log_sink, log)
	assert l.admit('10.0.0.1:5000', '/a') == 0
	for _ in 0 .. 50 {
		assert l.admit('10.0.0.1:5001', '/a') > 0
	}
	assert l.admit('10.0.0.2:5000', '/a') == 0, 'another peer has its own bucket'
	assert log.recs.len == 1, '${log.recs}'
	first := log.recs[0]
	assert !first.cleared && first.key == 'ip' && first.limit == 0 && first.refused == 1
	assert first.bucket == '10.0.0.1' && first.retry_after == 1
	time.sleep(350 * time.millisecond)
	assert l.admit('10.0.0.1:5002', '/a') == 0
	assert log.recs.len == 2, '${log.recs}'
	end := log.recs[1]
	assert end.cleared && end.bucket == '10.0.0.1' && end.refused == 50
	// a quiet peer's open episode is closed by flush_refusals once its bucket refills
	assert l.admit('10.0.0.1:5003', '/a') > 0
	assert log.recs.len == 3
	l.flush_refusals()
	assert log.recs.len == 3, 'not refilled yet'
	time.sleep(350 * time.millisecond)
	l.flush_refusals()
	assert log.recs.len == 4 && log.recs[3].cleared && log.recs[3].refused == 1
	assert l.episodes.len == 0
}

// No sink: nothing is tracked (a limiter without a journal pays nothing for it).
fn test_no_sink_tracks_no_episodes() {
	mut l := new_inbound_limiter([
		InboundLimit{
			key:    'route'
			route:  '/x'
			rate:   1
			per_ns: time.second
			burst:  1
		},
	])
	assert l.admit('10.0.0.1:1', '/x') == 0
	assert l.admit('10.0.0.1:1', '/x') > 0
	assert l.episodes.len == 0
}

fn share_limiter() &InboundLimiter {
	return new_inbound_limiter([
		InboundLimit{
			key:    'route'
			route:  '/x'
			rate:   1
			per_ns: 3600 * time.second
			burst:  10
		},
	])
}

// http.md §14.4 (cx-platform-xap#22 slice 6): three nodes that exchange their
// consumption hold one bucket's bound to within what the others admitted since
// their last exchange; unshared, each node admits its own full bucket.
fn test_three_nodes_sharing_their_consumption_hold_the_bound() {
	for sharing in [false, true] {
		mut nodes := [share_limiter(), share_limiter(), share_limiter()]
		if sharing {
			for mut n in nodes {
				n.share_on()
			}
		}
		mut admitted := 0
		for round in 0 .. 20 {
			for mut n in nodes {
				if n.admit('10.0.0.${round}:1', '/x') == 0 {
					admitted++
				}
			}
			if sharing {
				// one exchange per round: each node exports, every other imports
				mut outs := [][]InboundShare{}
				for mut n in nodes {
					outs << n.share_export()
				}
				for i, mut n in nodes {
					for j, o in outs {
						if j != i {
							n.share_import(o)
						}
					}
				}
			}
		}
		if sharing {
			// burst 10, plus at most one admit per other node per exchange interval
			assert admitted <= 10 + 2, 'sharing: ${admitted}'
			assert admitted >= 10, 'sharing: ${admitted}'
		} else {
			assert admitted == 30, 'unshared: ${admitted}'
		}
	}
	assert share_limiter().fingerprint() == share_limiter().fingerprint()
	mut other := new_inbound_limiter([InboundLimit{
		key:    'route'
		route:  '/y'
		rate:   1
		per_ns: 3600 * time.second
		burst:  10
	}])
	assert other.fingerprint() != share_limiter().fingerprint()
	// no sharing: nothing is counted for export
	mut quiet := share_limiter()
	assert quiet.admit('10.0.0.1:1', '/x') == 0
	assert quiet.share_export().len == 0
}
