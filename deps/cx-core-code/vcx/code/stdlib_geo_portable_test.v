module code

import math

// cx-platform-store#68: geo's figures are the same double on every platform.
// The C compiler fused a*b+c into one rounding where it chose to (clang on
// macOS arm64 does inside an expression), so macOS answered
// 559.0423365044103 km and 1.3742066374309578e6 km2 where Linux answered
// 559.0423365044102 and 1.374206637430957e6 (store-geo-002/003/004). Every
// operation now rounds on its own (-ffp-contract=off, as the native backend
// already compiles): the values below are those IEEE answers, read on Linux
// and on macOS with the flag (bin/store-seat/p68 probe).

fn test_vincenty_sf_to_la_is_the_unfused_double() {
	m := geo_vincenty_m(37.7749, -122.4194, 34.0522, -118.2437) or { panic('no convergence') }
	km := m / 1000.0
	assert math.f64_bits(km) == u64(0x40817856b4856ef3), 'vincenty km ${km:.17g} (0x${math.f64_bits(km):016x})'
}

fn test_the_bbox_ring_area_is_the_unfused_double() {
	ring := [[30.0, -125.0]!, [30.0, -110.0]!, [39.0, -110.0]!, [39.0, -125.0]!, [30.0, -125.0]!]
	km2 := geo_ring_geodesic_area_m2(ring) * (geo_area_per_m2('km2') or { 0.0 })
	assert math.f64_bits(km2) == u64(0x4134f7fea32eacda), 'area km2 ${km2:.17g} (0x${math.f64_bits(km2):016x})'
}
