# ingestion — refusals (our suite). run.cx writes big.bin (1048577 bytes) under --file-root.

GET {{host}}/api/documents
HTTP 401
[Asserts]
jsonpath "$.errors.token[0]" == "is missing"

GET {{host}}/api/documents
Authorization: Bearer not-a-token
HTTP 401
[Asserts]
jsonpath "$.errors.token[0]" == "is invalid"

GET {{host}}/api/documents
Authorization: Bearer {{token_noah}}
HTTP 403
[Asserts]
jsonpath "$.errors.role[0]" == "is not granted"

POST {{host}}/api/documents?name=x.txt
Authorization: Bearer {{token_rhea}}
`a reader cannot upload`
HTTP 403
[Asserts]
jsonpath "$.errors.role[0]" == "is not granted"

DELETE {{host}}/api/documents/0000000000000000000000000000000000000000000000000000000000000000
Authorization: Bearer {{token_ivan}}
HTTP 403
[Asserts]
jsonpath "$.errors.role[0]" == "is not granted"

POST {{host}}/api/documents
Authorization: Bearer {{token_ivan}}
`no name`
HTTP 422
[Asserts]
jsonpath "$.errors.name[0]" == "can't be blank"

POST {{host}}/api/documents?name=diagram.png
Authorization: Bearer {{token_ivan}}
`not really a png`
HTTP 415
[Asserts]
jsonpath "$.errors.type[0]" == "is not supported"

POST {{host}}/api/documents?name=README
Authorization: Bearer {{token_ivan}}
`no extension`
HTTP 415
[Asserts]
jsonpath "$.errors.type[0]" == "is not supported"

POST {{host}}/api/documents?name=empty.txt
Authorization: Bearer {{token_ivan}}
HTTP 422
[Asserts]
jsonpath "$.errors.content[0]" == "can't be empty"

POST {{host}}/api/documents?name=big.txt
Authorization: Bearer {{token_ivan}}
file,big.bin;
HTTP 413
[Asserts]
jsonpath "$.errors.content[0]" == "is too large"

GET {{host}}/api/documents/0000000000000000000000000000000000000000000000000000000000000000
Authorization: Bearer {{token_rhea}}
HTTP 404
[Asserts]
jsonpath "$.errors.document[0]" == "not found"

GET {{host}}/api/documents/0000000000000000000000000000000000000000000000000000000000000000/content
Authorization: Bearer {{token_rhea}}
HTTP 404

DELETE {{host}}/api/documents/0000000000000000000000000000000000000000000000000000000000000000
Authorization: Bearer {{token_stella}}
HTTP 404

# nothing refused was kept
GET {{host}}/api/documents?q=really
Authorization: Bearer {{token_rhea}}
HTTP 200
[Asserts]
jsonpath "$.count" == 0
