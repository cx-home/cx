# HTMX click-to-edit

Adapted from <https://htmx.org/examples/click-to-edit/>. The contact
card's button `hx-get`s the edit form; Save `hx-put`s the fields back
and the server returns the refreshed card.

Edits persist in a `mem://` journal stream: each PUT appends the full
`[contact …]` element (`journal:append`), and the current contact is
the last event (`contact-now` in `examples/htmx/serve.cx`). Restarting
the server resets to `contact.cx` — demo semantics.

## Files

| File | Purpose |
| ---- | ------- |
| `contact.cx` | the seed contact (pure data) |

The render defs live in `../serve.cx` (`contact-view`, `contact-edit`,
`contact-now`).
