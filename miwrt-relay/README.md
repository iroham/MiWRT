# MiWRT notification relay

A Cloudflare Worker that passes router alerts to Apple's push service.

Apple only delivers a notification signed with the key of the app's publisher. That key cannot be put into firmware, so a router without its own key hands its notifications to this relay.

## What it sees

- each phone's notification address (a random value Apple issues per app install);
- the kind of alert (`radio`, `internet`, `dns`, `device`, `router`) and its severity;
- an encrypted blob.

The alert's title and text are encrypted on the router (AES-256-CBC, then HMAC-SHA256) with a key the phone made and gave to the router at registration, over the pinned HTTPS connection. The relay and Apple cannot read them; the phone's notification extension decrypts them. The visible fallback text is a fixed "Your router has an alert".

Nothing is logged. One record per phone is kept in a KV namespace (`BINDINGS`): a SHA-256 fingerprint of the phone's notification address next to a fingerprint of a random value the phone gave its router. A phone's notifications are then accepted only with that value, so knowing a phone's address is not enough to send to it. The record is made when Apple has accepted a first notification for the phone, so an invented address leaves nothing behind, and it expires 60 days after its last use. If a record cannot be written, the notification is delivered all the same.

Until a phone has a record, the first sender that reaches it with a value of its own gets the record. A phone whose app sent its router no such value never gets one and stays open to anyone who knows its address.

## Limits

60 notifications a minute per sending address (an IPv6 home counts as one address), 10 notifications a minute per phone, 20 phones per request, 16 kB per request. Of a sender's 60, at most 10 a minute may go to phones the relay has no record of: that is what one phone may receive in a minute anyway, and it keeps a stranger from having Apple asked about invented addresses by the thousand. Only the app's own bundle ID is accepted as topic. A limit that cannot be counted (its binding is missing from `wrangler.toml`) counts as reached.

## Protocol

`GET /health` → `{ ok, service, version, ready }`

`POST /v1/push`

```json
{ "app": "cloud.iroham.miwrt", "kind": "device", "severity": "warning", "id": "…",
  "messages": [ { "token": "<hex>", "env": "production", "enc": "<base64>" } ] }
```

Each message may carry `"auth": "<64 hex>"`, the value the phone gave its router.

Answer: `{ "delivered": 1, "gone": ["<token Apple no longer accepts>"], "blocked": 0 }`; `blocked` counts phones that are bound to another sender.

## Running your own

```
npx wrangler deploy
npx wrangler secret put APNS_KEY       # contents of AuthKey_XXXXXXXXXX.p8
npx wrangler secret put APNS_KEY_ID
npx wrangler secret put APNS_TEAM_ID
```

Create the KV namespace with `npx wrangler kv namespace create BINDINGS` and put its id in `wrangler.toml` before the deploy. A relay runs without it (remove the `[[kv_namespaces]]` block), but then it keeps no records: anyone who knows a phone's notification address can send that phone the fixed alert through your relay or use up its 10 a minute, and invented addresses are held back only by the limit per sender.

`npm test` runs the worker against stand-ins for Apple, the namespace and the limits (Node 22 or newer, nothing to install).

A relay only works for app builds signed by the owner of that key. Point a router at it with `POST /v1/settings` `{ "push": { "relay": "https://…" } }`.
