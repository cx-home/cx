module cx

// ── ScalarValue string conversion ──────────────────────────────────────────────

// str returns the CX string representation of a ScalarValue.
pub fn (v ScalarValue) str() string {
	return scalar_value_str(v)
}

// ── Element navigation ─────────────────────────────────────────────────────────

// get returns the first direct child Element with the given name.
pub fn (e Element) get(name string) ?Element {
	for item in e.items {
		if item.is_element() && item.element_head().name == name {
			return *item.element()
		}
	}
	return none
}

// get_all returns all direct child Elements with the given name.
pub fn (e Element) get_all(name string) []Element {
	mut result := []Element{}
	for item in e.items {
		if item.is_element() && item.element_head().name == name {
			result << *item.element()
		}
	}
	return result
}

// attr returns the string value of the named attribute, or '' if absent.
pub fn (e Element) attr(name string) string {
	for a in e.attrs {
		if a.name == name {
			return scalar_value_str(a.value)
		}
	}
	return ''
}

// has_attr returns true if the element has an attribute with the given name.
pub fn (e Element) has_attr(name string) bool {
	for a in e.attrs {
		if a.name == name {
			return true
		}
	}
	return false
}

// attr_val returns the typed value of the named attribute, or none if absent.
pub fn (e Element) attr_val(name string) ?ScalarValue {
	for a in e.attrs {
		if a.name == name {
			return a.value
		}
	}
	return none
}

// text returns the concatenated text and scalar child content.
pub fn (e Element) text() string {
	mut parts := []string{}
	for item in e.items {
		match item.kind() {
			.text_node   { parts << item.text_node().value }
			.scalar_node { parts << scalar_value_str(item.scalar_node().value) }
			else         {}
		}
	}
	return parts.join(' ')
}

// scalar returns the value of the first ScalarNode child, or none.
pub fn (e Element) scalar() ?ScalarValue {
	for item in e.items {
		if item.is_scalar_node() {
			return item.scalar_node().value
		}
	}
	return none
}

// children returns all direct child Elements (excludes text, scalar, and other nodes).
pub fn (e Element) children() []Element {
	mut result := []Element{}
	for item in e.items {
		if item.is_element() {
			result << *item.element()
		}
	}
	return result
}

// find_all returns all descendant Elements with the given name (depth-first).
pub fn (e Element) find_all(name string) []Element {
	mut result := []Element{}
	for item in e.items {
		if item.is_element() {
			ie := item.element()
			if ie.name == name {
				result << *ie
			}
			result << ie.find_all(name)
		}
	}
	return result
}

// find_first returns the first descendant Element with the given name.
pub fn (e Element) find_first(name string) ?Element {
	for item in e.items {
		if item.is_element() {
			ie := item.element()
			if ie.name == name {
				return *ie
			}
			if found := ie.find_first(name) {
				return found
			}
		}
	}
	return none
}

// at navigates by slash-separated path from this element: el.at('server/host').
pub fn (e Element) at(path string) ?Element {
	parts := path.split('/').filter(it.len > 0)
	if parts.len == 0 {
		return none
	}
	mut cur := e.get(parts[0]) or { return none }
	for part in parts[1..] {
		cur = cur.get(part) or { return none }
	}
	return cur
}

// set_attr upserts an attribute value. The attribute's data type follows the
// value (cx-core-data#73): an int, float, bool or null value is typed by its
// kind, so `set_attr('port', sv_int(9090))` writes `port=9090`, not the
// quoted string; a string value is a plain string attribute. Replacing an
// existing attribute's value keeps its ascribed type only while that type's
// carrier is the new value's kind (a `date` attribute given another string
// stays a date; an `int` attribute given a string is a string now).
pub fn (mut e Element) set_attr(name string, value ScalarValue) {
	for i, a in e.attrs {
		if a.name == name {
			e.attrs[i].value = value
			if dt := a.data_type() {
				if t := scalar_type_from_name(dt) {
					if scalar_type_payload_kind(t) == value.vkind {
						return
					}
				}
			}
			e.attrs[i].set_data_type(attr_type_of_value(value))
			return
		}
	}
	mut at := Attribute{
		name:  name
		value: value
	}
	at.set_data_type(attr_type_of_value(value))
	e.attrs << at
}

