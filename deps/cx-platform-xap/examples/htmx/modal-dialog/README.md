# HTMX modal-dialog

Adapted from <https://htmx.org/examples/modal-custom/>. The Open
button `hx-get`s `/modal/user-info`, which renders `modal.cx` — a
`[modal]` element whose nested `[field label=… value=…]` children are
the dialog rows — and appends the backdrop to `<body>`. The close
button swaps the backdrop with the empty `/modal/…/close` response.

## Files

| File | Purpose |
| ---- | ------- |
| `modal.cx` | the modal definition (pure data) |

The render def lives in `../serve.cx` (`modal-fragment`).
