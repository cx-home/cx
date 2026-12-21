# ingestion — validation failures are quarantined with the reason (our suite)

# a csv whose second row is short
POST {{host}}/api/documents?name=orders.csv
Authorization: Bearer {{token_ivan}}
```
id,item,qty
1,bolts,40
2,nuts
3,washers,12
```
HTTP 422
[Captures]
bad_csv_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.state" == "quarantined"
jsonpath "$.document.reason" == "row 3: row has 2 fields, header has 3"
jsonpath "$.document.records" == 0

# the same bytes again: the same quarantine, nothing new
POST {{host}}/api/documents?name=orders-retry.csv
Authorization: Bearer {{token_ivan}}
```
id,item,qty
1,bolts,40
2,nuts
3,washers,12
```
HTTP 422
[Asserts]
jsonpath "$.document.id" == "{{bad_csv_id}}"
jsonpath "$.document.name" == "orders.csv"
jsonpath "$.document.reason" == "row 3: row has 2 fields, header has 3"

POST {{host}}/api/documents?name=broken.json
Authorization: Bearer {{token_ivan}}
`{"region": "eu-west",`
HTTP 422
[Asserts]
jsonpath "$.document.state" == "quarantined"
jsonpath "$.document.reason" == "is not valid JSON"

# 0xFF is never UTF-8
POST {{host}}/api/documents?name=garbled.txt
Authorization: Bearer {{token_ivan}}
base64,SGVsbG8g/yB3b3JsZA==;
HTTP 422
[Asserts]
jsonpath "$.document.reason" == "is not valid UTF-8"

POST {{host}}/api/documents?name=garbled.csv
Authorization: Bearer {{token_ivan}}
base64,YSxiCjEs/wo=;
HTTP 422
[Asserts]
jsonpath "$.document.type" == "csv"
jsonpath "$.document.reason" == "is not valid UTF-8"

# a reader never sees the quarantine
GET {{host}}/api/documents/{{bad_csv_id}}
Authorization: Bearer {{token_rhea}}
HTTP 404
[Asserts]
jsonpath "$.errors.document[0]" == "not found"

GET {{host}}/api/quarantine
Authorization: Bearer {{token_rhea}}
HTTP 403
[Asserts]
jsonpath "$.errors.role[0]" == "is not granted"

GET {{host}}/api/quarantine
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.count" == 4
jsonpath "$.documents[0].name" == "garbled.csv"
jsonpath "$.documents[3].name" == "orders.csv"
jsonpath "$.documents[*].state" contains "quarantined"

GET {{host}}/api/quarantine/{{bad_csv_id}}
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.document.reason" == "row 3: row has 2 fields, header has 3"

# a steward deletes it; it may then be received again (still invalid: quarantined anew)
DELETE {{host}}/api/documents/{{bad_csv_id}}
Authorization: Bearer {{token_stella}}
HTTP 204

GET {{host}}/api/quarantine/{{bad_csv_id}}
Authorization: Bearer {{token_stella}}
HTTP 404

POST {{host}}/api/documents?name=orders-fixed-name.csv
Authorization: Bearer {{token_ivan}}
```
id,item,qty
1,bolts,40
2,nuts
3,washers,12
```
HTTP 422
[Asserts]
jsonpath "$.document.id" == "{{bad_csv_id}}"
jsonpath "$.document.name" == "orders-fixed-name.csv"
