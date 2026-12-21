# HTMX click-to-load

Adapted from <https://htmx.org/examples/click-to-load/>. A `[?for]`
renders the agent rows plus a `Load more` sentinel row; clicking it
`hx-get`s `/agents?page=2`, which returns the next fragment (the
dataset is fixed, so page 2 ends the list).

## Files

| File | Purpose |
| ---- | ------- |
| `agents.cx` | the agent list (pure data) |

The render def lives in `../serve.cx` (`agent-rows`).
