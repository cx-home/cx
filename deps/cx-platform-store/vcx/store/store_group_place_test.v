module store

import code { did_key_from_seed }
import cx
import os

// distributed_store.md §5.2 Zones and regions (cx-platform-store#18 window
// 6): the placement policy's rules, each layout the spec names accepted and
// each broken one refused naming its rule; the daemon's config reader refuses
// a group whose voters break its policy.

fn pl(id u32, region string, zone string) XspGroupVoter {
	return XspGroupVoter{
		id:     id
		url:    'xsp://127.0.0.1:${9000 + id}'
		did:    'did:key:z${id}'
		region: region
		zone:   zone
	}
}

fn pl_learner(id u32, region string, zone string) XspGroupVoter {
	return XspGroupVoter{
		...pl(id, region, zone)
		learner: true
	}
}

fn pl_err(survive string, known []XspGroupVoter, voting []u32) string {
	grp_placement_check(survive, known, voting) or { return err.msg() }
	return ''
}

fn test_survive_zone_accepts_the_spec_layouts_and_refuses_the_broken_ones() {
	// 3 voters in 3 zones of one region, a learner in another region
	three := [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'us', 'c'), pl_learner(4, 'eu', 'a')]
	assert pl_err('zone', three, [u32(1), 2, 3]) == ''
	// 5 voters in 3 zones as 2, 2 and 1
	five := [pl(1, 'us', 'a'), pl(2, 'us', 'a'), pl(3, 'us', 'b'), pl(4, 'us', 'b'),
		pl(5, 'us', 'c')]
	assert pl_err('zone', five, [u32(1), 2, 3, 4, 5]) == ''
	// two zones of 2: losing either leaves 2 of 4, no quorum
	four := [pl(1, 'us', 'a'), pl(2, 'us', 'a'), pl(3, 'us', 'b'), pl(4, 'us', 'b')]
	e1 := pl_err('zone', four, [u32(1), 2, 3, 4])
	assert e1.contains('outside any one zone') && e1.contains('leaves no quorum'), e1
	// 3 voters, two in one zone: losing it leaves 1 of 3
	e2 := pl_err('zone', [pl(1, 'us', 'a'), pl(2, 'us', 'a'), pl(3, 'us', 'b')], [u32(1), 2, 3])
	assert e2.contains('losing zone a (2 of 3 voters)'), e2
	// the voters in two regions
	e3 := pl_err('zone', [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'eu', 'c')], [u32(1), 2, 3])
	assert e3.contains('one region') && e3.contains('eu: 1, us: 2'), e3
	// a learner counts towards no quorum: two voters cannot survive a zone
	e4 := pl_err('zone', [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl_learner(3, 'us', 'c')], [u32(1), 2])
	assert e4.contains('leaves no quorum'), e4
}

fn test_survive_region_accepts_the_spec_layouts_and_refuses_the_broken_ones() {
	three := [pl(1, 'us', 'a'), pl(2, 'eu', 'a'), pl(3, 'ap', 'a')]
	assert pl_err('region', three, [u32(1), 2, 3]) == ''
	five := [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'eu', 'a'), pl(4, 'eu', 'b'),
		pl(5, 'ap', 'a')]
	assert pl_err('region', five, [u32(1), 2, 3, 4, 5]) == ''
	// 3 voters in 3 zones of one region survive a zone, not a region
	e1 := pl_err('region', [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'us', 'c')], [u32(1), 2, 3])
	assert e1.contains('losing region us (3 of 3 voters)'), e1
	e2 := pl_err('region', [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'eu', 'a'), pl(4, 'eu', 'b')],
		[u32(1), 2, 3, 4])
	assert e2.contains('outside any one region'), e2
}

fn test_a_placement_policy_needs_every_zone_and_region_and_a_known_name() {
	assert pl_err('', [XspGroupVoter{
		id: 1
	}], [u32(1)]) == '', 'no policy, no rule'
	e1 := pl_err('zone', [pl(1, 'us', 'a'), pl(2, 'us', 'b'), pl(3, 'us', '')], [u32(1), 2])
	assert e1.contains('needs zone= and region= on every voter and learner; 3 lacks one'), e1
	e2 := pl_err('rack', [pl(1, 'us', 'a')], [u32(1)])
	assert e2.contains('survive= is zone or region'), e2
	e3 := pl_err('zone', [pl(1, 'us', 'a')], [u32(1), 7])
	assert e3.contains('voter 7 is not one the group knows'), e3
}

fn pl_group(survive string, voters string) string {
	sv := if survive == '' { '' } else { ' survive=${survive}' }
	return '[group name=g node=1 mount=m tenant=t dir="/tmp/g"${sv} ${voters}]'
}

fn pl_parse(src string) string {
	doc := cx.parse(src) or { return 'unparsed: ${err.msg()}' }
	g := svc_parse_xsp_group(doc.elements[0].element()) or { return err.msg() }
	return 'ok ${g.survive} ${g.voters.filter(it.learner).map(it.id)}'
}

// pl_cfg_refusal parses a whole service config holding the group stanza;
// the refusal, or '' when it is accepted
fn pl_cfg_refusal(group string) string {
	seed := []u8{len: 32, init: 0x5a}
	did := did_key_from_seed(seed) or { panic(err) }
	os.setenv('CX_PL_XSP_SEED', seed.hex(), true)
	src := '[cxstore-service [bind addr="127.0.0.1:19980"] [stores [store name="m" url="mem://pl"]] [xsp enabled=true addr="127.0.0.1:19981" [identity did="${did}" seed-env="CX_PL_XSP_SEED"] ${group}]]'
	parse_service_config(src) or { return err.msg() }
	return ''
}

fn test_the_config_reader_refuses_a_group_that_breaks_its_policy() {
	v := '[voter id=1 did="did:key:z1" zone=a region=us] [voter id=2 url="xsp://127.0.0.1:9002" did="did:key:z2" zone=b region=us] [voter id=3 url="xsp://127.0.0.1:9003" did="did:key:z3" zone=c region=us]'
	learner := ' [voter id=4 url="xsp://127.0.0.1:9004" did="did:key:z4" zone=a region=eu learner=true]'
	assert pl_parse(pl_group('zone', v + learner)) == 'ok zone [4]'
	// the whole service config takes survive= on a group
	whole := pl_cfg_refusal(pl_group('zone', v + learner))
	assert whole == '', whole
	broken := pl_cfg_refusal(pl_group('region', v))
	assert broken.contains('losing region us'), broken
	r1 := pl_parse(pl_group('region', v))
	assert r1.contains('[xsp [group name=g]]: placement: survive=region') && r1.contains('losing region us'), r1
	r2 := pl_parse(pl_group('zone', v.replace(' zone=c', '')))
	assert r2.contains('3 lacks one'), r2
	// no policy: no zones needed (a group on one box)
	assert pl_parse(pl_group('', '[voter id=1 did="did:key:z1"] [voter id=2 url="xsp://127.0.0.1:9002" did="did:key:z2"]')) == 'ok  []'
	r3 := pl_parse(pl_group('zone', v + ' [voter id=4 url="xsp://127.0.0.1:9004" did="did:key:z4" zone=a region=eu learner=true joins=true]'))
	assert r3.contains('not both'), r3
	r4 := pl_parse(pl_group('', '[voter id=1 did="did:key:z1" learner=true]'))
	assert r4.contains('needs at least one voter'), r4
}
