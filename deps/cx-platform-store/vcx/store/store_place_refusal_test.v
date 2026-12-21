module store

// distributed_store.md §5.4 Routing (cx-platform-store#18): what a
// `{placement: true}` journal does after its append is refused. A `CXER5061`
// refusal names `placement=` the position its leaseholder decided at; the
// journal holds the position it has read.

fn routed_refusal(at i64) string {
	return '[err code="CXER5061" message="E_XSP_STORE_GROUP: aggregate `m0` of tenant t is routed to group g1, not g2 (placement=${at})"]'
}

// a refusal decided at an older position than the journal's: the leaseholder
// has not yet applied the entry routing the aggregate to its group, so the
// append goes there again — however many times the journal has read the
// placement already — until that replica catches up
fn test_a_leaseholder_behind_the_read_placement_is_sent_the_append_again() {
	assert jrn_place_refusal_step(routed_refusal(2), 4, 0) == .resend
	assert jrn_place_refusal_step(routed_refusal(2), 4, 1) == .resend
	assert jrn_place_refusal_step(routed_refusal(3), 4, 5) == .resend
}

// a refusal decided at or past the journal's position: the journal's
// placement is the older one; it reads it again and retries once
fn test_a_refusal_at_or_past_the_read_placement_reads_it_again_once() {
	assert jrn_place_refusal_step(routed_refusal(4), 4, 0) == .reread
	assert jrn_place_refusal_step(routed_refusal(7), 4, 0) == .reread
	assert jrn_place_refusal_step(routed_refusal(7), 4, 1) == .give_up
	assert jrn_place_refusal_step(routed_refusal(4), 0, 0) == .reread
}

// frozen for its move (`CXER5066`): wait for the flip, read the placement
// again, send to the group it routes to now
fn test_a_frozen_aggregate_waits_for_the_flip() {
	frozen := '[err code="CXER5066" message="E_XSP_STORE_FROZEN: aggregate `m0` of tenant t is frozen for its move to g2"]'
	assert jrn_place_refusal_step(frozen, 4, 0) == .await_flip
	assert jrn_place_refusal_step(frozen, 4, 1) == .await_flip
}

// any other answer is the append's own
fn test_other_refusals_end_the_routing_retries() {
	assert jrn_place_refusal_step('[err code="CXER5064" message="E_XSP_STORE_INTENT: reason=push"]', 4, 0) == .give_up
	assert jrn_place_refusal_step('[err code="CXER5061" message="E_XSP_STORE_GROUP: no replication group `g9` on this daemon"]', 4, 0) == .give_up
	assert jrn_place_refusal_step(routed_refusal(-1).replace('placement=-1', 'placement=x'), 4, 0) == .reread
}
