module code

import v.embed_file

// stdlib_bundle_embedded_notd_cx_no_embedded_sources.v — the bundled module
// sources this repository embeds, each `$embed_file`-d from stdlib/<name>.cx,
// and the lookup by resolver name. Compiled into every cx but the link kit's
// (`make cli-kit`, -d cx_no_embedded_sources; cx-private#2008): an executable
// `cx build` makes from the kit carries only its program's import closure, in
// its payload, and the kit's image answers a bundled name from there
// (stdlib_bundle_embedded_d_cx_no_embedded_sources.v).

const stdlib_src_strings = embed_str($embed_file('../../stdlib/strings.cx'))
const stdlib_src_json = embed_str($embed_file('../../stdlib/json.cx'))
const stdlib_src_http_client = embed_str($embed_file('../../stdlib/http-client.cx'))
const stdlib_src_re = embed_str($embed_file('../../stdlib/re.cx'))
const stdlib_src_time = embed_str($embed_file('../../stdlib/time.cx'))
const stdlib_src_math = embed_str($embed_file('../../stdlib/math.cx'))
const stdlib_src_io = embed_str($embed_file('../../stdlib/io.cx'))
const stdlib_src_process = embed_str($embed_file('../../stdlib/process.cx'))
const stdlib_src_ffi = embed_str($embed_file('../../stdlib/ffi.cx'))
const stdlib_src_bytes = embed_str($embed_file('../../stdlib/bytes.cx'))
const stdlib_src_format = embed_str($embed_file('../../stdlib/format.cx'))
const stdlib_src_path = embed_str($embed_file('../../stdlib/path.cx'))
const stdlib_src_log = embed_str($embed_file('../../stdlib/log.cx'))
const stdlib_src_url = embed_str($embed_file('../../stdlib/url.cx'))
const stdlib_src_crypto = embed_str($embed_file('../../stdlib/crypto.cx'))
const stdlib_src_mime = embed_str($embed_file('../../stdlib/mime.cx'))
const stdlib_src_email = embed_str($embed_file('../../stdlib/email.cx'))
const stdlib_src_env = embed_str($embed_file('../../stdlib/env.cx'))
const stdlib_src_random = embed_str($embed_file('../../stdlib/random.cx'))
const stdlib_src_sched = embed_str($embed_file('../../stdlib/sched.cx'))
const stdlib_src_test = embed_str($embed_file('../../stdlib/test.cx'))
const stdlib_src_csv = embed_str($embed_file('../../stdlib/csv.cx'))
const stdlib_src_geo = embed_str($embed_file('../../stdlib/geo.cx'))
const stdlib_src_graph = embed_str($embed_file('../../stdlib/graph.cx'))
const stdlib_src_i18n = embed_str($embed_file('../../stdlib/i18n.cx'))
const stdlib_src_prof = embed_str($embed_file('../../stdlib/prof.cx'))
const stdlib_src_perf = embed_str($embed_file('../../stdlib/perf.cx'))
const stdlib_src_fp = embed_str($embed_file('../../stdlib/fp.cx'))
const stdlib_src_bus = embed_str($embed_file('../../stdlib/bus.cx'))
const stdlib_src_authz = embed_str($embed_file('../../stdlib/authz.cx'))
const stdlib_src_did = embed_str($embed_file('../../stdlib/did.cx'))
const stdlib_src_vc = embed_str($embed_file('../../stdlib/vc.cx'))
const stdlib_src_xsp = embed_str($embed_file('../../stdlib/xsp.cx'))
const stdlib_src_jsonrpc = embed_str($embed_file('../../stdlib/jsonrpc.cx'))
const stdlib_src_jsonschema = embed_str($embed_file('../../stdlib/jsonschema.cx'))
const stdlib_src_graphql = embed_str($embed_file('../../stdlib/graphql.cx'))
const stdlib_src_soap = embed_str($embed_file('../../stdlib/soap.cx'))
const stdlib_src_ws = embed_str($embed_file('../../stdlib/ws.cx'))
const stdlib_src_diagram = embed_str($embed_file('../../stdlib/diagram.cx'))
const stdlib_src_map = embed_str($embed_file('../../stdlib/map.cx'))
const stdlib_src_array = embed_str($embed_file('../../stdlib/array.cx'))
const stdlib_src_set = embed_str($embed_file('../../stdlib/set.cx'))
const stdlib_src_heap = embed_str($embed_file('../../stdlib/heap.cx'))
const stdlib_src_decision = embed_str($embed_file('../../stdlib/decision.cx'))
const stdlib_src_pdf = $embed_file('../../stdlib/pdf.cx').to_string()
const stdlib_src_image = $embed_file('../../stdlib/image.cx').to_string()
const stdlib_src_zip = embed_str($embed_file('../../stdlib/zip.cx'))
const stdlib_src_xlsx = embed_str($embed_file('../../stdlib/xlsx.cx'))
const stdlib_src_openpgp = embed_str($embed_file('../../stdlib/openpgp.cx'))
const stdlib_src_table = embed_str($embed_file('../../stdlib/table.cx'))
const stdlib_src_oidc = embed_str($embed_file('../../stdlib/oidc.cx'))
const stdlib_src_tar = embed_str($embed_file('../../stdlib/tar.cx'))
const stdlib_src_parquet = embed_str($embed_file('../../stdlib/parquet.cx'))
const stdlib_src_term = embed_str($embed_file('../../stdlib/term.cx'))
const stdlib_src_scim = embed_str($embed_file('../../stdlib/scim.cx'))
const stdlib_src_saml = embed_str($embed_file('../../stdlib/saml.cx'))
const stdlib_src_sasl = embed_str($embed_file('../../stdlib/sasl.cx'))
const stdlib_src_supervise = embed_str($embed_file('../../stdlib/supervise.cx'))
const stdlib_src_ft = embed_str($embed_file('../../stdlib/ft.cx'))
const stdlib_src_hash = embed_str($embed_file('../../stdlib/hash.cx'))
const stdlib_src_html = embed_str($embed_file('../../stdlib/html.cx'))
const stdlib_src_locale = embed_str($embed_file('../../stdlib/locale.cx'))
const stdlib_src_similar = embed_str($embed_file('../../stdlib/similar.cx'))
const stdlib_src_uuid = embed_str($embed_file('../../stdlib/uuid.cx'))
const stdlib_src_validate = embed_str($embed_file('../../stdlib/validate.cx'))

