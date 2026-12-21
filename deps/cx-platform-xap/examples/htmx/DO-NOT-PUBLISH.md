# DO NOT PUBLISH — pending owner review of the rewritten demo

**Status:** the 2026-05-19 parking reasons are CLOSED as of 2026-08-23 —
the Python server is gone. `serve.cx` (#922, RULED: BC-2) is the whole
demo now: routing, templates, validation, filtering, and state in one CX
file on `[?http-service]`, no other runtime. This gate file remains only
because publication of the examples tree is an owner decision (the public
mirror runs on an allowlist); remove it on the owner's word.

## What the rewrite delivers (the original value proposition, verified live)

- **One CX file** (`serve.cx`, ~350 lines incl. the page CSS) replaces
  497 lines of Python + five retired-syntax template files.
- Routing is the declarative `[?http-service]` resource table
  (code.md §10.3), with `:name` path params.
- Templates are `[?def]`s building CX trees; `html:serialize` emits the
  fragments (escaping included).
- The active-search filter is a `[?for] [where]` over the data document —
  the thing the 2026-05 server did Python-side because the old engine
  could not.
- Validation (inline-validation) is CX string/regex logic.
- Click-to-edit's mutable contact is a `mem://` journal stream —
  append-per-edit, current = last event.
- The data documents (`users.cx`, `agents.cx`, `contact.cx`, `signup.cx`,
  `modal.cx`) are unchanged pure data.

## Run

```
vcx/target/cx --allow-read --allow-net --allow-clock examples/htmx/serve.cx
```

Open http://localhost:8700/ — or `--port=9000` as a program argument (#926's argv surface, dogfooded).

Every route verified live 2026-08-23: index, five demo pages, POST /search
filtering, GET /agents pagination, POST /signup/validate (all four
validators), modal open/close, contact GET/edit/PUT with journal
persistence, 404s.
