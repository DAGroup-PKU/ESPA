# ESPA paired mobile gateway

An optional, per-user gate in front of the **existing web PA**. It does not expose
the no-login ESPA bootstrap to everyone who can reach the Mac. An unpaired browser
gets only a small pairing page; all upstream API, asset, SSE and WebSocket requests
require a valid device cookie. The native device assistant remains separate.

Requires the bundled official Node 24 runtime, including `node:sqlite`. No packages
or global Node installation are needed. This directory contains no live credentials.

## Mac commands

Use the stable installed Node executable and `gateway.mjs` path:

```sh
node gateway.mjs init --origin https://your-mac.your-tailnet.ts.net:8443
node gateway.mjs serve
node gateway.mjs pair
node gateway.mjs status
node gateway.mjs devices
node gateway.mjs revoke --id DEVICE_ID
node gateway.mjs revoke --id all
```

All commands emit JSON. **Only `pair` prints the plaintext six-digit code**, to the
invoking Mac process. Show it to the owner; do not persist it in installation logs.
Codes expire after two minutes, are single use and replace the previous code.
`status` exposes only configuration, device count, expiry and retry timing. Device
lists expose names and timestamps, never cookies or hashes. Revoking `all` also
cancels the pending pairing code.
All JSON timestamps (`expiresAt`, `createdAt`, `lastSeenAt`, `revokedAt` and
`pairingExpiresAt`) are Unix milliseconds; `retryAfter` is a number of seconds.

Configuration and SQLite state live under
`~/Library/Application Support/DAPA/MobileGateway` (directory 0700; files 0600).
SQLite stores only code/token hashes. Each device cookie lasts at most 30 days and
is `HttpOnly; Secure; SameSite=Strict; Path=/`, with no Domain attribute. Revoking or
expiring a device closes active HTTP streams and WebSockets within one second.
Already received data on a phone is not remotely erased by revocation.

`init` requires one exact HTTPS origin with no credentials, path, query or fragment.
It refuses changing that origin while any active paired device remains. After
revoking all devices, a deliberate origin change also cancels pending codes and
causes an old running server to fail closed until restarted. No implicit reset or
origin wildcard is provided.

## Fixed routing and TLS

The production listener is **127.0.0.1:8768**. The sole upstream is
**http://127.0.0.1:5173**. No CLI, request field or environment variable can select a
different target. The exported factory accepts an alternate loopback port solely
so tests can create isolated fixtures.

The host installer must separately arrange its per-user service and approved TLS
termination (for example, a dedicated Tailscale Serve HTTPS port 8443 pointing at
8768). Preserve the public Host header at that boundary. This code does not start
Tailscale, open a LAN listener, change ESPA authentication, or enable sharing.
Do **not** point that mobile entry directly at 5173.

Pairing and all unsafe HTTP methods require the exact configured Origin. WebSocket
upgrades also require it. Cross-site browser requests, invalid Host values, absolute
proxy paths, control characters and encoded CRLF are refused. Hop-by-hop headers,
their Connection-nominated headers, spoofed forwarding/user identity headers and
the gateway cookie are stripped. Origin/Host are then rewritten to the fixed local
upstream. ESPA itself generates and verifies its normal signed session; the gateway
never reads ESPA's database or creates a ESPA session cookie.

Upstream cookies keep their signed values and normal attributes; localhost Domain
attributes are removed and Secure is added for the public HTTPS host. The upstream
cannot overwrite the gateway device cookie. Local upstream redirects are rewritten
to the configured HTTPS origin; legitimate external HTTPS redirects remain intact.
External HTTP, credential-bearing and executable-scheme redirects are rejected.
No upstream credential is sent to a redirect target by the proxy. Responses are
private/no-store and upstream permissive CORS or cookie-clearing headers are removed.

Five failed guesses disable a code. A source is limited to five guesses per minute
and the gateway to ten failed guesses per ten minutes, persisted across restarts
and code regeneration. Source rate limiting uses the actual loopback peer, not
untrusted forwarding headers; with a local TLS proxy this intentionally becomes a
shared conservative limit. A network attacker can cause a temporary pairing cooldown,
but cannot use code regeneration to reset the global guessing budget.

## Verification

```sh
node --test gateway.test.mjs
```

Tests use fresh private temporary state and random loopback ports, not production
authentication or personal data. They cover expiry/revocation, single use, persistent
rate caps, origin locking, private file modes, secret-free status, unpaired bootstrap
blocking, headers, real HTTP pairing, signed-cookie preservation, redirects, streaming
SSE and an actual WebSocket handshake with masked frame relay and revocation teardown.
There are no application or network-sharing side effects from importing these modules.

The implementation uses the official Node
[HTTP API](https://nodejs.org/download/release/v24.22.3/docs/api/http.html) and
[SQLite API](https://nodejs.org/download/release/v24.22.3/docs/api/sqlite.html).
