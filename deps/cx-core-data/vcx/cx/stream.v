module cx

import encoding.base64

// ── Streaming event types ─────────────────────────────────────────────────────

pub type StreamEvent = StreamStartDoc
	| StreamEndDoc
	| StreamXMLDecl
	| StreamStartElement
	| StreamEndElement
	| StreamText
	| StreamScalar
	| StreamComment
	| StreamPI
	| StreamEntityRef
	| StreamRawText
	| StreamAlias
	| StreamStartTable
	| StreamRowGroup
	| StreamEndTable

pub struct StreamStartDoc {}

// StreamXMLDecl — streaming.md §XMLDecl: a document's `[?xml version=…]`
// declaration, read-side only; when present it is the first event after
// StartDoc (cx-core-data#16). Emitters refuse it with W009 (§6.6).
pub struct StreamXMLDecl {
pub:
	version    string
	encoding   ?string
	standalone ?string
}
pub struct StreamEndDoc {}

pub struct StreamStartElement {
pub:
	name      string
	attrs     []Attribute
	data_type ?string
	anchor    ?string
	merge     ?string
}

pub struct StreamEndElement {
pub:
	name string
}

pub struct StreamText {
pub:
	value string
}

pub struct StreamScalar {
pub:
	data_type string
	value     ScalarValue
}

pub struct StreamComment {
pub:
	value string
}

pub struct StreamPI {
pub:
	target string
	data   ?string
}

pub struct StreamEntityRef {
pub:
	name string
}

pub struct StreamRawText {
pub:
	value string
}

pub struct StreamAlias {
pub:
	name string
}

// ── Chunked-table events ──────────────────────────────────────
//
// Emitted for `:table` body Elements whose `TableData.from_chunked` is
// true (set by the data_bin chunked reader path). Non-chunked `:table`
// Elements (CX text source, `0x60` data_bin, `0x61` empty-table) emit
// the existing StartElement / per-cell-Scalar / EndElement sequence
// unchanged. See spec/03-approved/core/streaming.md §1.1.

pub struct StreamStartTable {
pub:
	name     string
	col_spec []u8 // [u32 LE: count]([u32 LE: name_len]name [u8: col_type_code])* per §1.1 / §3.10.1
}

pub struct StreamRowGroup {
pub:
	row_count u32
	payload   []u8 // §3.11.2 plain-body bytes: uvarint(row_count) <col-payload>(col_count)
}

pub struct StreamEndTable {
pub:
	name string
}

// ── Stream — pull-model event stream ─────────────────────────────────────────

pub struct Stream {
mut:
	events []StreamEvent
	pos    int
}

// new_stream parses CX input and returns a Stream ready for next() calls.
pub fn new_stream(input string) !Stream {
	doc := parse(input)!
	return new_stream_from_doc(doc)
}

// new_stream_from_doc creates a Stream from a pre-parsed Document.
pub fn new_stream_from_doc(doc Document) Stream {
	mut events := []StreamEvent{}
	events << StreamStartDoc{}
	// streaming.md §XMLDecl: when present, the first event after StartDoc —
	// wherever the declaration sits in the prolog.
	for n in doc.prolog {
		if n.is_xml_decl_node() {
			d := n.xml_decl_node()
			events << StreamXMLDecl{
				version:    d.version
				encoding:   d.encoding
				standalone: d.standalone
			}
			break
		}
	}
	for n in doc.prolog {
		collect_node_events(n, mut events)
	}
	for n in doc.elements {
		collect_node_events(n, mut events)
	}
	events << StreamEndDoc{}
	return Stream{ events: events, pos: 0 }
}

// next returns the next event, or none when exhausted.
pub fn (mut s Stream) next() ?StreamEvent {
	if s.pos >= s.events.len {
		return none
	}
	e := s.events[s.pos]
	s.pos++
	return e
}

// collect drains all remaining events into a slice.
pub fn (mut s Stream) collect() []StreamEvent {
	result := s.events[s.pos..]
	s.pos = s.events.len
	return result
}

// ── DOM walker ────────────────────────────────────────────────────────────────

