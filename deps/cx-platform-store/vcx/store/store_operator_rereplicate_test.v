module store

import os

// cx-private#2036 row O3, slice S7: rereplicate after a node loss. Once a lost
// node is decommissioned (out of every group's voters, [node op=leave]), each
// group under op_rf voters gets a live member that is not yet its voter, the
// lowest node id first (a learner add, then a promotion, as a self-join does);
// a group with no such member waits for the join that restores the spec's
// count. The operator's voter changes carry a join token minted from the
// chart's join Secret: a daemon with a join secret refuses a voter change
// from a principal that is no voter without one (grp_join_refusal).

fn test_rereplicate_plan_adds_live_members_lowest_id_first() {
	plan := store_operator_rereplicate_plan({
		'g': [u32(1), 3]
		'h': [u32(1), 3, 4]
		'k': [u32(3)]
	}, [u32(5), 4, 3, 1], op_rf)
	assert plan['g'] == [u32(4)]
	assert 'h' !in plan
	assert plan['k'] == [u32(1), 4]
}

fn test_rereplicate_plan_with_no_spare_member_is_empty() {
	// a 3-node cluster after one loss: both live nodes are already voters;
	// the join of the replacement node restores the factor
	plan := store_operator_rereplicate_plan({
		'g': [u32(1), 3]
	}, [u32(1), 3], op_rf)
	assert plan.len == 0
}

fn test_operator_settings_carry_the_join_secret_and_mint_a_token() {
	secret := 'operator-join-secret-0123456789ab'
	c := store_operator_settings({
		'POD_NAMESPACE':        'db'
		'CX_STORE_RELEASE':     'cxs'
		'CX_STORE_JOIN_SECRET': secret
	})!
	tok := c.sio.token(1000)
	store_join_token_check(secret.bytes(), 'cxs', tok, 1000)!
	store_join_token_check(secret.bytes(), 'cxs', tok, 1000 + 3600 + 1) or {
		assert err.msg().contains('expired'), err.msg()
		d := store_operator_settings({
			'POD_NAMESPACE':        'db'
			'CX_STORE_RELEASE':     'cxs'
			'CX_STORE_CLUSTER':     'prod'
			'CX_STORE_JOIN_SECRET': secret
		})!
		store_join_token_check(secret.bytes(), 'prod', d.sio.token(1000), 1000)!
		// no secret: no token (a daemon without a join secret refuses one)
		e := store_operator_settings({
			'POD_NAMESPACE':    'db'
			'CX_STORE_RELEASE': 'cxs'
		})!
		assert e.sio.token(1000) == ''
		return
	}
	assert false, 'a token outlived its hour'
}

fn test_operator_settings_refuse_a_short_join_secret() {
	store_operator_settings({
		'POD_NAMESPACE':        'db'
		'CX_STORE_RELEASE':     'cxs'
		'CX_STORE_JOIN_SECRET': 'short'
	}) or {
		assert err.msg().contains('CX_STORE_JOIN_SECRET'), err.msg()
		return
	}
	assert false, 'a join secret under 16 bytes was taken'
}

// the chart hands the operator the join Secret the pods carry
fn test_the_chart_gives_the_operator_the_join_secret() {
	y := os.read_file(os.join_path(@DIR, '..', '..', 'tooling', 'cxstore', 'chart', 'templates',
		'operator.yaml')) or {
		assert false, 'no chart operator.yaml: ${err.msg()}'
		return
	}
	at := y.index('name: CX_STORE_JOIN_SECRET') or {
		assert false, 'the operator Deployment has no CX_STORE_JOIN_SECRET'
		return
	}
	assert y[at..].contains('name: {{ .Release.Name }}-join')
}

// the chart's grants reach the pods' private addresses: a bare --allow-net
// keeps the §4.5 deny set (net.md: private 10/8, 172.16/12, 192.168/16 and
// loopback; only a literal-IP or localhost scope overrides it, and no range
// grant exists), and a StatefulSet pod's address is a private one that
// changes when the pod is recreated — so a pod could neither init nor join
// (box-2 proc-self-join under --allow-net --allow-read --allow-write: daemon 1
// never recorded the cluster; under --allow-net=127.0.0.1 it passes). The
// grant is a value (grant / operator.grant), --allow-all by default, the
// narrower literal-IP form for clusters with fixed addresses.
fn test_the_chart_grants_reach_the_pods_private_addresses() {
	dir := os.join_path(@DIR, '..', '..', 'tooling', 'cxstore', 'chart')
	for f in ['templates/statefulset.yaml', 'templates/operator.yaml'] {
		y := os.read_file(os.join_path(dir, f)) or {
			assert false, '${f}: ${err.msg()}'
			return
		}
		assert !y.contains('"--allow-net"'), '${f} grants a bare --allow-net (the §4.5 deny set refuses every pod address)'
	}
	sts := os.read_file(os.join_path(dir, 'templates/statefulset.yaml')) or { '' }
	assert sts.contains('.Values.grant')
	op := os.read_file(os.join_path(dir, 'templates/operator.yaml')) or { '' }
	assert op.contains('.Values.operator.grant')
	vals := os.read_file(os.join_path(dir, 'values.yaml')) or { '' }
	assert vals.contains('grant: ["--allow-all"]')
}
