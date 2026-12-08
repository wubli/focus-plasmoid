# Fokus history sync (Cloudflare Worker)

A private, single-user endpoint that holds one copy of the Fokus finished-session history
so two machines can hand it back and forth. It is a Cloudflare Worker in front of one
SQLite-backed Durable Object. It stores what it is given and nothing else: the client
merges (`TimerLogic.mergeHistory()`), the server only refuses an upload that was based on
an out-of-date copy.

The data is not encrypted beyond HTTPS in transit and Cloudflare's own storage at rest:
whoever controls the Cloudflare account, or holds the token, can read the history (task
titles and session times). That was an accepted trade-off.

## API

One path, `/v1/history`, HTTPS only. Every request needs
`Authorization: Bearer <FOKUS_SYNC_TOKEN>`.

```
GET /v1/history
-> 200 {"revision": 0, "history": {"format": "fokus-history", "version": 1, "entries": []}}

PUT /v1/history            Content-Type: application/json
<- {"revision": <revision last seen>, "history": {"format": "fokus-history", "version": 1, "entries": [...]}}
-> 200 the new snapshot, same shape as GET, revision + 1
-> 409 {"error": "stale-revision", "revision": <current>}   re-GET, merge, PUT again
```

`revision` counts accepted uploads and starts at 0. A PUT replaces the whole history, and
only if its `revision` equals the stored one (one atomic SQL `UPDATE ... WHERE revision = ?`);
of two clients uploading from the same revision the first wins and the second gets 409.

`history` is the history envelope `{"format": "fokus-history", "version": 1, "entries": [...]}`
defined in `package/contents/ui/lib/HistoryTransfer.js`, and each entry exactly the six
fields `TimerLogic.makeEntry()` writes. The checks mirror `HistoryTransfer.js` (`src/history.ts` says where); keep the two in step.

| Status | `error` | When |
| --- | --- | --- |
| 400 | `https-required` | the request came over plain http |
| 500 | `not-configured` | `FOKUS_SYNC_TOKEN` is unset or shorter than 32 characters: every request is refused |
| 401 | `unauthorized` | missing, malformed or wrong bearer token (checked before path and method) |
| 404 | `not-found` | any other path, or a query string |
| 405 | `method-not-allowed` | anything but GET and PUT |
| 415 | `unsupported-media-type` | PUT without `Content-Type: application/json` |
| 413 | `too-large` | body over 2 MiB (cut off while streaming), over 10000 entries, or one entry over 64 KiB |
| 400 | `malformed` | not UTF-8 / JSON, not exactly `{revision, history}`, bad revision, not the envelope |
| 422 | `unsupported-version` | `history.version` is not 1 |
| 422 | `invalid-entry` | an entry is not exactly a `makeEntry()` entry, or finishes over a day ahead of the server clock |
| 409 | `stale-revision` | see above |
| 500 | `internal` | unexpected failure (logged as the error class name only) |

Responses carry `Cache-Control: no-store`. Nothing about a request (headers, body, task
titles) is logged; invocation logs and traces are off in `wrangler.jsonc`.

## Layout

- `src/index.ts`: routing, HTTPS and token checks, bounded body read.
- `src/history.ts`: validation and the canonical stored form.
- `src/store.ts`: the `HistoryStore` Durable Object, one row, compare-and-swap.
- `test/`: Vitest inside workerd (`@cloudflare/vitest-plugin`) with the real local Durable
  Object binding: auth, fail-closed, logging, validation and size bounds, stale and
  concurrent uploads, eviction, and a synthetic two-client sync.
- `wrangler.jsonc`: Worker config. `.dev.vars.example`: template for a local token.

## Develop and test

Node 20+ and npm. Dependencies are installed from the lockfile and never committed:

```sh
cd worker
npm ci
npm test               # wrangler types + vitest run, all local, no account needed
npm run typecheck      # tsc over src/ and test/
npm run check:deploy   # wrangler deploy --dry-run: bundles, uploads nothing
```

npm may warn that the `esbuild` and `workerd` install scripts were not run; both ship their
binaries as optional platform packages and work without them.

`npm test` prints `Missing required secrets: FOKUS_SYNC_TOKEN`: the tests supply their own
throwaway token through `vitest.config.ts`, not through `.dev.vars`, so the warning is
expected.

To run it by hand: `cp .dev.vars.example .dev.vars`, put a fresh local token in it
(`openssl rand -base64 32`), then `npm run dev` (served over local HTTPS with a
self-signed certificate). Keep this token separate from the deployed Worker's token.
For automated checks, `npm test` exercises authenticated requests without a live account.

## Deploy (by hand, once)

Nothing here deploys automatically. With a Cloudflare account (the free plan includes
SQLite-backed Durable Objects):

```sh
cd worker
npx wrangler login                       # or CLOUDFLARE_API_TOKEN for a scoped token
openssl rand -base64 32                  # the token; keep it in a password manager
npx wrangler secret put FOKUS_SYNC_TOKEN # paste it at the prompt, never on the command line
npx wrangler deploy
```

`wrangler.jsonc` declares `FOKUS_SYNC_TOKEN` as required, so a deploy without it fails.
`wrangler secret put` itself deploys a new version; on a first deploy it may ask to create
the Worker. The endpoint is `https://fokus-sync.<your-subdomain>.workers.dev/v1/history`
(preview URLs are off). Each Fokus machine then needs that URL and the same token.

To rotate the token, `wrangler secret put FOKUS_SYNC_TOKEN` again and update every client.

## Retention and deleting the history

The server never deletes anything on its own. If every client stops syncing, the last
accepted snapshot stays stored as it is, with no expiry, until it is replaced or the
storage is removed. Retention (`TimerLogic.HISTORY_DAYS`) is applied by clients when they
merge, not by the server.

Uploading an empty `entries` list does NOT wipe the history while any client still has a
local copy: clients merge their local history into what they download and upload the
result, by design, so the next sync from any machine repopulates the server. A permanent
wipe has to start on the clients:

1. Turn sync off on every Fokus machine, so none of them uploads again.
2. Remove the local history on every machine that should not keep it.
3. Only then clear the server copy (an empty PUT), or remove the Worker and its Durable
   Object storage through the Cloudflare dashboard or `wrangler delete`. Check the current
   Cloudflare docs for what deleting a Worker does to its Durable Object data before
   relying on it.