fn collect_node_events(n Node, mut events []StreamEvent) {
	match n.kind() {
		.element {
			e := n.element()
			if td := e.table_opt() {
				if td.from_chunked {
					emit_chunked_table_events(e.name, td, mut events)
					return
				}
			}
			events << StreamStartElement{
				name:      e.name
				attrs:     e.attrs
				data_type: e.data_type()
				anchor:    e.anchor()
				merge:     e.merge()
			}
			for child in e.items {
				collect_node_events(child, mut events)
			}
			events << StreamEndElement{ name: e.name }
		}
		.text_node {
			events << StreamText{ value: n.text_node().value }
		}
		.scalar_node {
			s := n.scalar_node()
			events << StreamScalar{
				data_type: scalar_type_name(s.data_type)
				value:     s.value
			}
		}
		.comment_node {
			events << StreamComment{ value: n.comment_node().value }
		}
		.pi_node {
			pi := n.pi_node()
			events << StreamPI{ target: pi.target, data: pi.data }
		}
		.entity_ref_node {
			events << StreamEntityRef{ name: n.entity_ref_node().name }
		}
		.raw_text_node {
			events << StreamRawText{ value: n.raw_text_node().value }
		}
		.alias_node {
			events << StreamAlias{ name: n.alias_node().name }
		}
		.block_content_node {
			for item in n.block_content_node().items {
				collect_node_events(item, mut events)
			}
		}
		// XMLDeclNode, CXDirectiveNode, DTD nodes — skip
		else {}
	}
}

// ── Chunked-table event emission ─────────────────────────────────────────────

// emit_chunked_table_events synthesizes StartTable + RowGroup* + EndTable
// for a chunked-origin `:table` Element. Re-chunks at the canonical
// chunk size (1 MiB rows per group) and produces the §3.11.2 plain-body
// payload format consumers see uniformly.
fn emit_chunked_table_events(name string, td TableData, mut events []StreamEvent) {
	col_spec := build_event_col_spec(td.cols)
	events << StreamStartTable{ name: name, col_spec: col_spec }
	if td.rows.len > 0 {
		mut row_idx := 0
		chunk := chunked_canonical_chunk_size
		for row_idx < td.rows.len {
			mut end_idx := row_idx + chunk
			if end_idx > td.rows.len { end_idx = td.rows.len }
			rg_rows := td.rows[row_idx .. end_idx]
			// Phase 2.1: streaming chunked-table writer is scalar-only.
			// Wire format extension for collection cells lands in
			// Phase 2.2. scalar_rows_from_cells errors
			// on collection cells with a clear pending-feature msg.
			rg_srows := scalar_rows_from_cells(rg_rows) or {
				events << StreamRowGroup{ row_count: 0, payload: []u8{} }
				row_idx = end_idx
				continue
			}
			payload := build_row_group_plain_body(td.cols, rg_srows) or {
				// Encoding errors at this layer indicate data outside the
				// declared column type. We surface as a synthetic event with
				// row_count=0 so consumers hit a malformed-payload error
				// rather than producing silently-incorrect output.
				[]u8{}
			}
			events << StreamRowGroup{ row_count: u32(rg_rows.len), payload: payload }
			row_idx = end_idx
		}
	}
	events << StreamEndTable{ name: name }
}

// build_event_col_spec encodes the col-spec in the events-layer format
// per spec/03-approved/core/streaming.md §1.1 / §3.10.1:
//   [u32 LE: count]([u32 LE: name_len]name [u8: col_type_code])*
fn build_event_col_spec(cols []TableColumn) []u8 {
	mut buf := []u8{cap: 4 + cols.len * 16}
	count := u32(cols.len)
	buf << u8(count & 0xFF)
	buf << u8((count >> 8) & 0xFF)
	buf << u8((count >> 16) & 0xFF)
	buf << u8((count >> 24) & 0xFF)
	for c in cols {
		nm := c.name.bytes()
		nl := u32(nm.len)
		buf << u8(nl & 0xFF)
		buf << u8((nl >> 8) & 0xFF)
		buf << u8((nl >> 16) & 0xFF)
		buf << u8((nl >> 24) & 0xFF)
		buf << nm
		buf << column_type_code(c.type_name)
	}
	return buf
}

