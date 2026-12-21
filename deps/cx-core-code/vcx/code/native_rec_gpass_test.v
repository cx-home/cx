module code

// native_rec_gpass_test.v — https://github.com/cx-home/cx-private/issues/2181
// (the keeper's read of 02a223444). NHost.gpass tells native_host_call_g that a
// site is an effect site ('eff', 'bfn', 'fcomp') or a forget site ('gdrop') and
// goes straight to native_host_call_x. 02a223444 moved the call that sets it
// from native_try_x into native_unit_of, after the point where native_unit_of
// answers a unit taken from its record (native_unit_of_rec) — so the units a
// built program links held gpass false on every site and their effect sites
// ran under the guards of an ordinary site. The record's unit sets it itself.

fn test_a_unit_taken_from_its_record_marks_its_effect_sites() {
	rec := NRec{
		hosts: [
			NHost{
				kind: 'eff'
			},
			NHost{
				kind: 'cn'
			},
			NHost{
				kind: 'bfn'
			},
			NHost{
				kind: 'fcomp'
			},
			NHost{
				kind: 'gdrop'
			},
			NHost{
				kind: 'wlit'
			},
		]
	}
	u := native_unit_of_rec(rec, []&NParSite{}, unsafe { nil })
	assert u.hosts.len == 6
	got := u.hosts.map(it.gpass)
	assert got == [true, false, true, true, true, false], 'gpass by site kind (eff cn bfn fcomp gdrop wlit): ${got}'
}
