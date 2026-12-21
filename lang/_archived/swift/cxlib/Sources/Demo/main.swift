import CXLib

// ── Document Model Demo ───────────────────────────────────────────────────────

let cxInput = """
[config version='1.0' debug=false
  [server host=localhost port=8080]
  [database url='postgres://localhost/mydb' pool=10]
  [cache enabled=true ttl=300]
]
"""

print("=== Document Model ===\n")

// 1. Parse
let doc = try CXDocument.parse(cxInput)

// 2. Read: get server element, print host and port attrs
let server = doc.at("config/server")!
print("host:", server.attr("host") ?? "nil")
print("port:", server.attr("port") ?? "nil")

// 3. Update: change host to prod.example.com
server.setAttr("host", value: "prod.example.com")

// 4. Create: add a new timeout child to server
let timeout = Element("timeout", attrs: [Attr("seconds", 30, dataType: "int")])
server.append(.element(timeout))

// 5. Delete: remove cache child from config
let config = doc.at("config")!
let cache = config.get("cache")!
config.remove(.element(cache))

// 6. Print result
print("\nModified document:")
print(doc.toCx())

// ── Streaming Demo ────────────────────────────────────────────────────────────

print("\n=== Streaming ===\n")

let events = try CXDocument.stream(cxInput)
for ev in events {
    if ev.type == "StartElement" {
        let attrStr = ev.attrs.map { "\($0.name)=\($0.value ?? "nil")" }.joined(separator: " ")
        print("\(ev.type) \(ev.name ?? "") \(attrStr)")
    } else {
        print(ev.type)
    }
}

// ── CXPath & Transform Demo ───────────────────────────────────────────────────

print("\n=== CX code (evalCode, v0.7.6) ===\n")

let servicesSrc = """
[services
  [service name=auth  port=8080 active=true]
  [service name=api   port=9000 active=false]
  [service name=web   port=80   active=true]
]
"""

// Replaces the v0.7.0 svcDoc.select/transform demo block — build a
// [?find PATTERN :yield expr] program (spec/code.md §5).
let activeNames = try CXLib.evalCode(
    servicesSrc,
    "[?find [service active=true] :yield $/@name]",
    "cx"
)
print("active services:", activeNames)