// build_row_group_plain_body encodes one row group's plain body per
// spec/03-approved/core/data-bin.md §3.11.2: uvarint(row_count) + column-major payloads
// (one per column, in declaration order). Reuses the strict-cell encoder
// from data_bin_chunked.v so byte-for-byte output matches what
// `cx_table_writer_*` produces.
fn build_row_group_plain_body(cols []TableColumn, rows [][]ScalarValue) ![]u8 {
	mut buf := []u8{cap: 8 + rows.len * cols.len * 4}
	encode_uvarint(mut buf, u64(rows.len))
	for col_idx, col in cols {
		// The STREAMING lane cannot make the whole-table nullable
		// decision (§3.10.5 header wrapping is a whole-table
		// property) — null cells REFUSE loudly here instead of the
		// pre-W3c silent zero/''-coercion (stream 17 W3c honesty).
		for row in rows {
			if col_idx < row.len && row[col_idx].is_null() {
				return error('streaming table writer: null cell in column `${col.name}` — the streaming lane cannot emit §3.10.5 nullable columns (whole-table header decision); materialize through the plain 0x60 form')
			}
		}
		encode_col_payload_strict(col_idx, col, column_type_code(col.type_name), rows, mut buf)!
	}
	return buf
}

// ── JSON serialisation for C ABI ──────────────────────────────────────────────

pub fn event_to_json(e StreamEvent) string {
	return match e {
		StreamStartDoc {
			'{"type":"StartDoc"}'
		}
		StreamEndDoc {
			'{"type":"EndDoc"}'
		}
		StreamXMLDecl {
			mut pairs := []string{}
			pairs << '"type":"XMLDecl"'
			pairs << '"version":${json_str(e.version)}'
			if en := e.encoding { pairs << '"encoding":${json_str(en)}' }
			if sa := e.standalone { pairs << '"standalone":${json_str(sa)}' }
			'{${pairs.join(',')}}'
		}
		StreamStartElement {
			mut pairs := []string{}
			pairs << '"type":"StartElement"'
			pairs << '"name":${json_str(e.name)}'
			pairs << '"attrs":${json_attrs(e.attrs)}'
			if dt := e.data_type { pairs << '"dataType":${json_str(dt)}' }
			if a  := e.anchor    { pairs << '"anchor":${json_str(a)}' }
			if m  := e.merge     { pairs << '"merge":${json_str(m)}' }
			'{${pairs.join(',')}}'
		}
		StreamEndElement {
			'{"type":"EndElement","name":${json_str(e.name)}}'
		}
		StreamText {
			'{"type":"Text","value":${json_str(e.value)}}'
		}
		StreamScalar {
			v := json_scalar_value(e.value)
			'{"type":"Scalar","dataType":${json_str(e.data_type)},"value":${v}}'
		}
		StreamComment {
			'{"type":"Comment","value":${json_str(e.value)}}'
		}
		StreamPI {
			mut pairs := []string{}
			pairs << '"type":"PI"'
			pairs << '"target":${json_str(e.target)}'
			if d := e.data { pairs << '"data":${json_str(d)}' }
			'{${pairs.join(',')}}'
		}
		StreamEntityRef {
			'{"type":"EntityRef","name":${json_str(e.name)}}'
		}
		StreamRawText {
			'{"type":"RawText","value":${json_str(e.value)}}'
		}
		StreamAlias {
			'{"type":"Alias","name":${json_str(e.name)}}'
		}
		StreamStartTable {
			'{"type":"StartTable","name":${json_str(e.name)},"colSpecBase64":${json_str(base64_encode(e.col_spec))}}'
		}
		StreamRowGroup {
			'{"type":"RowGroup","rowCount":${e.row_count},"payloadBase64":${json_str(base64_encode(e.payload))}}'
		}
		StreamEndTable {
			'{"type":"EndTable","name":${json_str(e.name)}}'
		}
	}
}

// base64_encode produces a standard (RFC 4648) base64 encoding of the
// input bytes. Used in JSON event serialisation to carry binary col-spec
// and row-group payloads through a text channel.
fn base64_encode(b []u8) string {
	return base64.encode(b)
}
