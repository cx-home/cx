# HTMX active-search

Adapted from <https://htmx.org/examples/active-search/>. The search
input posts to `/search` on keyup (debounced); the server filters the
user list and returns the replacement `<tbody>` fragment.

The filter is a CX `[?for] [where]` over `users.cx` — case-insensitive
substring match on name OR email (`filter-users` in
`examples/htmx/serve.cx`). The rows render via `user-rows`, a CX tree
serialized by `html:serialize`.

## Files

| File | Purpose |
| ---- | ------- |
| `users.cx` | the user list (pure data) |

The render defs live in `../serve.cx` (`search-page`, `user-rows`,
`filter-users`).
