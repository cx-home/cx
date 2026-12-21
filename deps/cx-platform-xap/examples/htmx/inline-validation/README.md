# HTMX inline-validation

Adapted from <https://htmx.org/examples/inline-validation/>. Each form
field carries `hx-post=/signup/validate` + `hx-trigger=change`; the
server validates the one posted field and returns the error text (or a
green check) into the field's `.error` div.

The validators are CX (`validate-username` / `-email` / `-password` in
`examples/htmx/serve.cx`): string length via `strings:length`, charset
via `re:matches`, and the posted field is picked out of the form map by
a `[?match]` map pattern.

## Files

| File | Purpose |
| ---- | ------- |
| `signup.cx` | example validation states (pure data) |
