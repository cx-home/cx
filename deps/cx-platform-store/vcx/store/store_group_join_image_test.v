module store

import os
import cx
import code { caps_set_all, is_err_value, render_canonical }

// cx-private#2036 (kind5g on box-p, head 56543972d, store a8ccfab): the
// scale-up scenario joined a fourth pod (cxs-3, node 4) to a three-voter
// cluster under load and read `the voters of group g end on different chain
// heads` — voter cxs-3 held 0 entries while the acknowledged appends reached
// seq 515661. The pod's log: for ~31 minutes, every image of group g its
// leaseholder sent was refused (`no leaseholder url to take stream
// `:default` from`), then, once node 1 led, it took the image's heads alone
// (`took the image's heads (group version 4)`).
//
// Two causes, one per test:
//
// 1. A joiner pod's config names its seed voter and itself
//    (store_k8s_pod_plan). The placement group's log is never compacted, so
//    the joiner learns every other voter's url from its [voters] entries
//    (GroupServe.learn) — into the placement group's config only. Group g's
//    log is compacted: the joiner is sent an image, whose configuration names
//    voters by id. fill_voters (cx-platform-store#86) copies a url from
//    another group's config at start only, when the joiner knows none yet. So
//    the joiner could take an image of g from its seed alone: under any other
//    leaseholder it refused each one. A node id is one daemon across the
//    node's groups: a url the placement group learned is the url of that
//    node in group g.
//
// 2. A group's version is recorded by a [group-version] entry; a joiner that
//    starts from an image applied none, so it reads version 4 and took the
//    image's heads alone — the take cx-private#2073 found forks a journal (a
//    retry the leaseholder answers from its first receipt, the voter appends
//    again). The image a leaseholder sends names the group's version, and the
//    install takes the newer of it and the one this voter recorded.

fn ji_root() string {
	return os.join_path(os.temp_dir(), 'cx_grp_join_image_${os.getpid()}')
}

fn ji_url(id u32) string {
	return 'xsp://127.0.0.1:${20 + id}'
}

fn ji_voters_data(ids []u32) []u8 {
	mut s := '[voters'
	for id in ids {
		s += ' [voter id=${id} url="${ji_url(id)}" did="did:key:zJi${id}"]'
	}
	return (s + ']').bytes()
}

// ji_joiner — node 4's daemon as a joiner pod starts it: its config names the
// seed (node 1) and itself; its placement log holds node 1's configuration
// only, and group g's log is an image of index 9000 whose configuration
// names voters 1, 2, 3 and 4, at group version `version`
fn ji_joiner(root string, version u32) &GroupServe {
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'group')) or { panic(err) }
	mut rec := grp_log_magic.bytes()
	grp_log_record(mut rec, grp_rec_hard('placement', GrpHard{ term: 2, vote: 1 }))
	grp_log_record(mut rec, grp_rec_entry('placement', GrpEntry{
		term:  1
		index: 1
		kind:  .config
		conf:  GrpConf{
			voters: [u32(1)]
		}
	}))
	grp_log_record(mut rec, grp_rec_hard('g', GrpHard{ term: 2, vote: 2 }))
	grp_log_record(mut rec, grp_rec_snap('g', GrpSnapshot{
		index:   9000
		term:    2
		conf:    GrpConf{
			voters: [u32(1), 2, 3, 4]
		}
		version: version
	}))
	os.write_file_array(os.join_path(root, 'group', 'group.log'), rec) or { panic(err) }
	voters := [
		XspGroupVoter{
			id:  1
			url: ji_url(1)
			did: 'did:key:zJi1'
		},
		XspGroupVoter{
			id:    4
			url:   ji_url(4)
			did:   'did:key:zJi4'
			joins: true
		},
	]
	cfg := XspConfig{
		groups: [
			XspGroup{
				name:   'placement'
				node:   4
				mount:  'm'
				tenant: 'system'
				dir:    os.join_path(root, 'group')
				voters: voters
			},
			XspGroup{
				name:   'g'
				node:   4
				mount:  'm'
				tenant: 't'
				dir:    os.join_path(root, 'group')
				voters: voters
			},
		]
	}
	local := store_open_impl('file://${root}/store', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	mut gs := store_group_serve_start(cfg, ServeContext{
		mounts: {
			'm': local
		}
	}) or { panic(err) }
	mut h := gs.host
	h.quiet = true
	return gs
}

fn test_a_joiner_takes_an_image_from_a_leaseholder_its_placement_group_learned() {
	caps_set_all()
	root := ji_root() + '_src'
	mut gs := ji_joiner(root, 6)
	mut h := gs.host
	defer {
		h.stop()
		os.rmdir_all(root) or {}
	}
	// the seed's url is configured: an image from node 1 has a source
	u1, v1 := gs.leaseholder_source('g', 1)
	assert v1 == ji_url(1) && u1 != '', 'node 1: ${u1} ${v1}'
	// the joiner applies placement's [voters] entries as the cluster grew
	gs.learn('placement', ji_voters_data([u32(2), 3, 4]))
	for id in [u32(2), 3] {
		u, v := gs.leaseholder_source('g', id)
		assert v == ji_url(id), 'group g\'s leaseholder is node ${id}, whose url the placement group learned (${ji_url(id)}); the joiner knows none for it in group g (voters ${gs.group_cfg('g') or {
			XspGroup{}
		}.voters.map(it.id)}), so every image of g it is sent is refused until its seed leads'
		assert u == grp_image_source_url(ji_url(id), 'm'), u
	}
	// a node no group names has no source
	u5, v5 := gs.leaseholder_source('g', 5)
	assert u5 == '' && v5 == ''
}

fn test_a_joiner_installs_an_image_at_the_group_version_the_image_names() {
	caps_set_all()
	// the leaseholder's side: its image of g names the group's version
	root := ji_root() + '_ver'
	mut gs := ji_joiner(root, 6)
	mut h := gs.host
	defer {
		h.stop()
		os.rmdir_all(root) or {}
	}
	assert h.group_version('g') == 6
	s := gs.image('g')
	doc := cx.parse(s.data.bytestr()) or { panic(err) }
	img := doc.elements[0].element()
	assert img.name == 'group-image', s.data.bytestr()
	assert img.attr('version') == '6', 'the image names no group version: a joiner that applied no [group-version] entry reads 4 and takes the image\'s heads alone (cx-private#2073): ${s.data.bytestr()}'
	// the joiner's side: it recorded no version (4), the image names 6
	assert grp_image_takes_now(4, img), 'a joiner at recorded version 4 takes the heads of an image that names version 6'
	// an image of an earlier build names none: the recorded version decides
	bare := cx.parse('[group-image group="g" tenant="t" index="9000"]') or { panic(err) }
	assert !grp_image_takes_now(4, bare.elements[0].element())
	assert grp_image_takes_now(6, bare.elements[0].element())
	// a newer image never lowers the mode a recorded version set
	old := cx.parse('[group-image group="g" tenant="t" index="9000" version="4"]') or {
		panic(err)
	}
	assert grp_image_takes_now(6, old.elements[0].element())
}
