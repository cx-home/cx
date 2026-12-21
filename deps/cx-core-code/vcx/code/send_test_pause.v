@[has_globals]
module code

import cx
import time

// g_send_test_pause_*: a test's forced delay of ONE fan-out [?send] whose
// value is an element named g_send_test_pause_head — the sending thread
// sleeps g_send_test_pause_ms before publishing (cx-core-code#292:
// supervise_first_decision_late_test.v delays a supervisor's first
// child-restarted past the fixture's receive window, the late first restart
// decision a loaded box makes). Off (0) outside that test.
__global (
	g_send_test_pause_head string
	g_send_test_pause_ms   int
	g_send_test_pause_left int
)

fn send_test_pause(value cx.Node) {
	if g_send_test_pause_left < 1 || !value.is_element() || value.element().name != g_send_test_pause_head {
		return
	}
	g_send_test_pause_left--
	time.sleep(g_send_test_pause_ms * time.millisecond)
}
