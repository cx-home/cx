module cx

// columns_value.v: a shaped record list as a value (cx-core-data#76; design §4.2).
//
// The evaluator's list (an element named for its marker, `__cx_arr__` or `__cx_seq__`) whose
// records live in a ShapedRecordList holds no items of its own: its ElementMeta.opaque is a
// ShapedListBox, the slot no emitter, codec, equality or canonical form reads (the door the
// persistent vector of pvec.v already uses). `Node.element()` answers a flat twin of the records,
// built once per value and kept on the box, so every reader in every repository sees the records
// as maps without knowing the columns exist (node form at the boundary, design §4.2). A reader
// that knows the columns (a kernel, a fused pass) takes them through `Node.shaped_record_list()`
// and never builds the twin.
//
// The box names the payload it was made for (`owner`), so an Element copied with this meta but
// other items never reads a list that is not its own.

@[heap]
struct ShapedListState {
mut:
	list  &ShapedRecordList = unsafe { nil }
	owner voidptr           = unsafe { nil }
	twin  &Element          = unsafe { nil }
}

pub struct ShapedListBox {
	st &ShapedListState = unsafe { nil }
}

pub fn (b ShapedListBox) opaque_kind() string {
	return 'shaped-record-list'
}

// mk_shaped_record_list answers the list element named `name` (the evaluator's array or sequence
// marker) whose records `list` holds. An empty list is an ordinary empty element.
pub fn mk_shaped_record_list(name string, list &ShapedRecordList) Node {
	if list.len() == 0 {
		return mk_element(Element{
			name: name
		})
	}
	st := &ShapedListState{
		list: list
	}
	mut el := Element{
		name: name
	}
	el.set_opaque(OpaqueValue(ShapedListBox{ st: st }))
	n := mk_element_grown(el, list.flags)
	unsafe {
		st.owner = voidptr(n.u.p_element)
	}
	return n
}

@[inline]
fn shaped_list_state_of(p &Element) ?&ShapedListState {
	if p.items.len != 0 || isnil(p.meta) {
		return none
	}
	ov := p.meta.opaque or { return none }
	if ov is ShapedListBox {
		st := ov.st
		if !isnil(st) && st.owner == voidptr(p) {
			return st
		}
	}
	return none
}

// shaped_list_twin answers the flat Element a list-backed payload reads as, building it once
// (under the persistent vector's twin lock: two threads never build two).
fn shaped_list_twin(p &Element) ?&Element {
	mut st := shaped_list_state_of(p) or { return none }
	t := st.twin
	if !isnil(t) {
		return t
	}
	for C.atomic_exchange_u64(voidptr(&pvec_twin_lock.held), 1) != 0 {
	}
	if isnil(st.twin) {
		mut twin := &Element{
			...*p
			items: st.list.records()
		}
		st.twin = twin
	}
	t2 := st.twin
	C.atomic_store_u64(voidptr(&pvec_twin_lock.held), 0)
	return t2
}

// shaped_list_twin_built reports whether this shaped record list's flat twin (its records as
// maps, built once by the first reader of its items through element()) exists; false for any
// other node. It never builds the twin: a probe that only needs the head name reads element_head()
// and leaves the list in columns (cx-platform-store#30).
pub fn (n Node) shaped_list_twin_built() bool {
	if n.nkind != .element {
		return false
	}
	p := unsafe { n.u.p_element }
	if isnil(p) {
		return false
	}
	st := shaped_list_state_of(p) or { return false }
	return !isnil(st.twin)
}

// shaped_record_list answers the shaped record list this node's list payload is, or none for any
// other node. It never builds the flat twin.
pub fn (n Node) shaped_record_list() ?&ShapedRecordList {
	if n.nkind != .element {
		return none
	}
	p := unsafe { n.u.p_element }
	if isnil(p) {
		return none
	}
	st := shaped_list_state_of(p) or { return none }
	return st.list
}
