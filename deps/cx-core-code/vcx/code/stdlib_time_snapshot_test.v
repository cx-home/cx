module code

import os

// stdlib_time_snapshot_test.v — cx-home/cx-core-code#243 (time.md §3.8): on a host with no
// system tz database (a bare container image has no /usr/share/zoneinfo) and no CX_TZ_DIR, a
// zone resolves from the bundled snapshot of the tz database compiled into the binary — every
// zone with its transitions — so 1990 New York is on EST at 06:59:59Z on 1 April and
// Asia/Kathmandu is +05:45. The fallback was a twelve-zone table that applied today's daylight
// rule to every year and refused every other zone. CX_TZ_SYSTEM_DIR names the system
// database's directory; empty, cx reads none, which is how this test hides the host's.

fn snap_hide_system() {
	os.setenv('CX_TZ_SYSTEM_DIR', '', true)
	os.unsetenv('CX_TZ_DIR')
	tzif_cache_init()
}

fn snap_restore() {
	os.unsetenv('CX_TZ_SYSTEM_DIR')
	tzif_cache_init()
}

fn test_an_empty_system_dir_reads_no_system_database() {
	snap_hide_system()
	defer {
		snap_restore()
	}
	assert '/usr/share/zoneinfo' !in tzif_dirs(), 'CX_TZ_SYSTEM_DIR="" still reads the system database: ${tzif_dirs()}'
}

fn test_with_no_database_a_zone_comes_from_the_bundled_snapshot() {
	snap_hide_system()
	defer {
		snap_restore()
	}
	ny := tzif_load('America/New_York') or {
		assert false, 'America/New_York is unknown with no system database'
		return
	}
	// 1990-04-01T06:59:59Z is 01:59:59 EST; one second later US daylight time begins
	assert tzif_offset_s(ny, 638953199) == -5 * 3600
	assert tzif_offset_s(ny, 638953200) == -4 * 3600
	ktm := tzif_load('Asia/Kathmandu') or {
		assert false, 'Asia/Kathmandu is unknown with no system database'
		return
	}
	assert tzif_offset_s(ktm, 1721044800) == 5 * 3600 + 45 * 60
	nf := tzif_load('America/St_Johns') or {
		assert false, 'America/St_Johns is unknown with no system database'
		return
	}
	assert tzif_offset_s(nf, 1721044800) == -(2 * 3600 + 30 * 60)
	if _ := tzif_load('Not/AZone') {
		assert false, 'Not/AZone resolved'
	}
	names := tzif_list()
	assert names.len > 300, 'the snapshot lists ${names.len} zones'
	assert 'Asia/Kathmandu' in names
	assert 'posixrules' !in names
}
