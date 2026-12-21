# ingestion — the drop directory (our suite). run.cx copies inbox/ to a fresh INGESTION_INBOX:
#   a-readings.csv (valid, 3 records)   b-config.json (valid)   c-bad.csv (row 1 long)
#   d-notes.txt (valid)                 e-image.png (refused: type)
#   f-memo-copy.txt (the same bytes as upload.hurl's memo.txt: a duplicate)
#   g-sales.xlsx (valid, 2 records)     h-broken.xlsx (g-sales.xlsx cut at 199 bytes: not a workbook)

POST {{host}}/api/sources/inbox/scan
Authorization: Bearer {{token_rhea}}
HTTP 403
[Asserts]
jsonpath "$.errors.role[0]" == "is not granted"

POST {{host}}/api/sources/inbox/scan
Authorization: Bearer {{token_ivan}}
HTTP 200
[Asserts]
jsonpath "$.scan.seen" == 8
jsonpath "$.scan.stored" == 4
jsonpath "$.scan.duplicates" == 1
jsonpath "$.scan.quarantined" == 2
jsonpath "$.scan.refused" == 1

GET {{host}}/api/documents?q=a-readings
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].source" == "inbox"
jsonpath "$.documents[0].receivedBy" == "ivan"
jsonpath "$.documents[0].records" == 3
jsonpath "$.documents[0].fields[0]" == "sensor"

GET {{host}}/api/documents?q=g-sales&type=xlsx
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].source" == "inbox"
jsonpath "$.documents[0].records" == 2
jsonpath "$.documents[0].fields[0]" == "rep"
jsonpath "$.documents[0].fields[2]" == "closed"

# the duplicate kept the first name and source
GET {{host}}/api/documents?q=zeppelin
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].name" == "memo.txt"
jsonpath "$.documents[0].source" == "upload"

GET {{host}}/api/quarantine
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.documents[0].name" == "h-broken.xlsx"
jsonpath "$.documents[0].source" == "inbox"
jsonpath "$.documents[0].reason" == "is not a valid workbook: E_XLSX_MALFORMED: not an .xlsx package: zip: no end-of-central-directory record found"
jsonpath "$.documents[1].name" == "c-bad.csv"
jsonpath "$.documents[1].source" == "inbox"
jsonpath "$.documents[1].reason" == "row 2: row has 3 fields, header has 2"

# files stay in place: a second scan receives nothing new
POST {{host}}/api/sources/inbox/scan
Authorization: Bearer {{token_ivan}}
HTTP 200
[Asserts]
jsonpath "$.scan.seen" == 8
jsonpath "$.scan.stored" == 0
jsonpath "$.scan.duplicates" == 7
jsonpath "$.scan.quarantined" == 0
jsonpath "$.scan.refused" == 1
