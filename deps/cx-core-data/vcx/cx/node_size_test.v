module cx

// node_size_test.v — the ruled bound of the evaluator's value (cx-private#1926,
// cx-core-code#135): cx.Node is a 24-byte tagged union — a kind byte, the
// u16 flags, the scalar kind, and a 16-byte payload that carries an int, a
// float, a bool, null and a string header immediate and everything else by
// pointer. The bound guards against growth; a field added to Node or to
// NodePayload fails here before it costs a copy on every value move.
fn test_node_is_a_24_byte_tagged_union() {
	assert sizeof(Node) == 24, 'sizeof(Node) = ${sizeof(Node)}'
	assert sizeof(NodePayload) == 16, 'sizeof(NodePayload) = ${sizeof(NodePayload)}'
}

// A map entry is a key, a value and nothing else the hot paths copy:
// bounded here at the width the head has; cx-private#1925's shape takes it
// down, never up.
fn test_map_entry_width_is_bounded() {
	println('sizeof(MapEntry) = ${sizeof(MapEntry)}')
	assert sizeof(MapEntry) <= 72, 'sizeof(MapEntry) = ${sizeof(MapEntry)}'
}
