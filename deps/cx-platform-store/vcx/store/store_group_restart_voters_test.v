module store

import os
import code { caps_set_all, is_err_value, render_canonical }

// cx-platform-store#86: under kind, a rolling upgrade (the operator's drain
// and restart of each pod) lost every acknowledged append of its window. A
// restarted pod's config names fewer voters than its groups hold: the
// chart's pod 0 names itself alone (store_k8s_pod_plan's --init branch), a
// joiner pod 0 and itself. A data group's log is compacted (§5.2
// Compaction), so the configuration entries that named the other voters'
// urls are gone from it; its restored configuration still names them, by id
// alone. A voter of the group that this daemon knows by id only has no url:
// an image this voter must take from that leaseholder finds no url to take
// it from (take_image_locked), and a refusal names no leader. The placement
// group's log is never compacted and keeps every [voters] entry its joins
// named, so the daemon knows each voter's url and DID: every group's
// configuration names them once it restarts.

fn rv_root() string {
	return os.join_path(os.temp_dir(), 'cx_grp_restart_voters_${os.getpid()}')
}

fn rv_voters_data(ids []u32) []u8 {
	mut s := '[voters'
	for id in ids {
		s += ' [voter id=${id} url="xsp://127.0.0.1:${9 + id}" did="did:key:zRv${id}"]'
	}
	return (s + ']').bytes()
}

fn test_a_restarted_daemon_knows_every_voter_its_compacted_group_names() {
	caps_set_all()
	root := rv_root()
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'group')) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	// the group log as pod 0 left it: placement holds its configuration
	// entries (node 1 alone, then 2 and 3 joined), group g is compacted to an
	// image whose configuration names voters 1, 2 and 3
	mut rec := grp_log_magic.bytes()
	grp_log_record(mut rec, grp_rec_hard('placement', GrpHard{ term: 2, vote: 2 }))
	grp_log_record(mut rec, grp_rec_entry('placement', GrpEntry{
		term:  1
		index: 1
		kind:  .config
		conf:  GrpConf{
			voters: [u32(1)]
		}
	}))
	grp_log_record(mut rec, grp_rec_entry('placement', GrpEntry{
		term:  1
		index: 2
		kind:  .config
		data:  rv_voters_data([u32(2)])
		conf:  GrpConf{
			voters: [u32(1), 2]
		}
	}))
	grp_log_record(mut rec, grp_rec_entry('placement', GrpEntry{
		term:  1
		index: 3
		kind:  .config
		data:  rv_voters_data([u32(3)])
		conf:  GrpConf{
			voters: [u32(1), 2, 3]
		}
	}))
	grp_log_record(mut rec, grp_rec_hard('g', GrpHard{ term: 2, vote: 2 }))
	grp_log_record(mut rec, grp_rec_snap('g', GrpSnapshot{
		index: 9000
		term:  2
		conf:  GrpConf{
			voters: [u32(1), 2, 3]
		}
	}))
	os.write_file_array(os.join_path(root, 'group', 'group.log'), rec) or { panic(err) }
	// pod 0's config after a restart (store_k8s_pod_plan, --init): one voter
	own := [XspGroupVoter{
		id:  1
		url: 'xsp://127.0.0.1:10'
		did: 'did:key:zRv1'
	}]
	cfg := XspConfig{
		groups: [
			XspGroup{
				name:   'placement'
				node:   1
				mount:  'm'
				tenant: 'system'
				dir:    os.join_path(root, 'group')
				voters: own
			},
			XspGroup{
				name:   'g'
				node:   1
				mount:  'm'
				tenant: 't'
				dir:    os.join_path(root, 'group')
				voters: own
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
	defer {
		h.stop()
	}
	st := h.status('g') or { panic('no group g') }
	assert st.voters == [u32(1), 2, 3], 'group g restored its configuration from the image: ${st.voters}'
	g := gs.group_cfg('g') or { panic('no config of g') }
	// (read in place: a filtered copy of the voters, dropped, freed the urls
	// the config still held under -gc e)
	for id in [u32(2), 3] {
		mut found := 0
		for v in g.voters {
			if v.id == id {
				found++
				assert v.url == 'xsp://127.0.0.1:${9 + id}' && v.did == 'did:key:zRv${id}', 'voter ${id}: url ${v.url} did ${v.did}'
			}
		}
		assert found == 1, 'group g names voter ${id} in its configuration, and the restarted daemon knows no url for it (voters ${g.voters.map(it.id)}): an image from it cannot be taken'
	}
	refusal := render_canonical(grp_not_leaseholder(g, 2))
	assert refusal.contains('leader=xsp://127.0.0.1:11'), refusal
}