// attr_type_of_value names the data type an attribute set from `value` alone
// carries: its kind's base type for a non-string value, none for a string.
fn attr_type_of_value(value ScalarValue) ?string {
	if value.vkind == .string_kind {
		return none
	}
	return scalar_type_name(scalar_type_for_kind(value.vkind))
}

// remove_attr removes an attribute by name.
pub fn (mut e Element) remove_attr(name string) {
	e.attrs = e.attrs.filter(it.name != name)
}

// append adds a child node at the end.
pub fn (mut e Element) append(node Node) {
	e.items << node
}

// prepend inserts a child node at position 0.
pub fn (mut e Element) prepend(node Node) {
	e.items.insert(0, node)
}

// insert inserts a child node at the given index.
pub fn (mut e Element) insert(index int, node Node) {
	if index >= e.items.len {
		e.items << node
	} else {
		e.items.insert(index, node)
	}
}

// remove_at removes the child node at the given index.
pub fn (mut e Element) remove_at(index int) {
	if index < 0 || index >= e.items.len {
		return
	}
	e.items.delete(index)
}

// remove_child removes all direct child Elements with the given name.
pub fn (mut e Element) remove_child(name string) {
	mut new_items := []Node{}
	for item in e.items {
		if item.is_element() && item.element_head().name == name {
			continue
		}
		new_items << item
	}
	e.items = new_items
}

// ── Document navigation ───────────────────────────────────────────────────────

// root returns the first top-level Element.
pub fn (d Document) root() ?Element {
	for e in d.elements {
		if e.is_element() {
			return *e.element()
		}
	}
	return none
}

// get returns the first top-level Element with the given name.
pub fn (d Document) get(name string) ?Element {
	for e in d.elements {
		if e.is_element() && e.element_head().name == name {
			return *e.element()
		}
	}
	return none
}

// at navigates by slash-separated path from the first matching top-level element.
pub fn (d Document) at(path string) ?Element {
	parts := path.split('/').filter(it.len > 0)
	if parts.len == 0 {
		return d.root()
	}
	mut cur := d.get(parts[0]) or { return none }
	for part in parts[1..] {
		cur = cur.get(part) or { return none }
	}
	return cur
}

// find_first returns the first descendant Element with the given name.
pub fn (d Document) find_first(name string) ?Element {
	for e in d.elements {
		if e.is_element() {
			el := e.element()
			if el.name == name {
				return *el
			}
			if found := el.find_first(name) {
				return found
			}
		}
	}
	return none
}

// find_all returns all descendant Elements with the given name.
pub fn (d Document) find_all(name string) []Element {
	mut result := []Element{}
	for e in d.elements {
		if e.is_element() {
			el := e.element()
			if el.name == name {
				result << *el
			}
			result << el.find_all(name)
		}
	}
	return result
}

// append adds a top-level node.
pub fn (mut d Document) append(node Node) {
	d.elements << node
}

// prepend inserts a top-level node at position 0.
pub fn (mut d Document) prepend(node Node) {
	d.elements.insert(0, node)
}

// to_cx serializes the document to canonical CX.
pub fn (d Document) to_cx() string {
	return emit_cx(d)
}

// to_xml serializes the document to XML.
pub fn (d Document) to_xml() !string {
	return emit_xml(d)!
}

// to_json serializes the document to JSON.
pub fn (d Document) to_json() !string {
	return emit_semantic_json(d)
}

// to_yaml serializes the document to YAML.
pub fn (d Document) to_yaml() !string {
	return emit_yaml(d)
}

// to_toml serializes the document to TOML.
pub fn (d Document) to_toml() !string {
	return emit_toml(d)
}

// to_md serializes the document to Markdown.
pub fn (d Document) to_md() !string {
	return emit_md(d)
}

// ── Stream convenience ────────────────────────────────────────────────────────

// stream parses CX source and returns all events.
pub fn stream(src string) ![]StreamEvent {
	mut s := new_stream(src)!
	return s.collect()
}
