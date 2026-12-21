module cxstore

// held_map (Windows) — no space is zeroed ahead here (set_zero_ahead), so nothing is mapped

fn held_map(fd int, from i64, to i64) &HeldMap {
	return unsafe { nil }
}

pub fn (m &HeldMap) release() {
}

fn (m &HeldMap) put(off i64, buf []u8) {
}

pub fn (m &HeldMap) sync(lo i64, hi i64) bool {
	return true
}
