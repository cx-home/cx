# ingestion — after run.cx restarts the server on the same store (our suite, runs last)

GET {{host}}/api/documents
Authorization: Bearer {{token_rhea}}
HTTP 200
[Captures]
memo_id: jsonpath "$.documents[?(@.name == 'memo.txt')].id"
[Asserts]
jsonpath "$.count" == 10

GET {{host}}/api/documents/{{memo_id}}/content
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
body == "The quarterly memo mentions Zeppelin logistics."

GET {{host}}/api/quarantine
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.count" == 9

# a quarantine mailed before the restart is not mailed again by the new server's first pump (rule 10)
GET {{host}}/api/mail
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.sinks[0].sent" >= 1
jsonpath "$.accepted" count == 0

# a workbook's records are read from its bytes after the restart
GET {{host}}/api/documents?type=xlsx
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 3
jsonpath "$.documents[0].name" == "regions.xlsx"
jsonpath "$.documents[0].records" == 4

# idempotency survives the restart
POST {{host}}/api/documents?name=memo-after-restart.txt
Authorization: Bearer {{token_ivan}}
`The quarterly memo mentions Zeppelin logistics.`
HTTP 200
[Asserts]
jsonpath "$.document.id" == "{{memo_id}}"
jsonpath "$.document.name" == "memo.txt"
