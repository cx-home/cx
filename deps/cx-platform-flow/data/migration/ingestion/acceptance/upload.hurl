# ingestion — upload, idempotency, retrieval (our suite)

# a csv with a quoted field: stored, two records keyed by the header
POST {{host}}/api/documents?name=people.csv
Authorization: Bearer {{token_ivan}}
```
name,city,joined
Ada Lovelace,London,1843
"Hopper, Grace",Arlington,1952
```
HTTP 201
[Captures]
csv_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.id" matches /^[0-9a-f]{64}$/
jsonpath "$.document.name" == "people.csv"
jsonpath "$.document.type" == "csv"
jsonpath "$.document.source" == "upload"
jsonpath "$.document.receivedBy" == "ivan"
jsonpath "$.document.receivedAt" matches /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$/
jsonpath "$.document.state" == "stored"
jsonpath "$.document.reason" == null
jsonpath "$.document.records" == 2
jsonpath "$.document.fields" count == 3
jsonpath "$.document.fields[0]" == "name"
jsonpath "$.document.fields[1]" == "city"
jsonpath "$.document.fields[2]" == "joined"

# the same bytes under another name: nothing new, the first name stays
POST {{host}}/api/documents?name=people-again.csv
Authorization: Bearer {{token_ivan}}
```
name,city,joined
Ada Lovelace,London,1843
"Hopper, Grace",Arlington,1952
```
HTTP 200
[Asserts]
jsonpath "$.document.id" == "{{csv_id}}"
jsonpath "$.document.name" == "people.csv"

GET {{host}}/api/documents/{{csv_id}}/records
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 2
jsonpath "$.records[0].name" == "Ada Lovelace"
jsonpath "$.records[0].joined" == "1843"
jsonpath "$.records[1].name" == "Hopper, Grace"
jsonpath "$.records[1].city" == "Arlington"

GET {{host}}/api/documents/{{csv_id}}/content
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
header "Content-Type" startsWith "text/csv"
body contains "\"Hopper, Grace\",Arlington,1952"

# a json array: one record per element, fields from the first record in order
POST {{host}}/api/documents?name=stock.json
Authorization: Bearer {{token_ivan}}
`[{"sku":"A-1","qty":3},{"sku":"B-2","qty":5},{"sku":"C-3","qty":0}]`
HTTP 201
[Captures]
json_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.type" == "json"
jsonpath "$.document.size" == 67
jsonpath "$.document.records" == 3
jsonpath "$.document.fields[0]" == "sku"
jsonpath "$.document.fields[1]" == "qty"

GET {{host}}/api/documents/{{json_id}}/records
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 3
jsonpath "$.records[2].sku" == "C-3"
jsonpath "$.records[2].qty" == 0

GET {{host}}/api/documents/{{json_id}}/content
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
header "Content-Type" startsWith "application/json"
body == "[{\"sku\":\"A-1\",\"qty\":3},{\"sku\":\"B-2\",\"qty\":5},{\"sku\":\"C-3\",\"qty\":0}]"

# a json object: one record
POST {{host}}/api/documents?name=settings.json
Authorization: Bearer {{token_ivan}}
`{"region":"eu-west","replicas":2}`
HTTP 201
[Asserts]
jsonpath "$.document.records" == 1
jsonpath "$.document.fields[0]" == "region"
jsonpath "$.document.fields[1]" == "replicas"

# text: stored, no records
POST {{host}}/api/documents?name=memo.txt
Authorization: Bearer {{token_ivan}}
`The quarterly memo mentions Zeppelin logistics.`
HTTP 201
[Captures]
text_id: jsonpath "$.document.id"
[Asserts]
jsonpath "$.document.type" == "text"
jsonpath "$.document.size" == 47
jsonpath "$.document.records" == 0
jsonpath "$.document.fields" count == 0

GET {{host}}/api/documents/{{text_id}}/records
Authorization: Bearer {{token_rhea}}
HTTP 409
[Asserts]
jsonpath "$.errors.type[0]" == "has no records"

GET {{host}}/api/documents/{{text_id}}/content
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
header "Content-Type" == "text/plain; charset=utf-8"
body == "The quarterly memo mentions Zeppelin logistics."

GET {{host}}/api/documents/{{text_id}}
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.document.id" == "{{text_id}}"
jsonpath "$.document.name" == "memo.txt"
