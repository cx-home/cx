# ingestion — workbooks (our suite, after errors.hurl). run.cx copies acceptance/sheets/ to the
# file root, written by acceptance/sheets.cx:
#   orders.xlsx  (one sheet: text, int, float, date, datetime, bool, an empty cell; 3 records)
#   regions.xlsx (North 2 rows, Notes empty, South 2 rows with an empty cell; 4 records)
#   ragged.xlsx  (Stock: row 3 has a value past the header's two columns)

# one sheet: stored, its rows keyed by the header, the cells typed as the workbook holds them
POST {{host}}/api/documents?name=orders.xlsx
Authorization: Bearer {{token_ivan}}
file,sheets/orders.xlsx;
HTTP 201
[Captures]
xlsx_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.id" matches /^[0-9a-f]{64}$/
jsonpath "$.document.name" == "orders.xlsx"
jsonpath "$.document.type" == "xlsx"
jsonpath "$.document.source" == "upload"
jsonpath "$.document.state" == "stored"
jsonpath "$.document.reason" == null
jsonpath "$.document.records" == 3
jsonpath "$.document.fields" count == 5
jsonpath "$.document.fields[0]" == "sku"
jsonpath "$.document.fields[3]" == "shipped"
jsonpath "$.document.fields[4]" == "paid"

GET {{host}}/api/documents/{{xlsx_id}}/records
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 3
jsonpath "$.records[0].sku" == "A-1"
jsonpath "$.records[0].qty" == 3
jsonpath "$.records[0].price" == 9.5
jsonpath "$.records[0].shipped" == "2026-10-20"
jsonpath "$.records[0].paid" == true
jsonpath "$.records[1].qty" == null
jsonpath "$.records[1].shipped" == "2026-10-21T09:30:00"
jsonpath "$.records[1].paid" == false
jsonpath "$.records[2].sku" == "C-3"

# the bytes come back as received, typed as a workbook
GET {{host}}/api/documents/{{xlsx_id}}/content
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
header "Content-Type" == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
bytes count == 3590

# the same bytes under another name: nothing new, the first name stays
POST {{host}}/api/documents?name=orders-copy.xlsx
Authorization: Bearer {{token_ivan}}
file,sheets/orders.xlsx;
HTTP 200
[Asserts]
jsonpath "$.document.id" == "{{xlsx_id}}"
jsonpath "$.document.name" == "orders.xlsx"

# many sheets: every sheet's rows in workbook order, an empty sheet contributes none
POST {{host}}/api/documents?name=regions.xlsx
Authorization: Bearer {{token_ivan}}
file,sheets/regions.xlsx;
HTTP 201
[Captures]
regions_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.records" == 4
jsonpath "$.document.fields[1]" == "manager"

GET {{host}}/api/documents/{{regions_id}}/records
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 4
jsonpath "$.records[0].region" == "Tromsø"
jsonpath "$.records[1].target" == 80
jsonpath "$.records[2].region" == "Kristiansand"
jsonpath "$.records[3].manager" == null

# a workbook's cells are searched; type= narrows to workbooks
GET {{host}}/api/documents?q=kari%20dahl&type=xlsx
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].name" == "regions.xlsx"

# a row wider than its header: quarantined, the sheet and the row named
POST {{host}}/api/documents?name=ragged.xlsx
Authorization: Bearer {{token_ivan}}
file,sheets/ragged.xlsx;
HTTP 422
[Captures]
ragged_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.state" == "quarantined"
jsonpath "$.document.type" == "xlsx"
jsonpath "$.document.reason" == "sheet Stock row 3: row has 3 cells, header has 2"
jsonpath "$.document.records" == 0

# bytes that are not a workbook: quarantined with the codec's message
POST {{host}}/api/documents?name=report.xlsx
Authorization: Bearer {{token_ivan}}
`name,total`
HTTP 422
[Asserts]
jsonpath "$.document.state" == "quarantined"
jsonpath "$.document.reason" == "is not a valid workbook: E_XLSX_MALFORMED: not an .xlsx package: zip: input shorter than an end-of-central-directory record"

GET {{host}}/api/quarantine/{{ragged_id}}
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.document.name" == "ragged.xlsx"

GET {{host}}/api/documents/{{ragged_id}}
Authorization: Bearer {{token_rhea}}
HTTP 404
