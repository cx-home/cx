# ingestion — search over stored documents (our suite; runs after upload.hurl and quarantine.hurl)

# a term in a text's content, any case
GET {{host}}/api/documents?q=zeppelin
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].name" == "memo.txt"

# a term in a csv's field values (the quoted one)
GET {{host}}/api/documents?q=hopper
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].name" == "people.csv"

# a term in a json document's values
GET {{host}}/api/documents?q=EU-WEST
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].name" == "settings.json"

# a term in the name
GET {{host}}/api/documents?q=stock
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 1
jsonpath "$.documents[0].type" == "json"

# quarantined documents are never found
GET {{host}}/api/documents?q=washers
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 0

# type narrows; newest first
GET {{host}}/api/documents?type=json
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 2
jsonpath "$.documents[0].name" == "settings.json"
jsonpath "$.documents[1].name" == "stock.json"

GET {{host}}/api/documents
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 4
jsonpath "$.documents[0].name" == "memo.txt"
jsonpath "$.documents[3].name" == "people.csv"
jsonpath "$.documents[*].state" not contains "quarantined"

GET {{host}}/api/documents?q=nothing-matches-this
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 0
jsonpath "$.documents" count == 0
