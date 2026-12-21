module store

import os

// store_group_version_snap_test.v — distributed_store.md §5.2 Mixed versions
// (cx-platform-store#54): a member learns the group's recorded version from
// its log's compacted prefix as from the [group-version] entry itself. A log
// compacted past the entry keeps the version beside the prefix (the snapshot
// record, read back at a restart), and a leaseholder that sends an image at
// or past its newest version entry records the version again after the image.
// A voter that caught up from an image past the entry, or restarted on a log
// compacted past it, stayed at version 4 while its group read 5
// (store_group_host_sim_test.v's mixed versions with appends pipelined,
// cx-platform-fabric#5).

fn gvs_entry(index u64, kind GrpEntryKind, data string) GrpEntry {
	return GrpEntry{
		term:  1
		index: index
		kind:  kind
		data:  data.bytes()
		conf:  GrpConf{
			voters: [u32(1), 2, 3]
		}
	}
}

fn gvs_node(snap GrpSnapshot, log []GrpEntry, applied u64) &GrpNode {
	return grp_node_open_snap(1, GrpConf{ voters: [u32(1), 2, 3] }, GrpCfg{}, 7, 0, GrpHard{
		term: 1
	}, snap, log, applied)
}

fn test_a_compacted_log_keeps_the_version_its_prefix_recorded() {
	log := [gvs_entry(1, .noop, ''), gvs_entry(2, .config, '[group-version v=5]'),
		gvs_entry(3, .data, 'a'), gvs_entry(4, .data, 'b')]
	mut n := gvs_node(GrpSnapshot{}, log, 4)
	assert n.version_at(1) == 0
	assert n.version_at(2) == 5
	assert n.records_version_past(1) && !n.records_version_past(2)
	n.compact(3) or { panic(err) }
	c := n.take_ready().compacted or { panic('no compaction recorded') }
	assert c.index == 3 && c.version == 5, 'the compacted prefix names version ${c.version}'
	assert n.version_at(4) == 5, 'the version went with the entry'
	// a node opened on that prefix reads the version from it
	m := gvs_node(c, [gvs_entry(4, .data, 'b')], 4)
	assert m.version_at(4) == 5
	// an older prefix's version is kept when a later compaction drops no entry
	mut k := gvs_node(c, [gvs_entry(4, .data, 'b'), gvs_entry(5, .data, 'c')], 5)
	k.compact(4) or { panic(err) }
	c2 := k.take_ready().compacted or { panic('no compaction recorded') }
	assert c2.version == 5
}

fn test_the_snapshot_record_carries_the_version_through_a_restart() {
	path := os.join_path(os.temp_dir(), 'cx-gvs-${os.getpid()}.log')
	defer {
		os.rm(path) or {}
	}
	mut img := grp_log_magic.bytes()
	grp_log_record(mut img, grp_rec_hard('g', GrpHard{ term: 1 }))
	grp_log_record(mut img, grp_rec_snap('g', GrpSnapshot{
		index:   3
		term:    1
		conf:    GrpConf{
			voters: [u32(1), 2, 3]
		}
		version: 5
	}))
	// a later image (installed from a leaseholder) names no version: the
	// recorded one never goes down
	grp_log_record(mut img, grp_rec_snap('g', GrpSnapshot{
		index: 9
		term:  1
		conf:  GrpConf{
			voters: [u32(1), 2, 3]
		}
	}))
	os.write_file_array(path, img) or { panic(err) }
	got := grp_log_read(path) or { panic(err) }
	g := got['g'] or { panic('no group g') }
	assert g.snap.index == 9 && g.snap.version == 5, 'restored ${g.snap.index} at version ${g.snap.version}'
}