// embedded_stdlib_source answers the source this binary embeds for a
// cx-stdlib/* resolver name, none for any other.
fn embedded_stdlib_source(name string) ?string {
	return match name {
		'cx-stdlib/strings' { stdlib_src_strings }
		'cx-stdlib/json'    { stdlib_src_json }
		'cx-stdlib/http-client' { stdlib_src_http_client }
		'cx-stdlib/re'      { stdlib_src_re }
		'cx-stdlib/time'    { stdlib_src_time }
		'cx-stdlib/math'    { stdlib_src_math }
		'cx-stdlib/io'      { stdlib_src_io }
		'cx-stdlib/bytes'   { stdlib_src_bytes }
		'cx-stdlib/format'  { stdlib_src_format }
		'cx-stdlib/path'    { stdlib_src_path }
		'cx-stdlib/log'     { stdlib_src_log }
		'cx-stdlib/hash'    { stdlib_src_hash }
		'cx-stdlib/env'     { stdlib_src_env }
		'cx-stdlib/test'    { stdlib_src_test }
		'cx-stdlib/term'    { stdlib_src_term }
		'cx-stdlib/random'  { stdlib_src_random }
		'cx-stdlib/uuid'    { stdlib_src_uuid }
		'cx-stdlib/csv'     { stdlib_src_csv }
		'cx-stdlib/url'     { stdlib_src_url }
		'cx-stdlib/crypto'  { stdlib_src_crypto }
		'cx-stdlib/geo'     { stdlib_src_geo }
		'cx-stdlib/graph'   { stdlib_src_graph }
		'cx-stdlib/mime'    { stdlib_src_mime }
		'cx-stdlib/validate' { stdlib_src_validate }
		'cx-stdlib/email'   { stdlib_src_email }
		'cx-stdlib/html'    { stdlib_src_html }
		'cx-stdlib/i18n'     { stdlib_src_i18n }
		'cx-stdlib/locale'  { stdlib_src_locale }
		'cx-stdlib/ft'      { stdlib_src_ft }
		'cx-stdlib/similar' { stdlib_src_similar }
		'cx-stdlib/prof'    { stdlib_src_prof }
		'cx-stdlib/perf'    { stdlib_src_perf }
		'cx-stdlib/process' { stdlib_src_process }
		'cx-stdlib/ffi'     { stdlib_src_ffi }
		'cx-stdlib/fp'      { stdlib_src_fp }
		'cx-stdlib/bus'     { stdlib_src_bus }
		'cx-stdlib/authz'   { stdlib_src_authz }
		'cx-stdlib/sched'   { stdlib_src_sched }
		'cx-stdlib/did'     { stdlib_src_did }
		'cx-stdlib/vc'      { stdlib_src_vc }
		'cx-stdlib/xsp'     { stdlib_src_xsp }
		'cx-stdlib/jsonrpc' { stdlib_src_jsonrpc }
		'cx-stdlib/jsonschema' { stdlib_src_jsonschema }
		'cx-stdlib/graphql'  { stdlib_src_graphql }
		'cx-stdlib/soap'     { stdlib_src_soap }
		'cx-stdlib/ws'       { stdlib_src_ws }
		'cx-stdlib/supervise' { stdlib_src_supervise }
		'cx-stdlib/diagram' { stdlib_src_diagram }
		'cx-stdlib/map'     { stdlib_src_map }
		'cx-stdlib/array'   { stdlib_src_array }
		'cx-stdlib/set'     { stdlib_src_set }
		'cx-stdlib/heap'    { stdlib_src_heap }
		'cx-stdlib/decision' { stdlib_src_decision }
		'cx-stdlib/pdf'     { stdlib_src_pdf }
		'cx-stdlib/image'   { stdlib_src_image }
		'cx-stdlib/oidc'    { stdlib_src_oidc }
		'cx-stdlib/tar'     { stdlib_src_tar }
		'cx-stdlib/parquet' { stdlib_src_parquet }
		'cx-stdlib/scim'    { stdlib_src_scim }
		'cx-stdlib/saml'    { stdlib_src_saml }
		'cx-stdlib/sasl'    { stdlib_src_sasl }
		'cx-stdlib/zip'     { stdlib_src_zip }
		'cx-stdlib/xlsx'    { stdlib_src_xlsx }
		'cx-stdlib/openpgp' { stdlib_src_openpgp }
		'cx-stdlib/table'   { stdlib_src_table }
		else                { none }
	}
}

// payload_bundled_names: an image that embeds its sources takes none from a
// payload (stdlib_bundle_embedded_d_cx_no_embedded_sources.v).
fn payload_bundled_names() []string {
	return []string{}
}
