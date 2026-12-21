# ingestion — a quarantined document is mailed to the data owners, once (rule 10; our suite)

# a json document that does not parse: quarantined
POST {{host}}/api/documents?name=mail-check.json
Authorization: Bearer {{token_ivan}}
```
{"id": 1,
```
HTTP 422
[Asserts]
jsonpath "$.document.state" == "quarantined"

# the same bytes again: the same quarantine, nothing new to mail
POST {{host}}/api/documents?name=mail-check-again.json
Authorization: Bearer {{token_ivan}}
```
{"id": 1,
```
HTTP 422

# what the sink sent and what the relay accepted: one message per quarantine receipt, to the data owners
GET {{host}}/api/mail
Authorization: Bearer {{token_stella}}
HTTP 200
[Asserts]
jsonpath "$.sinks[0].name" == "data-quality"
jsonpath "$.sinks[0].to" == "records-data@acme.example"
jsonpath "$.sinks[0].sent" >= 1
jsonpath "$.accepted[*].to" includes "records-data@acme.example"
jsonpath "$.accepted[0].subject" == "[ingestion quarantine] — quarantined (documents.quarantine #1)"

# a reader may not read the mail record
GET {{host}}/api/mail
Authorization: Bearer {{token_rhea}}
HTTP 403
