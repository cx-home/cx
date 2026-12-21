# push-kit — live Web Push deliveries, by hand

One served page for checking Web Push ([xap.md §29](../../../../spec/03-approved/xap/xap.md))
on real browsers: Chrome, Firefox, Safari on macOS, and Safari on an iPhone or iPad
from a home-screen install. The page subscribes the browser; its Send button
publishes a `[notify to=":all" …]` on a fabric stream; the bridge's consumer
(§29.2, `push: {from: …}`) encrypts (RFC 8291), signs (RFC 8292 VAPID) and POSTs
it to every subscribed browser's push service (RFC 8030).

## Run

From this directory, with a cx built from the current head:

```sh
cx --allow-net --allow-read --allow-write --allow-clock --allow-random --allow-env serve.cx
```

It prints `serving tenant "kit" on http://127.0.0.1:8790`. The first run writes
the VAPID key to `vapid-key.cx` (not tracked) and every later run reuses it, so a
browser's subscription survives a restart.

## The desktop browsers (Chrome, Firefox, Safari on macOS)

`http://localhost` is a secure context, so no certificate is needed:

1. Open http://localhost:8790/ in the browser.
2. Press **Subscribe this browser** and allow notifications. The status line
   reads `notifications: granted — subscribed (<push service host>)`:
   `fcm.googleapis.com` (Chrome), `updates.push.services.mozilla.com` (Firefox),
   `web.push.apple.com` (Safari).
3. Type a title and a body under **Send** and press the button. Each subscribed
   browser shows the notification; clicking it focuses or opens the page.

Subscribe every browser first, then one Send reaches all of them. Close the tab
before sending to see a delivery to a closed page.

## iPhone or iPad (iOS 16.4 or later)

iOS gives the Push API only to a page installed on the Home Screen, served over
https with a certificate the device trusts:

1. Make a certificate for the Mac's LAN name that the device trusts, for example
   with mkcert: `mkcert -install && mkcert <mac-name>.local`, then install
   mkcert's root CA on the device (AirDrop `rootCA.pem`, install the profile, and
   turn on full trust under Settings, General, About, Certificate Trust Settings).
2. Serve on the LAN with TLS:
   ```sh
   KIT_HOST=0.0.0.0 KIT_TLS_CERT=<mac-name>.local.pem KIT_TLS_KEY=<mac-name>.local-key.pem \
     cx --allow-net --allow-read --allow-write --allow-clock --allow-random --allow-env serve.cx
   ```
3. On the device, open `https://<mac-name>.local:8790/` in Safari, then Share,
   **Add to Home Screen**, and open the app from the Home Screen.
4. Press **Subscribe this browser**, allow notifications, and send from any
   subscribed page (the Mac's browser works too).

## Settings (environment, all optional)

| variable | default | |
|---|---|---|
| `KIT_HOST` | `127.0.0.1` | bind address; `0.0.0.0` for a device on the LAN |
| `KIT_PORT` | `8790` | |
| `KIT_TLS_CERT`, `KIT_TLS_KEY` | unset | PEM paths: serve https |
| `KIT_SUBJECT` | `mailto:push-kit@example.com` | the VAPID subject; set your own `mailto:` |
| `KIT_KEY_FILE` | `vapid-key.cx` | where the VAPID key is kept |

## When a delivery does not arrive

The server's stderr names it:

- `push consumer "notify" seq N undelivered: 1 failed: status=403 BadJwtToken (web.push.apple.com)` —
  the push service refused the push; the status and its reason are the service's own.
- `push consumer "notify" seq N skipped and acked: …` — the notify itself was refused
  (for example the `net` grant).

A push service that answers 404 or 410 has dropped the subscription; the bridge
forgets it, and the browser subscribes again with the button.

## Files

| file | |
|---|---|
| `serve.cx` | the runtime (`push-kit` panel and its Send control), the fabric stream, and `[$xap:serve … {push: …}]` |
| `shell/layout.html` | the page: the Subscribe and Unsubscribe buttons around the surface |
| `shell/static/manifest.json` | the web app manifest a home-screen install reads |
| `shell/static/app.css` | the stylesheet |
